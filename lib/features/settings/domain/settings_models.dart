import 'dart:convert';

class ApiConfig {
  const ApiConfig({
    required this.id,
    required this.name,
    required this.baseUrl,
    required this.model,
    this.isOpenAiCompatible = true,
    required this.keyRef,
    this.extraHeaders = const <String, String>{},
    this.maxTokens,
    this.temperature,
    this.topP,
    this.stream = true,
    this.reasoningEffort = '',
    this.kind = kindChat,
    this.imageSize = '',
    this.ttsVoice = '',
    this.isDefault = false,
    required this.createdAt,
    required this.updatedAt,
  });

  /// 用途：对话模型（聊天用）/ 生图模型（生图工作台用）/ 语音模型（朗读用）
  static const String kindChat = 'chat';
  static const String kindImage = 'image';
  static const String kindTts = 'tts';

  final String id;
  final String name;

  /// 例如 https://api.openai.com/v1（不带 /chat/completions）
  final String baseUrl;
  final String model;
  final bool isOpenAiCompatible;

  /// 指向安全存储中的键名，明文 Key 永不入库
  final String keyRef;
  final Map<String, String> extraHeaders;
  final int? maxTokens;
  final double? temperature;
  final double? topP;
  final bool stream;

  /// 思考强度：空串 = 跟随模型默认；'off' / 'low' / 'medium' / 'high'。
  ///
  /// 这里只存语义档位，具体发什么字段由 OpenAiClient 按模型家族翻译
  /// （reasoning_effort / thinking / enable_thinking / google.thinking_config）。
  final String reasoningEffort;

  /// 用途：'chat'（对话模型）/ 'image'（生图模型）/ 'tts'（语音模型）
  final String kind;

  /// 仅生图模型使用：生成尺寸，如 '1024x1024' / 'auto'；其余用途为空串
  final String imageSize;

  /// 仅语音模型使用：音色名（如 alloy / nova）；空串 = 服务端默认音色
  final String ttsVoice;
  final bool isDefault;

  bool get isImage => kind == kindImage;
  bool get isTts => kind == kindTts;
  final int createdAt;
  final int updatedAt;

  String get chatCompletionsUrl {
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.endsWith('/chat/completions')) return base;
    return '$base/chat/completions';
  }

  factory ApiConfig.fromRow(Map<String, Object?> row) {
    Map<String, String> headers = const <String, String>{};
    final rawHeaders = row['extra_headers'] as String?;
    if (rawHeaders != null && rawHeaders.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawHeaders);
        if (decoded is Map) {
          headers = decoded.map(
            (k, v) => MapEntry(k.toString(), v.toString()),
          );
        }
      } catch (_) {
        // 非法 JSON 视为无额外头
      }
    }
    return ApiConfig(
      id: row['id']! as String,
      name: (row['name'] as String?) ?? '',
      baseUrl: (row['base_url'] as String?) ?? '',
      model: (row['model'] as String?) ?? '',
      isOpenAiCompatible: ((row['is_openai_compatible'] as int?) ?? 1) == 1,
      keyRef: (row['key_ref'] as String?) ?? '',
      extraHeaders: headers,
      maxTokens: row['max_tokens'] as int?,
      temperature: (row['temperature'] as num?)?.toDouble(),
      topP: (row['top_p'] as num?)?.toDouble(),
      stream: ((row['stream'] as int?) ?? 1) == 1,
      reasoningEffort: (row['reasoning_effort'] as String?) ?? '',
      kind: ((row['kind'] as String?) ?? '').isEmpty
          ? kindChat
          : (row['kind'] as String),
      imageSize: (row['image_size'] as String?) ?? '',
      ttsVoice: (row['tts_voice'] as String?) ?? '',
      isDefault: ((row['is_default'] as int?) ?? 0) == 1,
      createdAt: (row['created_at'] as int?) ?? 0,
      updatedAt: (row['updated_at'] as int?) ?? 0,
    );
  }

  Map<String, Object?> toRow() => <String, Object?>{
        'id': id,
        'name': name,
        'base_url': baseUrl,
        'model': model,
        'is_openai_compatible': isOpenAiCompatible ? 1 : 0,
        'key_ref': keyRef,
        'extra_headers': jsonEncode(extraHeaders),
        'max_tokens': maxTokens,
        'temperature': temperature,
        'top_p': topP,
        'stream': stream ? 1 : 0,
        'reasoning_effort': reasoningEffort,
        'kind': kind,
        'image_size': imageSize,
        'tts_voice': ttsVoice,
        'is_default': isDefault ? 1 : 0,
        'created_at': createdAt,
        'updated_at': updatedAt,
      };

  ApiConfig copyWith({
    String? name,
    String? baseUrl,
    String? model,
    bool? isOpenAiCompatible,
    String? keyRef,
    Map<String, String>? extraHeaders,
    int? maxTokens,
    double? temperature,
    double? topP,
    bool? stream,
    String? reasoningEffort,
    String? kind,
    String? imageSize,
    String? ttsVoice,
    bool? isDefault,
    int? updatedAt,
  }) =>
      ApiConfig(
        id: id,
        name: name ?? this.name,
        baseUrl: baseUrl ?? this.baseUrl,
        model: model ?? this.model,
        isOpenAiCompatible: isOpenAiCompatible ?? this.isOpenAiCompatible,
        keyRef: keyRef ?? this.keyRef,
        extraHeaders: extraHeaders ?? this.extraHeaders,
        maxTokens: maxTokens ?? this.maxTokens,
        temperature: temperature ?? this.temperature,
        topP: topP ?? this.topP,
        stream: stream ?? this.stream,
        reasoningEffort: reasoningEffort ?? this.reasoningEffort,
        kind: kind ?? this.kind,
        imageSize: imageSize ?? this.imageSize,
        ttsVoice: ttsVoice ?? this.ttsVoice,
        isDefault: isDefault ?? this.isDefault,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );
}

