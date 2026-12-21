/// 生图（图片生成）的轻量参数：由一条用途为「生图模型」的 API 配置换算而来。
///
/// 配置本体、Key 与用途都统一存在 api_configs（见 [ApiConfig]）；
/// 这里只保留生图客户端真正需要的那三个字段。
class ImageGenConfig {
  const ImageGenConfig({
    this.baseUrl = '',
    this.model = '',
    this.size = defaultSize,
  });

  static const String defaultSize = '1024x1024';

  /// 常用尺寸：正方形 / 竖图 / 横图 / 小图 / 由服务端决定
  static const List<MapEntry<String, String>> sizes = <MapEntry<String, String>>[
    MapEntry('1024x1024', '1024×1024 · 正方形'),
    MapEntry('1024x1536', '1024×1536 · 竖图'),
    MapEntry('1536x1024', '1536×1024 · 横图'),
    MapEntry('512x512', '512×512 · 小图'),
    MapEntry('auto', 'auto · 由服务端决定'),
  ];

  final String baseUrl;
  final String model;
  final String size;

  bool get isConfigured =>
      baseUrl.trim().isNotEmpty && model.trim().isNotEmpty;

  ImageGenConfig copyWith({String? baseUrl, String? model, String? size}) =>
      ImageGenConfig(
        baseUrl: baseUrl ?? this.baseUrl,
        model: model ?? this.model,
        size: size ?? this.size,
      );
}

/// 全局图库（不归属任何角色卡）的 card_id 占位值。
///
/// 全局工作台生成的图片直接记这个值；删除角色卡时，该卡的图片也会改挂到它名下，
/// 从而保留在全局图库中，不再出现在任何角色卡的图库。
const String kGlobalImageScopeId = '__global__';

/// 一张已生成的图片。文件落在应用支持目录 `images/<cardId>/<id>.<ext>`，
/// 数据库只存相对路径（绝对路径在换机/重装后会失效）。
///
/// 图库按 [cardId] 隔离：不同角色卡之间互不可见。
class GeneratedImage {
  const GeneratedImage({
    required this.id,
    required this.cardId,
    this.sessionId,
    this.messageId,
    this.prompt = '',
    this.negativePrompt = '',
    this.model = '',
    this.size = '',
    required this.filePath,
    required this.createdAt,
  });

  final String id;
  final String cardId;

  /// 生成时所在的会话（仅作溯源，不参与图库筛选）
  final String? sessionId;

  /// 从哪条消息的「生成当前图片」发起的（仅作溯源）
  final String? messageId;
  final String prompt;
  final String negativePrompt;
  final String model;
  final String size;
  final String filePath;
  final int createdAt;

  /// 是否属于全局图库（不归属任何角色卡）
  bool get isGlobalScope => cardId == kGlobalImageScopeId;

  factory GeneratedImage.fromRow(Map<String, Object?> row) => GeneratedImage(
        id: row['id']! as String,
        cardId: row['card_id']! as String,
        sessionId: row['session_id'] as String?,
        messageId: row['message_id'] as String?,
        prompt: (row['prompt'] as String?) ?? '',
        negativePrompt: (row['negative'] as String?) ?? '',
        model: (row['model'] as String?) ?? '',
        size: (row['size'] as String?) ?? '',
        filePath: (row['file_path'] as String?) ?? '',
        createdAt: (row['created_at'] as int?) ?? 0,
      );
}

/// 提示词字块：一张卡下可复用的生图提示词（AI 描述画面自动保存，或手动存下）。
class ImagePromptBlock {
  const ImagePromptBlock({
    required this.id,
    required this.cardId,
    this.title = '',
    this.content = '',
    this.negative = '',
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String cardId;
  final String title;
  final String content;
  final String negative;
  final int createdAt;
  final int updatedAt;

  factory ImagePromptBlock.fromRow(Map<String, Object?> row) =>
      ImagePromptBlock(
        id: row['id']! as String,
        cardId: row['card_id']! as String,
        title: (row['title'] as String?) ?? '',
        content: (row['content'] as String?) ?? '',
        negative: (row['negative'] as String?) ?? '',
        createdAt: (row['created_at'] as int?) ?? 0,
        updatedAt: (row['updated_at'] as int?) ?? 0,
      );

  ImagePromptBlock copyWith({
    String? title,
    String? content,
    String? negative,
    int? updatedAt,
  }) =>
      ImagePromptBlock(
        id: id,
        cardId: cardId,
        title: title ?? this.title,
        content: content ?? this.content,
        negative: negative ?? this.negative,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );
}
