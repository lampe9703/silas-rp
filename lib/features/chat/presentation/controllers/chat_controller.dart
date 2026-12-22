import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../app_providers.dart';
import '../../../../core/network/api_exception.dart';
import '../../../../core/network/openai_client.dart';
import '../../../../core/prompt/bubble_parser.dart';
import '../../../../core/prompt/prompt_builder.dart';
import '../../../../core/prompt/response_auditor.dart';
import '../../../../core/prompt/status_parser.dart';
import '../../../../core/prompt/token_estimator.dart';
import '../../../../core/prompt/world_book_engine.dart';
import '../../../../core/utils/formatters.dart';
import '../../../../core/utils/ids.dart';
import '../../../../core/utils/time_utils.dart';
import '../../../characters/domain/character_card.dart';
import '../../../settings/data/settings_repository.dart';
import '../../../settings/domain/settings_models.dart';
import '../../../stats/domain/usage_models.dart';
import '../../../tts/data/tts_cache.dart';
import '../../data/message_dao.dart';
import '../../data/session_dao.dart';
import '../../domain/chat_models.dart';

/// 新建会话的结果。
enum NewSessionResult {
  /// 真的新建了一个会话
  created,

  /// 已有空会话，切过去了
  switched,

  /// 当前就在那个空会话上，什么都没做
  alreadyEmpty,

  /// 没有角色卡，无法操作
  failed,
}

class ChatState {
  const ChatState({
    this.card,
    this.sessions = const <ChatSession>[],
    this.session,
    this.messages = const <ChatMessage>[],
    this.isLoading = true,
    this.isStreaming = false,
    this.error,
    this.hasMoreHistory = false,
  });

  final CharacterCard? card;
  final List<ChatSession> sessions;
  final ChatSession? session;

  /// 按 seq 升序
  final List<ChatMessage> messages;
  final bool isLoading;
  final bool isStreaming;
  final String? error;
  final bool hasMoreHistory;

  bool get isEmptyConversation => messages.isEmpty;

  ChatState copyWith({
    CharacterCard? card,
    List<ChatSession>? sessions,
    ChatSession? session,
    List<ChatMessage>? messages,
    bool? isLoading,
    bool? isStreaming,
    String? error,
    bool clearError = false,
    bool? hasMoreHistory,
  }) =>
      ChatState(
        card: card ?? this.card,
        sessions: sessions ?? this.sessions,
        session: session ?? this.session,
        messages: messages ?? this.messages,
        isLoading: isLoading ?? this.isLoading,
        isStreaming: isStreaming ?? this.isStreaming,
        error: clearError ? null : (error ?? this.error),
        hasMoreHistory: hasMoreHistory ?? this.hasMoreHistory,
      );
}

/// 对话控制器。family 参数为角色卡 id，一个角色卡下可管理多个会话。
class ChatController extends FamilyNotifier<ChatState, String> {
  static const int pageSize = 40;

  /// 「连发多条」拆出的独立气泡之间的时间间隔（毫秒）：界面按 createdAt 逐条延迟显示
  static const int bubbleGapMs = 2500;

  CancelToken? _cancelToken;

  SessionDao get _sessionDao => ref.read(sessionDaoProvider);
  MessageDao get _messageDao => ref.read(messageDaoProvider);

  @override
  ChatState build(String arg) {
    final card = ref.read(characterRepositoryProvider).byId(arg);
    if (card == null) {
      return const ChatState(isLoading: false, error: '角色卡不存在或已删除');
    }
    final sessions = _sessionDao.listByCard(arg);
    ChatSession session;
    if (sessions.isEmpty) {
      session = _createSession(card, sessions.length);
      // 开场白写入后计数已变化，必须重新读一次，否则界面显示 0 条消息
      session = _sessionDao.byId(session.id) ?? session;
      sessions.insert(0, session);
    } else {
      session = sessions.first;
      // 老会话可能因为创建时没填初始状态而没有状态，这里补一次模板种子，
      // 否则状态栏永远不显示，解析也拿不到 knownKeys。
      if (card.statusEnabled && session.statusState.isEmpty) {
        final seed = card.statusInitial.isNotEmpty
            ? card.statusInitial
            : StatusParser.seedFromTemplate(card.statusTemplate);
        if (seed.isNotEmpty) {
          _sessionDao.setStatusState(session.id, seed);
          session = _sessionDao.byId(session.id) ?? session;
        }
      }
    }
    final messages = _loadPage(session.id);
    return ChatState(
      card: card,
      sessions: sessions,
      session: session,
      messages: messages,
      isLoading: false,
      hasMoreHistory: messages.length >= pageSize,
    );
  }

