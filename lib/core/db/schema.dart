/// 数据库 schema 定义（v1）。
///
/// 设计要点见 DESIGN.md，此处只列不可变的结构。
/// 所有时间字段为毫秒时间戳（INTEGER），所有金额为「微单位」（INTEGER）。
library;

const int kSchemaVersion = 21;

/// v1 建表语句。按依赖顺序排列（被引用的表在前）。
const List<String> kSchemaV1 = <String>[
  // ───────────────────────────── 角色卡 ─────────────────────────────
  '''
CREATE TABLE character_cards (
  id            TEXT    PRIMARY KEY,
  name          TEXT    NOT NULL,
  description   TEXT    NOT NULL DEFAULT '',
  personality   TEXT    NOT NULL DEFAULT '',
  scenario      TEXT    NOT NULL DEFAULT '',
  first_mes     TEXT    NOT NULL DEFAULT '',
  mes_example   TEXT    NOT NULL DEFAULT '',
  system_prompt TEXT    NOT NULL DEFAULT '',
  post_history_instructions TEXT NOT NULL DEFAULT '',
  creator       TEXT    NOT NULL DEFAULT '',
  card_version  TEXT    NOT NULL DEFAULT '',
  avatar_path   TEXT,
  source        TEXT    NOT NULL DEFAULT 'manual',
  spec          TEXT    NOT NULL DEFAULT 'v2',
  raw_json      TEXT,
  is_favorite   INTEGER NOT NULL DEFAULT 0,
  created_at    INTEGER NOT NULL,
  updated_at    INTEGER NOT NULL,
  last_chat_at  INTEGER
)
''',

  // 标签多对多：WITHOUT ROWID 省掉一层 B-Tree
  '''
CREATE TABLE character_tags (
  card_id TEXT NOT NULL REFERENCES character_cards(id) ON DELETE CASCADE,
  tag     TEXT NOT NULL,
  PRIMARY KEY (card_id, tag)
) WITHOUT ROWID
''',

  // 备选开场白（first_mes 留在主表作为「主开场白」）
  '''
CREATE TABLE character_greetings (
  id      TEXT    PRIMARY KEY,
  card_id TEXT    NOT NULL REFERENCES character_cards(id) ON DELETE CASCADE,
  seq     INTEGER NOT NULL,
  content TEXT    NOT NULL
)
''',

  // ───────────────────────────── 会话 / 消息 ─────────────────────────────
  '''
CREATE TABLE chat_sessions (
  id                TEXT    PRIMARY KEY,
  card_id           TEXT    NOT NULL REFERENCES character_cards(id) ON DELETE CASCADE,
  title             TEXT    NOT NULL DEFAULT '',
  greeting_seq      INTEGER NOT NULL DEFAULT 0,
  message_count     INTEGER NOT NULL DEFAULT 0,
  preview_text      TEXT    NOT NULL DEFAULT '',
  last_message_at   INTEGER,
  last_message_role TEXT,
  is_archived       INTEGER NOT NULL DEFAULT 0,
  created_at        INTEGER NOT NULL,
  updated_at        INTEGER NOT NULL
)
''',

  '''
CREATE TABLE messages (
  id                    TEXT    PRIMARY KEY,
  session_id            TEXT    NOT NULL REFERENCES chat_sessions(id) ON DELETE CASCADE,
  seq                   INTEGER NOT NULL,
  role                  TEXT    NOT NULL CHECK (role IN ('system','user','assistant')),
  content               TEXT    NOT NULL DEFAULT '',
  status                TEXT    NOT NULL DEFAULT 'done'
                        CHECK (status IN ('pending','streaming','done','error','cancelled')),
  variant_group         TEXT,
  variant_index         INTEGER NOT NULL DEFAULT 0,
  is_active_variant     INTEGER NOT NULL DEFAULT 1,
  excluded_from_context INTEGER NOT NULL DEFAULT 0,
  token_count           INTEGER,
  model                 TEXT,
  api_config_id         TEXT,
  error_message         TEXT,
  finish_reason         TEXT,
  latency_ms            INTEGER,
  created_at            INTEGER NOT NULL,
  updated_at            INTEGER NOT NULL
)
''',

  // ───────────────────────────── API 配置 / 计价 ─────────────────────────────
  '''
CREATE TABLE api_configs (
  id                   TEXT    PRIMARY KEY,
  name                 TEXT    NOT NULL,
  base_url             TEXT    NOT NULL,
  model                TEXT    NOT NULL,
  is_openai_compatible INTEGER NOT NULL DEFAULT 1,
  key_ref              TEXT    NOT NULL,
  extra_headers        TEXT    NOT NULL DEFAULT '{}',
  max_tokens           INTEGER,
  temperature          REAL,
  top_p                REAL,
  stream               INTEGER NOT NULL DEFAULT 1,
  is_default           INTEGER NOT NULL DEFAULT 0,
  created_at           INTEGER NOT NULL,
  updated_at           INTEGER NOT NULL
)
''',

  '''
CREATE TABLE model_pricing (
  id            TEXT    PRIMARY KEY,
  model_pattern TEXT    NOT NULL UNIQUE,
  input_per_1m  INTEGER NOT NULL,
  output_per_1m INTEGER NOT NULL,
  currency      TEXT    NOT NULL DEFAULT 'USD',
  updated_at    INTEGER NOT NULL
)
''',

  // ───────────────────────────── 调用统计 ─────────────────────────────
  // card_id / session_id 为弱引用（不建外键）：删卡后历史统计必须保留
  '''
CREATE TABLE api_call_logs (
  id                TEXT    PRIMARY KEY,
  request_at        INTEGER NOT NULL,
  session_id        TEXT,
  message_id        TEXT,
  card_id           TEXT,
  card_name         TEXT    NOT NULL DEFAULT '',
  api_config_id     TEXT,
  model             TEXT    NOT NULL DEFAULT '',
  status            TEXT    NOT NULL CHECK (status IN ('success','error','cancelled')),
  http_status       INTEGER,
  prompt_tokens     INTEGER NOT NULL DEFAULT 0,
  completion_tokens INTEGER NOT NULL DEFAULT 0,
  total_tokens      INTEGER NOT NULL DEFAULT 0,
  is_estimated      INTEGER NOT NULL DEFAULT 0,
  cost_micros       INTEGER NOT NULL DEFAULT 0,
  latency_ms        INTEGER NOT NULL DEFAULT 0,
  ttft_ms           INTEGER,
  error_code        TEXT
)
''',

  // 按天预聚合：所有图表/汇总的唯一数据源
  '''
CREATE TABLE api_usage_daily (
  day               TEXT    NOT NULL,
  model             TEXT    NOT NULL,
  card_id           TEXT    NOT NULL DEFAULT '',
  card_name         TEXT    NOT NULL DEFAULT '',
  requests          INTEGER NOT NULL DEFAULT 0,
  errors            INTEGER NOT NULL DEFAULT 0,
  prompt_tokens     INTEGER NOT NULL DEFAULT 0,
  completion_tokens INTEGER NOT NULL DEFAULT 0,
  cost_micros       INTEGER NOT NULL DEFAULT 0,
  latency_sum_ms    INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (day, model, card_id)
) WITHOUT ROWID
''',

  '''
CREATE TABLE app_settings (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
) WITHOUT ROWID
''',

  // ───────────────────────────── 索引 ─────────────────────────────
  'CREATE INDEX idx_cards_updated ON character_cards(updated_at DESC, id DESC)',
  'CREATE INDEX idx_cards_last_chat ON character_cards(last_chat_at DESC) WHERE last_chat_at IS NOT NULL',
  'CREATE INDEX idx_tags_tag ON character_tags(tag, card_id)',
  'CREATE INDEX idx_greetings_card ON character_greetings(card_id, seq)',

  'CREATE INDEX idx_sessions_card ON chat_sessions(card_id, last_message_at DESC)',
  'CREATE INDEX idx_sessions_recent ON chat_sessions(is_archived, last_message_at DESC)',

  'CREATE INDEX idx_msg_session_seq ON messages(session_id, seq)',
  // 同一 (session, seq) 只允许一条生效变体：DB 层兜底并发/重入
  'CREATE UNIQUE INDEX uq_msg_active ON messages(session_id, seq) WHERE is_active_variant = 1',

  'CREATE INDEX idx_logs_time ON api_call_logs(request_at DESC, id DESC)',
  'CREATE INDEX idx_logs_model ON api_call_logs(model, request_at DESC, id DESC)',
  'CREATE INDEX idx_logs_card ON api_call_logs(card_id, request_at DESC, id DESC)',
  'CREATE INDEX idx_usage_day ON api_usage_daily(day)',

  // 只允许一个默认 API 配置
  'CREATE UNIQUE INDEX uq_api_default ON api_configs(is_default) WHERE is_default = 1',

  // ───────────────────────────── 触发器 ─────────────────────────────
  // 冗余计数：应用层漏更新也不会漂
  '''
CREATE TRIGGER trg_msg_insert AFTER INSERT ON messages BEGIN
  UPDATE chat_sessions
     SET message_count = message_count + 1,
         last_message_at = NEW.created_at,
         last_message_role = NEW.role,
         preview_text = CASE WHEN NEW.content <> '' THEN substr(NEW.content, 1, 80) ELSE preview_text END,
         updated_at = NEW.created_at
   WHERE id = NEW.session_id;
END
''',

  '''
CREATE TRIGGER trg_msg_delete AFTER DELETE ON messages BEGIN
  UPDATE chat_sessions SET message_count = message_count - 1 WHERE id = OLD.session_id;
END
''',
];