class ModelPricing {
  const ModelPricing({
    required this.id,
    required this.modelPattern,
    required this.inputPer1M,
    required this.outputPer1M,
    this.currency = 'USD',
    required this.updatedAt,
  });

  final String id;

  /// 支持通配：`gpt-4o*`、`*mini*`
  final String modelPattern;

  /// 微单位 / 1M token
  final int inputPer1M;
  final int outputPer1M;
  final String currency;
  final int updatedAt;

  bool matches(String model) {
    final pattern = modelPattern.trim().toLowerCase();
    if (pattern.isEmpty) return false;
    final target = model.trim().toLowerCase();
    if (!pattern.contains('*')) return pattern == target;
    final regex = RegExp(
      '^${pattern.split('*').map(RegExp.escape).join('.*')}\$',
    );
    return regex.hasMatch(target);
  }

  factory ModelPricing.fromRow(Map<String, Object?> row) => ModelPricing(
        id: row['id']! as String,
        modelPattern: (row['model_pattern'] as String?) ?? '',
        inputPer1M: (row['input_per_1m'] as int?) ?? 0,
        outputPer1M: (row['output_per_1m'] as int?) ?? 0,
        currency: (row['currency'] as String?) ?? 'USD',
        updatedAt: (row['updated_at'] as int?) ?? 0,
      );

  Map<String, Object?> toRow() => <String, Object?>{
        'id': id,
        'model_pattern': modelPattern,
        'input_per_1m': inputPer1M,
        'output_per_1m': outputPer1M,
        'currency': currency,
        'updated_at': updatedAt,
      };
}

/// 设置项 key 常量，避免字符串散落
class SettingKeys {
  static const themeMode = 'theme_mode';
  static const themeAccent = 'theme_accent';
  static const themeSpot = 'theme_spot';
  static const navOrder = 'nav_order';
  static const defaultApiConfigId = 'default_api_config_id';
  static const contextLimit = 'context_limit';
  static const temperature = 'temperature';
  static const topP = 'top_p';
  static const streamEnabled = 'stream_enabled';
  static const charsPerToken = 'chars_per_token';
  static const outputRatio = 'output_ratio';
  static const editorDraft = 'editor_draft';
  static const libraryViewMode = 'library_view_mode';

  /// 旧版全局系统提示词。**已停用，仅用于迁移**：
  /// 读取时若没有 [promptThirdPerson]，就用它当第三人称的初值。
  static const systemPrompt = 'system_prompt';

  /// 第一人称系统提示词。空串 = 用内置默认（PromptBuilder.defaultFirstPersonPrompt）。
  static const promptFirstPerson = 'prompt_first_person';

  /// 第三人称系统提示词。空串 = 用内置默认。
  static const promptThirdPerson = 'prompt_third_person';

  /// 成人向提示词（破限 + 尺度合成的一份）。空串 = 内置默认。
  static const promptAdult = 'prompt_adult';

  /// 生图画面描述技能（可编辑，空 = 用内置默认）
  static const promptImageSkill = 'prompt_image_skill';

  /// 旧版拆开的两段，**已停用，仅用于迁移**。
  static const promptJailbreak = 'prompt_jailbreak';
  static const promptNsfw = 'prompt_nsfw';

  /// 是否已通过「关于页连点软件名」解锁成人向设置分区。
  static const nsfwUnlocked = 'nsfw_unlocked';

  /// 成人向提示词是否启用（仅在已解锁时可改）。
  static const nsfwEnabled = 'nsfw_enabled';

  /// 单次回复的总字数上限（0 = 不限制）。
  static const maxReplyLength = 'max_reply_length';

  /// 叙述视角：character（角色扮演第一人称）/ author（作者第三人称全知）。
  static const narrativeMode = 'narrative_mode';

  /// 主角姓名：气泡里的 {{user}} / user 会替换成它，也会注入系统提示词。
  static const userName = 'user_name';

  /// 主角补充设定（性别、年龄、外貌…），追加进系统提示词。
  static const userNote = 'user_note';
}