  List<ChatMessage> _loadPage(String sessionId, {int? beforeSeq}) {
    final desc =
        _messageDao.page(sessionId, beforeSeq: beforeSeq, limit: pageSize);
    return desc.reversed.toList();
  }

  /// 新建会话。
  ///
  /// [greetingIndex] 决定用哪一段开场白：0 = 主开场白，1..n = 第 n 段备选。
  ChatSession _createSession(
    CharacterCard card,
    int existingCount, {
    int greetingIndex = 0,
  }) {
    final session = _sessionDao.create(
      cardId: card.id,
      title:
          existingCount == 0 ? card.name : '${card.name} #${existingCount + 1}',
    );
    _seedGreeting(card, session, greetingIndex);
    if (card.statusEnabled) {
      // 初始状态为空时用「状态栏模板」兜底：新会话也能显示状态栏，
      // 且后续解析有 knownKeys 可用（模型漏写围栏也能从正文尾部提取）。
      final seed = card.statusInitial.isNotEmpty
          ? card.statusInitial
          : StatusParser.seedFromTemplate(card.statusTemplate);
      if (seed.isNotEmpty) {
        _sessionDao.setStatusState(session.id, seed);
      }
    }
    return session;
  }

  /// 开场白作为第一条 assistant 消息写入。
  ///
  /// 显式传入 card：build() 阶段还不能访问 state，只能走参数。
  void _seedGreeting(
      CharacterCard card, ChatSession session, int greetingIndex) {
    final content = card.greetingAt(greetingIndex);
    if (content.trim().isEmpty) return;
    _messageDao.append(
      sessionId: session.id,
      role: ChatRole.assistant,
      content: content,
      seq: 1,
    );
    _sessionDao.setGreetingSeq(session.id, greetingIndex);
  }

  // ───────────────────────────── 会话管理 ─────────────────────────────

  /// 新建会话。
  ///
  /// 已经存在「还没开始」的会话时**不再新建**，直接切过去 ——
  /// 否则会出现两个空会话并排，玩家分不清哪个是刚开的。
  ///
  /// 返回新建结果，供 UI 决定提示什么。
  NewSessionResult newSession() {
    final card = state.card;
    if (card == null) return NewSessionResult.failed;

    // sessions 按 COALESCE(last_message_at, created_at) 倒序，
    // 所以 first 就是最新的那个空会话。
    final empties = state.sessions.where((s) => s.messageCount == 0).toList();
    if (empties.isNotEmpty) {
      final target = empties.first;
      if (target.id == state.session?.id) {
        return NewSessionResult.alreadyEmpty;
      }
      switchSession(target.id);
      return NewSessionResult.switched;
    }
    // 新会话沿用「你此刻正在聊的这个会话」用的开场白：
    // 作者写了多段备选开场白时，「再开一个」通常是拿同一段重新开始，
    // 而不是每次都被拽回第一段。
    final greetingIndex = state.session?.greetingSeq ?? 0;
    var session = _createSession(
      card,
      state.sessions.length,
      greetingIndex: greetingIndex,
    );
    session = _sessionDao.byId(session.id) ?? session;
    final sessions = _sessionDao.listByCard(card.id);
    final messages = _loadPage(session.id);
    state = state.copyWith(
      sessions: sessions,
      session: session,
      messages: messages,
      hasMoreHistory: messages.length >= pageSize,
      clearError: true,
    );
    return NewSessionResult.created;
  }

  void switchSession(String sessionId) {
    final session = _sessionDao.byId(sessionId);
    if (session == null) return;
    final messages = _loadPage(sessionId);
    state = state.copyWith(
      session: session,
      messages: messages,
      hasMoreHistory: messages.length >= pageSize,
      clearError: true,
    );
  }

  void deleteSession(String sessionId) {
    _sessionDao.delete(sessionId);
    final card = state.card;
    // 删除会话时一并清掉该会话的 TTS 语音缓存
    if (card != null) {
      unawaited(TtsCache.clearSession(cardId: card.id, sessionId: sessionId));
    }
    if (card == null) return;
    var sessions = _sessionDao.listByCard(card.id);
    ChatSession session;
    if (sessions.isEmpty) {
      session = _createSession(card, 0);
      sessions = _sessionDao.listByCard(card.id);
    } else {
      session = sessions.first;
      // 老会话可能因为创建时没填初始状态而没有状态，这里补一次模板种子，
      // 否则状态栏永远不显示，解析也拿不到 knownKeys。
      if (card.statusEnabled && session.statusState.isEmpty) {
        final seed = card.statusInitial.isNotEmpty
            ? card.statusInitial
            : StatusParser.seedFromTemplate(card.statusTemplate);
        if (seed.isNotEmpty) {
          _sessionDao.setStatusState(session.id, seed);
          session = _sessionDao.byId(session.id) ?? session;
        }
      }
    }
    final messages = _loadPage(session.id);
    state = state.copyWith(
      sessions: sessions,
      session: session,
      messages: messages,
      hasMoreHistory: messages.length >= pageSize,
    );
  }