/// v2：角色卡状态栏 + 会话状态快照
const List<String> kSchemaV2 = <String>[
  'ALTER TABLE character_cards ADD COLUMN status_enabled INTEGER NOT NULL DEFAULT 0',
  "ALTER TABLE character_cards ADD COLUMN status_initial TEXT NOT NULL DEFAULT '{}'",
  "ALTER TABLE character_cards ADD COLUMN status_rules TEXT NOT NULL DEFAULT ''",
  "ALTER TABLE character_cards ADD COLUMN status_template TEXT NOT NULL DEFAULT ''",
  "ALTER TABLE chat_sessions ADD COLUMN status_state TEXT NOT NULL DEFAULT '{}'",
];

/// v3：状态栏输出格式 + 世界书（条目以 JSON 数组随卡片整体保存）
const List<String> kSchemaV3 = <String>[
  "ALTER TABLE character_cards ADD COLUMN status_format TEXT NOT NULL DEFAULT 'template'",
  "ALTER TABLE character_cards ADD COLUMN world_book TEXT NOT NULL DEFAULT '[]'",
];

/// v4：简介独立成列（人设正文不再兼任列表简介）
const List<String> kSchemaV4 = <String>[
  "ALTER TABLE character_cards ADD COLUMN summary TEXT NOT NULL DEFAULT ''",
];