class AppSettings {
  const AppSettings({
    this.themeMode = 'system',
    this.themeAccent = '',
    this.themeSpot = '',
    this.navOrder = const <String>['characters', 'stats', 'editor', 'settings'],
    this.defaultApiConfigId,
    this.contextLimit = 16384,
    this.temperature = 0.9,
    this.topP = 1.0,
    this.streamEnabled = true,
    this.charsPerToken = 3.0,
    this.outputRatio = 1.0,
    this.libraryViewMode = 'grid',
    this.firstPersonPrompt = '',
    this.thirdPersonPrompt = '',
    this.adultPrompt = '',
    this.imageSkillPrompt = '',
    this.nsfwUnlocked = false,
    this.nsfwEnabled = false,
    this.maxReplyLength = 300,
    this.narrativeMode = 'character',
    this.userName = '',
    this.userNote = '',
  });

  final String themeMode;

  /// 主题色（十六进制，如 #7FBEE8）；空串 = 默认淡蓝
  final String themeAccent;

  /// 点缀色（十六进制，如 #E879A9）；空串 = 默认粉红
  final String themeSpot;

  final List<String> navOrder;
  final String? defaultApiConfigId;

  /// 上下文上限（token）。默认 16384 而不是 4096：
  /// 重度卡的 system（人设 + 世界书 + 状态规则 + 提示词）就要 5~7k，
  /// 4096 连 system 都装不下，历史预算直接是负数。
  final int contextLimit;
  final double temperature;
  final double topP;
  final bool streamEnabled;

  /// 估算规则：平均多少字符 ≈ 1 token（中英混排经验值 2.5~4）
  final double charsPerToken;

  /// 无 usage 时按输入 token × 该比例估算输出
  final double outputRatio;
  final String libraryViewMode;

  /// 第一人称系统提示词。空串 = 用内置默认。
  final String firstPersonPrompt;

  /// 第三人称系统提示词。空串 = 用内置默认。
  final String thirdPersonPrompt;

  /// 成人向提示词（破限 + 尺度合成的一份）。空串 = 用内置默认。
  final String adultPrompt;

  /// 生图画面描述技能（生图工作台「AI 描述当前画面」的系统提示词）。空串 = 用内置默认。
  final String imageSkillPrompt;

  /// 是否已解锁成人向分区（关于页连点软件名后置 true）
  final bool nsfwUnlocked;

  /// 成人向提示词是否启用
  final bool nsfwEnabled;

  /// 单次回复的总字数上限（0 = 不限制）
  final int maxReplyLength;

  /// 叙述视角：'character' = 角色扮演第一人称；'author' = 作者第三人称全知
  final String narrativeMode;

  /// 主角姓名。空串 = 不做替换（气泡里原样显示 {{user}} / user）。
  final String userName;

  /// 主角补充设定，追加进系统提示词；空串 = 不注入。
  final String userNote;

  AppSettings copyWith({
    String? themeMode,
    String? themeAccent,
    String? themeSpot,
    List<String>? navOrder,
    String? defaultApiConfigId,
    int? contextLimit,
    double? temperature,
    double? topP,
    bool? streamEnabled,
    double? charsPerToken,
    double? outputRatio,
    String? libraryViewMode,
    String? firstPersonPrompt,
    String? thirdPersonPrompt,
    String? adultPrompt,
    String? imageSkillPrompt,
    bool? nsfwUnlocked,
    bool? nsfwEnabled,
    int? maxReplyLength,
    String? narrativeMode,
    String? userName,
    String? userNote,
  }) =>
      AppSettings(
        themeMode: themeMode ?? this.themeMode,
        themeAccent: themeAccent ?? this.themeAccent,
        themeSpot: themeSpot ?? this.themeSpot,
        navOrder: navOrder ?? this.navOrder,
        defaultApiConfigId: defaultApiConfigId ?? this.defaultApiConfigId,
        contextLimit: contextLimit ?? this.contextLimit,
        temperature: temperature ?? this.temperature,
        topP: topP ?? this.topP,
        streamEnabled: streamEnabled ?? this.streamEnabled,
        charsPerToken: charsPerToken ?? this.charsPerToken,
        outputRatio: outputRatio ?? this.outputRatio,
        libraryViewMode: libraryViewMode ?? this.libraryViewMode,
        firstPersonPrompt: firstPersonPrompt ?? this.firstPersonPrompt,
        thirdPersonPrompt: thirdPersonPrompt ?? this.thirdPersonPrompt,
        adultPrompt: adultPrompt ?? this.adultPrompt,
        imageSkillPrompt: imageSkillPrompt ?? this.imageSkillPrompt,
        nsfwUnlocked: nsfwUnlocked ?? this.nsfwUnlocked,
        nsfwEnabled: nsfwEnabled ?? this.nsfwEnabled,
        maxReplyLength: maxReplyLength ?? this.maxReplyLength,
        narrativeMode: narrativeMode ?? this.narrativeMode,
        userName: userName ?? this.userName,
        userNote: userNote ?? this.userNote,
      );
}
