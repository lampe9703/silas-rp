import 'dart:convert';

import '../../../core/prompt/response_auditor.dart';

enum ChatRole { system, user, assistant }

enum MessageStatus { pending, streaming, done, error, cancelled }

extension ChatRoleX on ChatRole {
  String get wire => name;
  static ChatRole parse(String? value) => ChatRole.values.firstWhere(
        (r) => r.name == value,
        orElse: () => ChatRole.assistant,
      );
}

extension MessageStatusX on MessageStatus {
  static MessageStatus parse(String? value) => MessageStatus.values.firstWhere(
        (s) => s.name == value,
        orElse: () => MessageStatus.done,
      );
  bool get isTerminal =>
      this != MessageStatus.pending && this != MessageStatus.streaming;
}

class ChatSession {
  const ChatSession({
    required this.id,
    required this.cardId,
    this.title = '',
    this.greetingSeq = 0,
    this.messageCount = 0,
    this.previewText = '',
    this.lastMessageAt,
    this.lastMessageRole,
    this.isArchived = false,
    this.statusState = const <String, dynamic>{},
    this.apiConfigId,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String cardId;
  final String title;
  final int greetingSeq;
  final int messageCount;
  final String previewText;
  final int? lastMessageAt;
  final String? lastMessageRole;
  final bool isArchived;

  /// 状态栏当前值（随对话推进，由模型输出的状态块更新）
  final Map<String, dynamic> statusState;

  /// 这个会话指定的 API 配置；null = 跟随全局默认
  final String? apiConfigId;
  final int createdAt;
  final int updatedAt;

  factory ChatSession.fromRow(Map<String, Object?> row) => ChatSession(
        id: row['id']! as String,
        cardId: row['card_id']! as String,
        title: (row['title'] as String?) ?? '',
        greetingSeq: (row['greeting_seq'] as int?) ?? 0,
        messageCount: (row['message_count'] as int?) ?? 0,
        previewText: (row['preview_text'] as String?) ?? '',
        lastMessageAt: row['last_message_at'] as int?,
        lastMessageRole: row['last_message_role'] as String?,
        isArchived: ((row['is_archived'] as int?) ?? 0) == 1,
        statusState: _decodeStatus(row['status_state']),
        apiConfigId: row['api_config_id'] as String?,
        createdAt: (row['created_at'] as int?) ?? 0,
        updatedAt: (row['updated_at'] as int?) ?? 0,
      );

  static Map<String, dynamic> _decodeStatus(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return const <String, dynamic>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return <String, dynamic>{
          for (final e in decoded.entries) e.key.toString(): e.value,
        };
      }
    } catch (_) {
      // 忽略损坏的状态数据
    }
    return const <String, dynamic>{};
  }

  ChatSession copyWith({
    String? title,
    int? greetingSeq,
    int? messageCount,
    String? previewText,
    int? lastMessageAt,
    String? lastMessageRole,
    bool? isArchived,
    Map<String, dynamic>? statusState,
    String? apiConfigId,
    bool clearApiConfig = false,
    int? updatedAt,
  }) =>
      ChatSession(
        id: id,
        cardId: cardId,
        title: title ?? this.title,
        greetingSeq: greetingSeq ?? this.greetingSeq,
        messageCount: messageCount ?? this.messageCount,
        previewText: previewText ?? this.previewText,
        lastMessageAt: lastMessageAt ?? this.lastMessageAt,
        lastMessageRole: lastMessageRole ?? this.lastMessageRole,
        isArchived: isArchived ?? this.isArchived,
        statusState: statusState ?? this.statusState,
        apiConfigId: clearApiConfig ? null : (apiConfigId ?? this.apiConfigId),
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );
}