  /// 批量删除会话（多选管理用）
  void deleteSessions(List<String> sessionIds) {
    if (sessionIds.isEmpty) return;
    final card = state.card;
    for (final id in sessionIds) {
      _sessionDao.delete(id);
      if (card != null) {
        unawaited(TtsCache.clearSession(cardId: card.id, sessionId: id));
      }
    }
    if (card == null) return;
    var sessions = _sessionDao.listByCard(card.id);
    ChatSession session;
    if (sessions.isEmpty) {
      session = _createSession(card, 0);
      sessions = _sessionDao.listByCard(card.id);
    } else {
      session = sessions.first;
      if (card.statusEnabled && session.statusState.isEmpty) {
        final seed = card.statusInitial.isNotEmpty
            ? card.statusInitial
            : StatusParser.seedFromTemplate(card.statusTemplate);
        if (seed.isNotEmpty) {
          _sessionDao.setStatusState(session.id, seed);
          session = _sessionDao.byId(session.id) ?? session;
        }
      }
    }
    final messages = _loadPage(session.id);
    state = state.copyWith(
      sessions: sessions,
      session: session,
      messages: messages,
      hasMoreHistory: messages.length >= pageSize,
    );
  }

  void clearMessages() {
    final session = state.session;
    final card = state.card;
    if (session == null || card == null) return;
    _sessionDao.clearMessages(session.id);
    unawaited(TtsCache.clearSession(cardId: card.id, sessionId: session.id));
    final refreshed = _sessionDao.byId(session.id)!;
    _seedGreeting(card, refreshed, refreshed.greetingSeq);
    final messages = _loadPage(session.id);
    state = state.copyWith(
      session: _sessionDao.byId(session.id),
      messages: messages,
      hasMoreHistory: false,
      clearError: true,
    );
  }

  /// 切换开场白：会清空当前会话并重新开场（UI 层需二次确认）
  void switchGreeting(int index) {
    final session = state.session;
    final card = state.card;
    if (session == null || card == null) return;
    _sessionDao.clearMessages(session.id);
    unawaited(TtsCache.clearSession(cardId: card.id, sessionId: session.id));
    _sessionDao.setGreetingSeq(session.id, index);
    _seedGreeting(card, _sessionDao.byId(session.id)!, index);
    final messages = _loadPage(session.id);
    state = state.copyWith(
      session: _sessionDao.byId(session.id),
      messages: messages,
      hasMoreHistory: false,
    );
  }

  void loadMoreHistory() {
    final session = state.session;
    if (session == null || state.messages.isEmpty || !state.hasMoreHistory) {
      return;
    }
    final oldestSeq = state.messages.first.seq;
    final older = _loadPage(session.id, beforeSeq: oldestSeq);
    state = state.copyWith(
      messages: <ChatMessage>[...older, ...state.messages],
      hasMoreHistory: older.length >= pageSize,
    );
  }

  // ───────────────────────────── 发送 / 生成 ─────────────────────────────

  Future<void> send(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || state.isStreaming) return;
    final session = state.session;
    if (session == null) return;