/// v14：每条消息存一份「这一轮结束后的状态栏」快照。
///
/// 状态块在入库前就被 StatusParser 从正文里剥掉了，正文里查不到；
/// 会话上的 status_state 只保留最终值。要导出「每一轮的状态栏」，
/// 只能在生成当时把合并后的结果留一份。
///
/// 存快照而不是增量：导出时不用再按顺序回放合并，老消息也不会因为
/// 初始状态被改（重新开场）而算错。
const List<String> kSchemaV14 = <String>[
  "ALTER TABLE messages ADD COLUMN status_snapshot TEXT NOT NULL DEFAULT ''",
];

/// v13：会话标签。
///
/// 两张表而不是在 chat_sessions 上塞逗号串：
/// * session_tags 是「标签库」，跨会话复用，带使用次数（排序用）
/// * session_tag_links 是「谁贴了哪个标签」，会话删除时随外键级联
///
/// 这样改标签名只改一处，按标签筛选也只是一次 JOIN。
const List<String> kSchemaV13 = <String>[
  '''
CREATE TABLE session_tags (
  id         TEXT    PRIMARY KEY,
  name       TEXT    NOT NULL UNIQUE,
  use_count  INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
)
''',
  '''
CREATE TABLE session_tag_links (
  session_id TEXT    NOT NULL REFERENCES chat_sessions(id) ON DELETE CASCADE,
  tag_id     TEXT    NOT NULL REFERENCES session_tags(id) ON DELETE CASCADE,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (session_id, tag_id)
)
''',
  'CREATE INDEX idx_session_tag_links_tag ON session_tag_links(tag_id)',
];