class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.sessionId,
    required this.seq,
    required this.role,
    this.content = '',
    this.bubbles = const <String>[],
    this.reasoning = '',
    this.auditJson = '',
    this.statusSnapshot = '',
    this.status = MessageStatus.done,
    this.variantGroup,
    this.variantIndex = 0,
    this.isActiveVariant = true,
    this.excludedFromContext = false,
    this.tokenCount,
    this.model,
    this.apiConfigId,
    this.errorMessage,
    this.finishReason,
    this.latencyMs,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String sessionId;
  final int seq;
  final ChatRole role;
  final String content;

  /// 「连发多条聊天消息」协议解析出的气泡列表。
  ///
  /// 空列表 = 单条消息（老数据或回退纯文本）；非空时 [content] 为各气泡
  /// 按换行拼接的文本（导出、上下文、朗读都用 content），界面按这里逐条渲染。
  final List<String> bubbles;

  /// 模型的思考过程（reasoning_content）。
  ///
  /// 只用于「查看思考过程」，**绝不进入上下文**：喂回模型会污染后续输出。
  /// 不是所有模型都返回，没有时为空串。
  final String reasoning;

  /// 本地审校结果的 JSON。空串 = 这条消息还没审校过（旧版本消息）。
  final String auditJson;

  /// 这一轮结束后状态栏的快照（JSON 对象）。
  ///
  /// 状态块入库前就被剥离了，正文里查不到；会话上的 status_state 只有最终值。
  /// 要还原「每一轮的状态栏」只能在这里留一份。空串 = 这条消息没产生状态
  /// （用户消息、出错消息、或升级前的老消息）。
  final String statusSnapshot;
  final MessageStatus status;
  final String? variantGroup;
  final int variantIndex;
  final bool isActiveVariant;
  final bool excludedFromContext;
  final int? tokenCount;
  final String? model;
  final String? apiConfigId;
  final String? errorMessage;
  final String? finishReason;
  final int? latencyMs;
  final int createdAt;
  final int updatedAt;

  bool get isUser => role == ChatRole.user;
  bool get isAssistant => role == ChatRole.assistant;
  bool get isBusy =>
      status == MessageStatus.pending || status == MessageStatus.streaming;

  factory ChatMessage.fromRow(Map<String, Object?> row) => ChatMessage(
        id: row['id']! as String,
        sessionId: row['session_id']! as String,
        seq: (row['seq'] as int?) ?? 0,
        role: ChatRoleX.parse(row['role'] as String?),
        content: (row['content'] as String?) ?? '',
        bubbles: _decodeBubbles(row['bubbles']),
        reasoning: (row['reasoning'] as String?) ?? '',
        auditJson: (row['audit'] as String?) ?? '',
        statusSnapshot: (row['status_snapshot'] as String?) ?? '',
        status: MessageStatusX.parse(row['status'] as String?),
        variantGroup: row['variant_group'] as String?,
        variantIndex: (row['variant_index'] as int?) ?? 0,
        isActiveVariant: ((row['is_active_variant'] as int?) ?? 1) == 1,
        excludedFromContext: ((row['excluded_from_context'] as int?) ?? 0) == 1,
        tokenCount: row['token_count'] as int?,
        model: row['model'] as String?,
        apiConfigId: row['api_config_id'] as String?,
        errorMessage: row['error_message'] as String?,
        finishReason: row['finish_reason'] as String?,
        latencyMs: row['latency_ms'] as int?,
        createdAt: (row['created_at'] as int?) ?? 0,
        updatedAt: (row['updated_at'] as int?) ?? 0,
      );

  static List<String> _decodeBubbles(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return const <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<String>()
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(growable: false);
      }
    } catch (_) {
      // 损坏的 bubbles 数据按单条消息处理
    }
    return const <String>[];
  }

  Map<String, Object?> toRow() => <String, Object?>{
        'id': id,
        'session_id': sessionId,
        'seq': seq,
        'role': role.name,
        'content': content,
        'bubbles': bubbles.isEmpty ? '' : jsonEncode(bubbles),
        'status': status.name,
        'variant_group': variantGroup,
        'variant_index': variantIndex,
        'is_active_variant': isActiveVariant ? 1 : 0,
        'excluded_from_context': excludedFromContext ? 1 : 0,
        'status_snapshot': statusSnapshot,
        'token_count': tokenCount,
        'model': model,
        'api_config_id': apiConfigId,
        'error_message': errorMessage,
        'finish_reason': finishReason,
        'latency_ms': latencyMs,
        'created_at': createdAt,
        'updated_at': updatedAt,
      };

  /// 解析后的审校报告；没审校过返回 null。
  AuditReport? get audit => AuditReport.fromJsonString(auditJson);

  /// 解析后的状态栏快照；没有快照返回 null。
  Map<String, dynamic>? get statusValues {
    if (statusSnapshot.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(statusSnapshot);
      if (decoded is! Map) return null;
      return <String, dynamic>{
        for (final e in decoded.entries) e.key.toString(): e.value,
      };
    } catch (_) {
      return null;
    }
  }

  ChatMessage copyWith({
    String? content,
    List<String>? bubbles,
    String? reasoning,
    String? auditJson,
    String? statusSnapshot,
    MessageStatus? status,
    bool? isActiveVariant,
    bool? excludedFromContext,
    int? tokenCount,
    String? model,
    String? apiConfigId,
    String? errorMessage,
    String? finishReason,
    int? latencyMs,
    int? updatedAt,
  }) =>
      ChatMessage(
        id: id,
        sessionId: sessionId,
        seq: seq,
        role: role,
        content: content ?? this.content,
        bubbles: bubbles ?? this.bubbles,
        reasoning: reasoning ?? this.reasoning,
        auditJson: auditJson ?? this.auditJson,
        statusSnapshot: statusSnapshot ?? this.statusSnapshot,
        status: status ?? this.status,
        variantGroup: variantGroup,
        variantIndex: variantIndex,
        isActiveVariant: isActiveVariant ?? this.isActiveVariant,
        excludedFromContext: excludedFromContext ?? this.excludedFromContext,
        tokenCount: tokenCount ?? this.tokenCount,
        model: model ?? this.model,
        apiConfigId: apiConfigId ?? this.apiConfigId,
        errorMessage: errorMessage ?? this.errorMessage,
        finishReason: finishReason ?? this.finishReason,
        latencyMs: latencyMs ?? this.latencyMs,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );
}