    final userMessage = _messageDao.append(
      sessionId: session.id,
      role: ChatRole.user,
      content: trimmed,
    );
    state = state.copyWith(
      messages: <ChatMessage>[...state.messages, userMessage],
      clearError: true,
    );
    // 用户消息已落库，立即刷新会话计数（生成提前返回时也不会留下过期数字）
    _refreshSessionMeta();
    await _generateReply();
  }

  /// 重新生成最后一条 assistant 回复
  Future<void> regenerateLast() async {
    if (state.isStreaming) return;
    final target = state.messages.lastWhere(
      (m) => m.role == ChatRole.assistant,
      orElse: () => throw StateError('没有可重新生成的消息'),
    );
    await _regenerate(target);
  }

  Future<void> _regenerate(ChatMessage target) async {
    final session = state.session;
    if (session == null) return;
    // 同 seq 插入新变体：先把旧变体置为非激活，避免唯一索引冲突
    _messageDao
      ..deactivateVariant(target.id)
      ..deleteFrom(session.id, target.seq + 1);
    final remaining =
        state.messages.where((m) => m.seq < target.seq).toList(growable: false);
    state = state.copyWith(messages: remaining, clearError: true);
    await _generateReply(
      variantGroup: target.variantGroup ?? target.id,
      variantIndex: target.variantIndex + 1,
      seq: target.seq,
    );
  }

  void stop() {
    _cancelToken?.cancel('user_cancelled');
  }

  void clearError() => state = state.copyWith(clearError: true);

  Future<void> _generateReply({
    String? variantGroup,
    int variantIndex = 0,
    int? seq,
  }) async {
    final card = state.card;
    final session = state.session;
    if (card == null || session == null) return;

    final settings = ref.read(appSettingsProvider);
    final settingsRepo = ref.read(settingsRepositoryProvider);
    final apiConfig = resolveApiConfig();
    if (apiConfig == null) {
      state = state.copyWith(error: '还没有可用的 API 配置，请先到「设置 → API 配置」添加。');
      _refreshSessionMeta();
      return;
    }
    // Key 允许为空：Ollama / LM Studio / LocalAI 等自建端点通常不校验鉴权。
    // 真需要鉴权时，服务端会返回 401，走统一错误提示。
    final apiKey = await settingsRepo.apiKey(apiConfig);

    // 组装提示词
    final history = _messageDao.contextWindow(session.id);
    String userInput = '';
    final historyForPrompt = <ChatMessage>[];
    if (history.isNotEmpty) {
      final last = history.last;
      if (last.role == ChatRole.user) {
        userInput = last.content;
        historyForPrompt.addAll(history.sublist(0, history.length - 1));
      } else {
        historyForPrompt.addAll(history);
        userInput = '（继续）';
      }
    }

    final builder = PromptBuilder(
      estimator: TokenEstimator(charsPerToken: settings.charsPerToken),
    );
    // 生成参数优先级：这张卡（卡库长按菜单里设的）> API 配置 > 全局默认。
    // 卡级参数存在独立的 card_generation 表里，不影响角色卡本身的结构。
    final cardGen = ref.read(cardGenerationDaoProvider).byCard(card.id);
    final effectiveContextLimit =
        cardGen?.contextLimit ?? settings.contextLimit;
    final effectiveTemperature =
        cardGen?.temperature ?? apiConfig.temperature ?? settings.temperature;
    final effectiveNarrativeMode =
        cardGen?.narrativeMode ?? settings.narrativeMode;
    final effectiveMaxReply =
        cardGen?.maxReplyLength ?? settings.maxReplyLength;
    // 主角设定可以按卡关掉：卡自带「用户」的人设时，套上全局姓名会打架。
    final usePlayerProfile = cardGen?.usePlayerProfile ?? true;
    final effectiveUserName = usePlayerProfile ? settings.userName : '';
    final effectiveUserNote = usePlayerProfile ? settings.userNote : '';
    // 状态栏：会话里有快照就用快照，否则回落到角色卡的初始状态。
    // 必须在世界书激活之前算出来：状态值里的 P3 / X2 这类编号本身就是世界书关键词。
    final statusState = session.statusState.isNotEmpty
        ? session.statusState
        : card.statusInitial;

    // 世界书：拿最近 8 条对话 + 本轮输入 + 状态栏的值做关键词扫描，
    // 概率按会话种子固定。带上状态值是为了让「人格 / 阶段」条目能被编号命中。
    final recentText = WorldBookEngine.scanText(
      recentLines: historyForPrompt.map((m) => m.content).toList(),
      userInput: userInput,
      statusState: statusState,
    );
    final world = WorldBookEngine(estimator: builder.estimator).activate(
      entries: card.worldBook,
      recentText: recentText,
      seed: session.id.hashCode,
    );
    // 被状态值触发的那几条（人格 / 阶段）单独拎出来：
    // 它们要和普通设定分开注入，并且放到 system 末尾，才压得住通用风格约束。
    final statusHint = statusState.values.map((v) => '$v').join(' ');
    final personaEntries = world.included
        .where((e) => WorldBookEngine.drivenByStatus(e, statusHint))
        .toList();
    final personaIds = personaEntries.map((e) => e.id).toSet();
    final worldText = WorldBookEngine.render(
      world.included.where((e) => !personaIds.contains(e.id)),
    );
    final personaText = WorldBookEngine.render(personaEntries);

    final payload = builder.build(
      card: card,
      history: historyForPrompt,
      userInput: userInput,
      contextLimit: effectiveContextLimit,
      reservedForReply: apiConfig.maxTokens ?? 512,
      statusState: statusState,
      worldText: worldText,
      personaText: personaText,
      // 两套系统提示词：用哪套由叙述视角决定，空串时构建器回落到内置默认
      firstPersonPrompt: settings.firstPersonPrompt,
      thirdPersonPrompt: settings.thirdPersonPrompt,
      // 成人向提示词（破限 + 尺度合成一份，玩家可改）
      adultPromptOverride: settings.adultPrompt,
      // 成人向尺度：仅在设置里主动开启时注入
      nsfwEnabled: settings.nsfwEnabled,
      // 单句对话字数上限（0 = 不限）
      maxReplyLength: effectiveMaxReply,
      narrativeMode: effectiveNarrativeMode,
      userName: effectiveUserName,
      userNote: effectiveUserNote,
    );

    // 占位行：流式期间只更新 content 单列
    final placeholder = _messageDao.append(
      sessionId: session.id,
      role: ChatRole.assistant,
      content: '',
      status: MessageStatus.streaming,
      seq: seq,
      variantGroup: variantGroup,
      variantIndex: variantIndex,
      model: apiConfig.model,
      apiConfigId: apiConfig.id,
    );

    state = state.copyWith(
      messages: <ChatMessage>[...state.messages, placeholder],
      isStreaming: true,
      clearError: true,
    );

    final cancelToken = CancelToken();
    _cancelToken = cancelToken;
    final buffer = StringBuffer();
    // 思考过程单独累积：只存下来给「查看思考过程」看，不参与任何提示词
    final reasoningBuffer = StringBuffer();
    final stopwatch = Stopwatch()..start();
    int lastFlushMs = 0;
    int? ttftMs;
    TokenUsage? usage;
    String? finishReason;

    try {
      final stream = ref.read(openAiClientProvider).streamChat(
            config: apiConfig,
            apiKey: apiKey,
            messages: payload,
            cancelToken: cancelToken,
            maxTokens: apiConfig.maxTokens,
            temperature: effectiveTemperature,
            topP: apiConfig.topP ?? settings.topP,
          );

      await for (final event in stream) {
        if (event.reasoningDelta != null) {
          reasoningBuffer.write(event.reasoningDelta);
        }
        if (event.contentDelta != null) {
          ttftMs ??= stopwatch.elapsedMilliseconds;
          buffer.write(event.contentDelta);
        }
        // 节流：每 250ms 落盘一次（正文与思考一起），避免每个 token 一次事务
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - lastFlushMs >= 250) {
          lastFlushMs = now;
          if (buffer.isNotEmpty) {
            // 状态块不该出现在气泡里，流式阶段就要剥掉
            final visible = StatusParser.stripForDisplay(buffer.toString());
            // 气泡协议输出时只显示已闭合的气泡文本，不把 JSON 原文刷到界面上
            final preview = BubbleParser.looksLikeBubbleProtocol(visible)
                ? BubbleParser.extractPartial(visible).join('\n')
                : visible;
            _messageDao.updateContent(placeholder.id, preview);
            _patchMessage(placeholder.id, content: preview);
          }
          if (reasoningBuffer.isNotEmpty) {
            final thinking = reasoningBuffer.toString();
            _messageDao.updateReasoning(placeholder.id, thinking);
            _patchMessage(placeholder.id, reasoning: thinking);
          }
        }
        if (event.usage != null) usage = event.usage;
        if (event.finishReason != null) finishReason = event.finishReason;
        if (event.isDone) break;
      }

      final elapsed = stopwatch.elapsedMilliseconds;
      // 已知键 = 当前状态 + 模板条目。作者为省 token 常只写部分初始状态，
      // 模板里的其余条目也要能被尾部「键：值」提取识别。
      final knownKeys = <String>{
        ...statusState.keys,
        ...StatusParser.seedFromTemplate(card.statusTemplate).keys,
      };
      final parsed = StatusParser.parse(
        buffer.toString(),
        knownKeys: knownKeys,
      );
      // 先按「连发多条聊天消息」协议解析气泡（必须在中文引号替换之前做，
      // 否则字符串里的 “” 被换成 " 会破坏 JSON）；解析失败回退成单条纯文本。
      final bubbleList = BubbleParser.parse(parsed.visibleText);
      final bubbles = bubbleList
          ?.map((b) => b.replaceAll('\u201c', '"').replaceAll('\u201d', '"'))
          .toList(growable: false);
      // 入库前把中文引号统一成英文引号。
      // 只靠渲染层转换是「治标」：DB 里仍是中文引号，历史消息喂回模型时
      // 模型看到的还是中文引号，会一直沿用。入库就替换，模型才能学会英文引号。
      final visibleText = parsed.visibleText
          .replaceAll('\u201c', '"')
          .replaceAll('\u201d', '"');
      final text = bubbles == null ? visibleText : bubbles.join('\n');
      // 上游返回 200 却一个正文字都没给（或者只给了一个状态块）：
      // 以前会安静地存成一条空气泡，比报错更难排查。这里直接当失败处理，
      // 让用户至少看到「上游没给正文」，而不是怀疑自己点错了。
      if (text.trim().isEmpty && reasoningBuffer.isEmpty) {
        final fr = (finishReason ?? '').toLowerCase();
        final blocked = const <String>{
          'content_filter',
          'safety',
          'prohibited_content',
          'blocklist',
          'recitation',
          'spii',
        }.contains(fr);
        throw ApiException(
          ApiErrorKind.server,
          blocked
              ? '上游的内容安全过滤拦截了这轮回复（finish_reason=$finishReason）。'
                  'Gemini 模型请确认端点接受 safety_settings，否则换个模型再试。'
              : '上游没有返回正文（finish_reason=${finishReason ?? '无'}）。'
                  '常见原因：中转把正文放进了非标准字段，或该模型不支持流式输出'
                  '（可在「设置 → API 配置」里关闭该配置的「流式输出」后重试）。',
        );
      }

      // 本地规则审校：零 token、纯确定性。只查「模型有没有拒绝写」。
      final audit = const ResponseAuditor().audit(
        raw: buffer.toString(),
        finishReason: finishReason,
      );
      // 干净就不落库：渲染层拿到空串会立刻返回 null，不用每帧解 JSON
      final auditJson = audit.isClean ? '' : audit.toJsonString();

      final promptTokens = usage?.promptTokens ??
          builder.estimator
              .estimateMessages(payload.map((e) => e['content'] ?? ''));
      final completionTokens =
          usage?.completionTokens ?? builder.estimator.estimate(text);
      final isEstimated = usage == null;

      // 合并模型给出的状态更新。
      // 快照必须在合并的同一处取：状态块入库前就被剥离了，正文里查不到，
      // 会话上的 status_state 又只有最终值 —— 不在这里留一份，
      // 导出时就还原不出「这一轮的状态栏」。
      var statusSnapshot = '';
      if (parsed.status != null && parsed.status!.isNotEmpty) {
        final merged = <String, dynamic>{...statusState, ...parsed.status!};
        _sessionDao.setStatusState(session.id, merged);
        statusSnapshot = jsonEncode(merged);
      }

      // 「连发多条」：每个气泡拆成一条独立消息（各自的 id / seq / 时间戳），
      // 不再是「一条消息带多个气泡」——每条都能单独朗读、复制、编辑、删除。
      // 第 2 条起的时间戳按 2.5 秒递增，界面据此逐条延迟显示。
      final splitBubbles =
          (bubbles != null && bubbles.length > 1) ? bubbles : null;
      final firstText = splitBubbles == null ? text : splitBubbles.first;
      final totalTokens = promptTokens + completionTokens;
      final reasoningText =
          reasoningBuffer.isEmpty ? null : reasoningBuffer.toString();

      if (splitBubbles == null) {
        _messageDao.finalize(
          placeholder.id,
          status: MessageStatus.done,
          content: firstText,
          bubbles: '',
          reasoning: reasoningText,
          tokenCount: totalTokens,
          finishReason: finishReason,
          latencyMs: elapsed,
          statusSnapshot: statusSnapshot.isEmpty ? null : statusSnapshot,
        );
        if (!audit.isClean) {
          _messageDao.setAudit(placeholder.id, auditJson);
        }
        _patchMessage(
          placeholder.id,
          content: firstText,
          bubbles: const <String>[],
          status: MessageStatus.done,
          reasoning: reasoningText,
          auditJson: auditJson,
          statusSnapshot: statusSnapshot.isEmpty ? null : statusSnapshot,
        );
      } else {
        // 第一条沿用占位消息
        _messageDao.finalize(
          placeholder.id,
          status: MessageStatus.done,
          content: firstText,
          bubbles: '',
          reasoning: reasoningText,
        );
        _patchMessage(
          placeholder.id,
          content: firstText,
          bubbles: const <String>[],
          status: MessageStatus.done,
          reasoning: reasoningText,
        );
        // 其余气泡：各插一条独立消息；整轮统计 / 审校 / 状态快照挂在最后一条
        final baseTime = nowMs();
        final extra = <ChatMessage>[];
        for (var i = 1; i < splitBubbles.length; i++) {
          final isLast = i == splitBubbles.length - 1;
          final at = baseTime + i * bubbleGapMs;
          final msg = ChatMessage(
            id: newId(),
            sessionId: session.id,
            seq: placeholder.seq + i,
            role: ChatRole.assistant,
            content: splitBubbles[i],
            status: MessageStatus.done,
            tokenCount: isLast ? totalTokens : null,
            model: placeholder.model,
            apiConfigId: placeholder.apiConfigId,
            finishReason: isLast ? finishReason : null,
            latencyMs: isLast ? elapsed : null,
            statusSnapshot: isLast ? statusSnapshot : '',
            auditJson: isLast ? auditJson : '',
            createdAt: at,
            updatedAt: at,
          );
          _messageDao.insertMessage(msg);
          if (isLast && !audit.isClean) {
            _messageDao.setAudit(msg.id, auditJson);
          }
          extra.add(msg);
        }
        state = state.copyWith(
          messages: <ChatMessage>[...state.messages, ...extra],
        );
      }
      _recordUsage(
        apiConfig: apiConfig,
        card: card,
        session: session,
        messageId: placeholder.id,
        promptTokens: promptTokens,
        completionTokens: completionTokens,
        isEstimated: isEstimated,
        costMicros: _cost(
            apiConfig.model, promptTokens, completionTokens, settingsRepo),
        latencyMs: elapsed,
        ttftMs: ttftMs,
        status: 'success',
      );
      _refreshSessionMeta();
    } on ApiException catch (e) {
      final elapsed = stopwatch.elapsedMilliseconds;
      final text = StatusParser.stripForDisplay(buffer.toString());
      final cancelled = e.kind == ApiErrorKind.cancelled;
      final promptTokens = usage?.promptTokens ??
          builder.estimator
              .estimateMessages(payload.map((x) => x['content'] ?? ''));
      final completionTokens =
          usage?.completionTokens ?? builder.estimator.estimate(text);

      _messageDao.finalize(
        placeholder.id,
        status: cancelled ? MessageStatus.cancelled : MessageStatus.error,
        content: text,
        reasoning: reasoningBuffer.isEmpty ? null : reasoningBuffer.toString(),
        tokenCount: promptTokens + completionTokens,
        latencyMs: elapsed,
        errorMessage: cancelled ? null : e.userMessage,
      );
      _patchMessage(
        placeholder.id,
        content: text,
        status: cancelled ? MessageStatus.cancelled : MessageStatus.error,
        errorMessage: cancelled ? null : e.userMessage,
      );

      // 失败/取消的请求同样计入统计（按实际已消耗 token），状态可区分
      _recordUsage(
        apiConfig: apiConfig,
        card: card,
        session: session,
        messageId: placeholder.id,
        promptTokens: promptTokens,
        completionTokens: completionTokens,
        isEstimated: usage == null,
        costMicros: _cost(
            apiConfig.model, promptTokens, completionTokens, settingsRepo),
        latencyMs: elapsed,
        ttftMs: ttftMs,
        status: cancelled ? 'cancelled' : 'error',
        errorCode: e.kind.name,
        httpStatus: e.statusCode,
      );

      if (!cancelled) {
        state = state.copyWith(error: e.userMessage);
      }
      _refreshSessionMeta();
    } catch (e) {
      final visible = StatusParser.stripForDisplay(buffer.toString());
      _messageDao.finalize(
        placeholder.id,
        status: MessageStatus.error,
        content: visible,
        errorMessage: '$e',
      );
      _patchMessage(
        placeholder.id,
        content: visible,
        status: MessageStatus.error,
        errorMessage: '$e',
      );
      state = state.copyWith(error: '生成失败：$e');
    } finally {
      _cancelToken = null;
      state = state.copyWith(isStreaming: false);
    }
  }

  int _cost(
    String model,
    int promptTokens,
    int completionTokens,
    SettingsRepository settingsRepo,
  ) {
    final pricing = settingsRepo.resolvePricing(model);
    if (pricing == null) return 0;
    return CostCalculator.costMicros(
      promptTokens: promptTokens,
      completionTokens: completionTokens,
      inputPer1M: pricing.inputPer1M,
      outputPer1M: pricing.outputPer1M,
    );
  }

  void _recordUsage({
    required ApiConfig apiConfig,
    required CharacterCard card,
    required ChatSession session,
    required String messageId,
    required int promptTokens,
    required int completionTokens,
    required bool isEstimated,
    required int costMicros,
    required int latencyMs,
    int? ttftMs,
    required String status,
    String? errorCode,
    int? httpStatus,
  }) {
    ref.read(usageDaoProvider).record(
          ApiCallLog(
            id: newId(),
            requestAt: nowMs(),
            sessionId: session.id,
            messageId: messageId,
            cardId: card.id,
            cardName: card.name,
            apiConfigId: apiConfig.id,
            model: apiConfig.model,
            status: status,
            httpStatus: httpStatus,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            totalTokens: promptTokens + completionTokens,
            isEstimated: isEstimated,
            costMicros: costMicros,
            latencyMs: latencyMs,
            ttftMs: ttftMs,
            errorCode: errorCode,
          ),
        );
    ref.read(characterRepositoryProvider).touchLastChat(card.id);
  }

  void _refreshSessionMeta() {
    final session = state.session;
    if (session == null) return;
    final refreshed = _sessionDao.byId(session.id);
    final sessions = state.card == null
        ? state.sessions
        : _sessionDao.listByCard(state.card!.id);
    state = state.copyWith(session: refreshed, sessions: sessions);
  }

  // ───────────────────────────── 消息操作 ─────────────────────────────

  void editMessage(ChatMessage message, String content) {
    final trimmed = content.trim();
    if (trimmed.isEmpty) return;
    _messageDao.updateContentById(message.id, trimmed, null);
    _patchMessage(message.id, content: trimmed, bubbles: const <String>[]);
    _removeMessageTtsCache(message);
    _refreshSessionMeta();
  }

  /// 消息内容变了/被删了，对应的 TTS 缓存也清掉（文件名里也有文本哈希，这里顺手清理旧文件）
  void _removeMessageTtsCache(ChatMessage message) {
    final cardId = state.card?.id ?? '';
    if (cardId.isEmpty) return;
    unawaited(TtsCache.removeMessage(
      cardId: cardId,
      sessionId: message.sessionId,
      messageId: message.id,
    ));
  }

  /// 编辑用户消息后重新生成：删除该条之后的全部消息并重发
  Future<void> editAndResend(ChatMessage message, String content) async {
    final session = state.session;
    if (session == null || message.role != ChatRole.user) return;
    final trimmed = content.trim();
    if (trimmed.isEmpty) return;
    _messageDao.updateContentById(message.id, trimmed, null);
    _messageDao.deleteFrom(session.id, message.seq + 1);
    _removeMessageTtsCache(message);
    for (final removed in state.messages.where((m) => m.seq > message.seq)) {
      _removeMessageTtsCache(removed);
    }
    final kept = state.messages.where((m) => m.seq <= message.seq).toList();
    final updated = kept.map((m) {
      if (m.id == message.id) return m.copyWith(content: trimmed);
      return m;
    }).toList();
    state = state.copyWith(messages: updated);
    await _generateReply();
  }

  void deleteMessage(ChatMessage message) {
    _messageDao.delete(message.id);
    _removeMessageTtsCache(message);
    state = state.copyWith(
      messages: state.messages.where((m) => m.id != message.id).toList(),
    );
    _refreshSessionMeta();
  }

  void _patchMessage(
    String id, {
    String? content,
    List<String>? bubbles,
    String? reasoning,
    String? auditJson,
    String? statusSnapshot,
    MessageStatus? status,
    String? errorMessage,
  }) {
    final updated = state.messages.map((m) {
      if (m.id != id) return m;
      return m.copyWith(
        content: content ?? m.content,
        bubbles: bubbles ?? m.bubbles,
        reasoning: reasoning ?? m.reasoning,
        auditJson: auditJson ?? m.auditJson,
        statusSnapshot: statusSnapshot ?? m.statusSnapshot,
        status: status ?? m.status,
        errorMessage: errorMessage ?? m.errorMessage,
        updatedAt: nowMs(),
      );
    }).toList();
    state = state.copyWith(messages: updated);
  }

  /// 这个会话当前实际使用的 API 配置。
  ///
  /// 优先级：会话指定的 → 全局默认。
  /// 会话指定的配置被删掉时会自动回落到全局默认（不清理会话里的残留 id）。
  ApiConfig? resolveApiConfig() {
    final repo = ref.read(settingsRepositoryProvider);
    final sessionId = state.session?.apiConfigId;
    if (sessionId != null && sessionId.isNotEmpty) {
      // 只在对话模型里找：生图模型不能拿来聊天
      for (final config in repo.chatApiConfigs()) {
        if (config.id == sessionId) return config;
      }
    }
    return repo.defaultApiConfig();
  }

  /// 当前配置是不是「跟随全局默认」（会话没有单独指定）
  bool get followsGlobalConfig {
    final id = state.session?.apiConfigId;
    return id == null || id.isEmpty;
  }

  /// 切换这个会话使用的模型。[configId] 传 null 表示跟随全局默认。
  ///
  /// 只影响之后发出的请求：已经存在的消息保留各自的模型记录。
  void switchApiConfig(String? configId) {
    final session = state.session;
    if (session == null) return;
    final normalized = (configId == null || configId.isEmpty) ? null : configId;
    _sessionDao.setApiConfigId(session.id, normalized);
    state = state.copyWith(
      session: session.copyWith(
        apiConfigId: normalized,
        clearApiConfig: normalized == null,
        updatedAt: nowMs(),
      ),
    );
  }

  /// 供 UI 展示的提示：当前会话 token 粗略占用
  String get contextUsageHint {
    final total = state.messages
        .where((m) => !m.isBusy)
        .fold<int>(0, (sum, m) => sum + (m.tokenCount ?? 0));
    if (total == 0) return '';
    return '≈${formatTokens(total)} tokens';
  }
}

final chatControllerProvider =
    NotifierProvider.family<ChatController, ChatState, String>(
  ChatController.new,
);