/// v12：把每轮的本地审校结果存下来。
///
/// 存 JSON 而不是拆列：审校项会随规则增减变化，拆列每加一条就要迁移。
const List<String> kSchemaV12 = <String>[
  "ALTER TABLE messages ADD COLUMN audit TEXT NOT NULL DEFAULT ''",
];

/// v11：会话级模型选择。
///
/// 每个会话记住自己用哪个 API 配置（空 = 跟随全局默认），
/// 这样在聊天中途换模型只影响这一段对话，不会波及其它卡。
const List<String> kSchemaV11 = <String>[
  'ALTER TABLE chat_sessions ADD COLUMN api_config_id TEXT',
];

/// v10：世界书片段库（跨卡复用的通用条目）。
///
/// 全局表，不挂任何卡；导入到卡里是复制快照。
const List<String> kSchemaV10 = <String>[
  '''
CREATE TABLE world_snippets (
  id              TEXT    PRIMARY KEY,
  title           TEXT    NOT NULL DEFAULT '',
  content         TEXT    NOT NULL DEFAULT '',
  kind            TEXT    NOT NULL DEFAULT 'constant',
  keywords        TEXT    NOT NULL DEFAULT '',
  insertion_order INTEGER NOT NULL DEFAULT 100,
  probability     INTEGER NOT NULL DEFAULT 100,
  tags            TEXT    NOT NULL DEFAULT '',
  use_count       INTEGER NOT NULL DEFAULT 0,
  created_at      INTEGER NOT NULL,
  updated_at      INTEGER NOT NULL
)
''',
];

/// v21：消息新增 bubbles 列——「连发多条聊天消息」协议解析出的气泡列表（JSON 数组）。
///
/// 空串 = 单条消息（老数据与回退纯文本的情况），UI 仍按一条气泡渲染；
/// 非空时 content 为各气泡按换行拼接的文本，UI 按 bubbles 逐条渲染成多个气泡。
const List<String> kSchemaV21 = <String>[
  "ALTER TABLE messages ADD COLUMN bubbles TEXT NOT NULL DEFAULT ''",
];

/// v20：生图作品与提示词字块去掉对 character_cards 的外键级联。
///
/// 之前两张表都带 ON DELETE CASCADE，删除角色卡会把生图作品一起删掉。
/// 现在图片要能回退到全局图库（card_id = '__global__'），所以重建两张表、
/// 去掉外键：
/// - 删除角色卡时由 CharacterRepository 调 ImageDao.releaseCard 把该卡图片
///   改挂到全局，字块随卡删除；
/// - 全局工作台生成的图片直接记 card_id = '__global__'，不归属任何角色卡。
const List<String> kSchemaV20 = <String>[
  '''
CREATE TABLE generated_images_v20 (
  id         TEXT    PRIMARY KEY,
  card_id    TEXT    NOT NULL,
  session_id TEXT,
  message_id TEXT,
  prompt     TEXT    NOT NULL DEFAULT '',
  negative   TEXT    NOT NULL DEFAULT '',
  model      TEXT    NOT NULL DEFAULT '',
  size       TEXT    NOT NULL DEFAULT '',
  file_path  TEXT    NOT NULL,
  created_at INTEGER NOT NULL
)
''',
  'INSERT INTO generated_images_v20 '
      '(id, card_id, session_id, message_id, prompt, negative, model, size, file_path, created_at) '
      'SELECT id, card_id, session_id, message_id, prompt, negative, model, size, file_path, created_at '
      'FROM generated_images',
  'DROP TABLE generated_images',
  'ALTER TABLE generated_images_v20 RENAME TO generated_images',
  'CREATE INDEX idx_generated_images_card ON generated_images(card_id, created_at DESC)',
  '''
CREATE TABLE image_prompt_blocks_v20 (
  id         TEXT    PRIMARY KEY,
  card_id    TEXT    NOT NULL,
  title      TEXT    NOT NULL DEFAULT '',
  content    TEXT    NOT NULL DEFAULT '',
  negative   TEXT    NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
)
''',
  'INSERT INTO image_prompt_blocks_v20 '
      '(id, card_id, title, content, negative, created_at, updated_at) '
      'SELECT id, card_id, title, content, negative, created_at, updated_at '
      'FROM image_prompt_blocks',
  'DROP TABLE image_prompt_blocks',
  'ALTER TABLE image_prompt_blocks_v20 RENAME TO image_prompt_blocks',
  'CREATE INDEX idx_image_prompt_blocks_card ON image_prompt_blocks(card_id, updated_at DESC)',
];

/// v19：API 配置新增「语音模型」用途（kind = 'tts'），音色存 tts_voice。
///
/// 语音模型供长按消息「朗读」与右上角「朗读短句」使用，调用 /audio/speech。
const List<String> kSchemaV19 = <String>[
  "ALTER TABLE api_configs ADD COLUMN tts_voice TEXT NOT NULL DEFAULT ''",
];

/// v18：API 配置区分「用途」——对话模型 / 生图模型。
///
/// 之前生图模型单独存在 app_settings 的 raw 键里，和对话模型两套配置互不相通；
/// 现在统一进 api_configs：kind = 'chat' | 'image'，生图模型的尺寸放 image_size。
/// 老数据默认 'chat'，旧的生图 raw 键在 SettingsRepository 里做一次性迁移。
const List<String> kSchemaV18 = <String>[
  "ALTER TABLE api_configs ADD COLUMN kind TEXT NOT NULL DEFAULT 'chat'",
  "ALTER TABLE api_configs ADD COLUMN image_size TEXT NOT NULL DEFAULT ''",
];

/// v17：生图工作台——生成的图片与提示词字块。
///
/// 两张表都带 card_id 外键（随角色卡删除级联），图库按卡隔离。
/// 图片文件落在应用支持目录 `images/<cardId>/<id>.<ext>`，表里只存相对路径。
const List<String> kSchemaV17 = <String>[
  '''
CREATE TABLE generated_images (
  id         TEXT    PRIMARY KEY,
  card_id    TEXT    NOT NULL REFERENCES character_cards(id) ON DELETE CASCADE,
  session_id TEXT,
  message_id TEXT,
  prompt     TEXT    NOT NULL DEFAULT '',
  negative   TEXT    NOT NULL DEFAULT '',
  model      TEXT    NOT NULL DEFAULT '',
  size       TEXT    NOT NULL DEFAULT '',
  file_path  TEXT    NOT NULL,
  created_at INTEGER NOT NULL
)
''',
  'CREATE INDEX idx_generated_images_card ON generated_images(card_id, created_at DESC)',
  '''
CREATE TABLE image_prompt_blocks (
  id         TEXT    PRIMARY KEY,
  card_id    TEXT    NOT NULL REFERENCES character_cards(id) ON DELETE CASCADE,
  title      TEXT    NOT NULL DEFAULT '',
  content    TEXT    NOT NULL DEFAULT '',
  negative   TEXT    NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
)
''',
  'CREATE INDEX idx_image_prompt_blocks_card ON image_prompt_blocks(card_id, updated_at DESC)',
];

/// v16：API 配置新增「思考强度」。
///
/// 空串 = 跟随模型默认（不发送任何思考参数）；其余值由 OpenAiClient 按
/// 模型家族翻译成对应字段（reasoning_effort / thinking / enable_thinking /
/// google.thinking_config），中转不认时自动去掉重试。
const List<String> kSchemaV16 = <String>[
  "ALTER TABLE api_configs ADD COLUMN reasoning_effort TEXT NOT NULL DEFAULT ''",
];

/// v15：单张卡可以选择不启用「主角设定」。
///
/// 有些卡自带「用户」这个角色的设定，套上全局姓名反而打架；
/// 默认 1（启用），按卡关掉即可。
const List<String> kSchemaV15 = <String>[
  'ALTER TABLE card_generation ADD COLUMN use_player_profile INTEGER NOT NULL DEFAULT 1',
];

/// v9：收藏功能整体下线，顺手把 is_favorite 列删掉。
///
/// 老版本 SQLite 不支持 DROP COLUMN 时会被跳过（见 _migrate 里的容错），
/// 留一个废弃列不影响读写：INSERT 不列它，取默认 0。
const List<String> kSchemaV9 = <String>[
  'ALTER TABLE character_cards DROP COLUMN is_favorite',
];

/// v8：记录玩家是否已确认这张卡的生成参数。
///
/// 未确认时进入聊天会弹一次提示（参数已全量搬到卡菜单），
/// 勾选后不再打扰。
const List<String> kSchemaV8 = <String>[
  'ALTER TABLE card_generation ADD COLUMN params_ack INTEGER NOT NULL DEFAULT 0',
];

/// v7：卡级生成参数补上「叙述视角」和「单次回复上限」。
///
/// 设置页的「生成参数」整块下线后，这四项都改成按卡设置。
const List<String> kSchemaV7 = <String>[
  'ALTER TABLE card_generation ADD COLUMN narrative_mode TEXT',
  'ALTER TABLE card_generation ADD COLUMN max_reply_length INTEGER',
];

/// v6：每张卡的生成参数（温度 / 上下文上限）。
///
/// 单独一张表，**不动 character_cards 的结构**：参数属于"使用偏好"，
/// 不是角色设定的一部分；卡被删时随外键一起清掉。
/// 导出时会临时塞进 extensions['silas_generation']，导入时读回这张表。
const List<String> kSchemaV6 = <String>[
  '''
CREATE TABLE card_generation (
  card_id       TEXT    PRIMARY KEY REFERENCES character_cards(id) ON DELETE CASCADE,
  temperature   REAL,
  context_limit INTEGER,
  updated_at    INTEGER NOT NULL
)
''',
];

/// v5：把模型的思考过程（reasoning_content）存下来，供「查看思考过程」使用。
///
/// 单独一列而不是塞进 content：思考绝不能回灌上下文，
/// 分列之后 `contextWindow` 天然只取 content。
const List<String> kSchemaV5 = <String>[
  "ALTER TABLE messages ADD COLUMN reasoning TEXT NOT NULL DEFAULT ''",
];

/// 全文检索相关对象单独成组：运行时探测 FTS5+trigram 是否可用，不可用则整体降级为 LIKE。
///
/// 中文关键：unicode61 对无空格中文整句只切出一个 token，必须用 trigram。
const List<String> kSchemaV1Fts = <String>[
  '''
CREATE VIRTUAL TABLE character_cards_fts USING fts5(
  name, description, tags, tokenize='trigram'
)
''',
  // FTS 同步（standalone 表，rowid 与 character_cards.rowid 对齐）
  '''
CREATE TRIGGER trg_cards_fts_ai AFTER INSERT ON character_cards BEGIN
  INSERT INTO character_cards_fts(rowid, name, description, tags)
  VALUES (NEW.rowid, NEW.name, NEW.description, '');
END
''',
  '''
CREATE TRIGGER trg_cards_fts_au AFTER UPDATE ON character_cards BEGIN
  DELETE FROM character_cards_fts WHERE rowid = OLD.rowid;
  INSERT INTO character_cards_fts(rowid, name, description, tags)
  VALUES (NEW.rowid, NEW.name, NEW.description, '');
END
''',
  '''
CREATE TRIGGER trg_cards_fts_ad AFTER DELETE ON character_cards BEGIN
  DELETE FROM character_cards_fts WHERE rowid = OLD.rowid;
END
''',
];
