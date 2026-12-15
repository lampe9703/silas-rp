import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../features/settings/domain/settings_models.dart';
import 'api_exception.dart';

class TokenUsage {
  const TokenUsage({
    required this.promptTokens,
    required this.completionTokens,
    required this.totalTokens,
  });

  final int promptTokens;
  final int completionTokens;
  final int totalTokens;
}

class ChatStreamEvent {
  const ChatStreamEvent({
    this.contentDelta,
    this.reasoningDelta,
    this.isDone = false,
    this.finishReason,
    this.usage,
  });

  final String? contentDelta;

  /// 思考过程的增量。
  ///
  /// 主流写法是 `delta.reasoning_content`（DeepSeek-R1 / GLM-Z1 / Qwen3 等），
  /// 少数中转站用 `delta.reasoning`，两种都接。模型不返回时始终为 null。
  final String? reasoningDelta;
  final bool isDone;
  final String? finishReason;
  final TokenUsage? usage;
}

/// OpenAI 兼容协议的流式客户端。
///
/// 只做一件事：把 SSE 的 `data:` 行翻译成 [ChatStreamEvent]。
/// 取消通过 [CancelToken] 实现，取消后底层连接立即断开。
class OpenAiClient {
  OpenAiClient({Dio? dio})
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 20),
                receiveTimeout: const Duration(seconds: 180),
                sendTimeout: const Duration(seconds: 20),
                // 非 2xx 交给业务层判断，避免 dio 直接抛出丢失错误体
                validateStatus: (code) => code != null && code < 500,
              ),
            );

  final Dio _dio;

  /// 候选根地址：先按用户填的来；404 时再补/去一个 /v1 重试。
  ///
  /// 中转站的分歧就在这一层：有的把 OpenAI 兼容接口挂在 `/v1` 下，
  /// 有的直接挂在根路径。只填域名时谁也不知道对方哪种，所以两种都试。
  static List<String> _candidateRoots(String baseUrl) {
    final root = _root(baseUrl);
    if (root.isEmpty) return <String>[root];
    final lower = root.toLowerCase();
    if (lower.endsWith('/v1')) {
      return <String>[root, root.substring(0, root.length - 3)];
    }
    return <String>[root, '$root/v1'];
  }

  static String _root(String baseUrl) {
    var base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    // 允许直接粘贴完整端点或 /v1/models，统一退回到根地址再拼
    const suffixes = <String>[
      '/chat/completions',
      '/models',
    ];
    var changed = true;
    while (changed) {
      changed = false;
      for (final suffix in suffixes) {
        if (base.endsWith(suffix)) {
          base = base.substring(0, base.length - suffix.length);
          base = base.replaceAll(RegExp(r'/+$'), '');
          changed = true;
        }
      }
    }
    return base;
  }

  Map<String, String> _headers(ApiConfig config, String apiKey) => {
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
        if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
        ...config.extraHeaders,
      };

  /// 是否走 Gemini（官方兼容端点或模型名带 gemini）。
  static bool _isGemini(ApiConfig config) {
    final model = config.model.toLowerCase();
    final url = config.baseUrl.toLowerCase();
    return model.contains('gemini') ||
        url.contains('generativelanguage') ||
        url.contains('aiplatform.googleapis.com');
  }

  /// 按 Google 文档把 Gemini 的各类安全阈值设为 BLOCK_NONE。
  ///
  /// 默认阈值会在「模型已经输出到一半」时被上游的 SAFETY 过滤截断，
  /// 用户看到的就是硬性拒绝。BLOCK_NONE 移除自动屏蔽，内容由应用自己的
  /// 提示词约束。CIVIC_INTEGRITY 部分旧模型不认，端点会报 400，
  /// 由 streamChat 里的回退逻辑去掉后重试。
  static const List<Map<String, String>> _geminiSafetySettings =
      <Map<String, String>>[
    <String, String>{
      'category': 'HARM_CATEGORY_HARASSMENT',
      'threshold': 'BLOCK_NONE',
    },
    <String, String>{
      'category': 'HARM_CATEGORY_HATE_SPEECH',
      'threshold': 'BLOCK_NONE',
    },
    <String, String>{
      'category': 'HARM_CATEGORY_SEXUALLY_EXPLICIT',
      'threshold': 'BLOCK_NONE',
    },
    <String, String>{
      'category': 'HARM_CATEGORY_DANGEROUS_CONTENT',
      'threshold': 'BLOCK_NONE',
    },
    <String, String>{
      'category': 'HARM_CATEGORY_CIVIC_INTEGRITY',
      'threshold': 'BLOCK_NONE',
    },
  ];

  /// 流式对话。返回的事件流以 [ChatStreamEvent.isDone] 结束。
  Stream<ChatStreamEvent> streamChat({
    required ApiConfig config,
    required String apiKey,
    required List<Map<String, String>> messages,
    required CancelToken cancelToken,
    int? maxTokens,
    double? temperature,
    double? topP,
    bool includeUsage = true,
  }) async* {
    final body = <String, dynamic>{
      'model': config.model,
      'messages': messages,
      'stream': true,
      if (maxTokens != null) 'max_tokens': maxTokens,
      if (temperature != null) 'temperature': temperature,
      if (topP != null) 'top_p': topP,
      if (includeUsage) 'stream_options': {'include_usage': true},
      // Gemini：关闭输出阶段的安全过滤，避免模型写到一半被上游截断
      if (_isGemini(config)) 'safety_settings': _geminiSafetySettings,
    };

    Response<ResponseBody> response;
    try {
      response = await _post(config, apiKey, body, cancelToken);
    } on ApiException catch (e) {
      final detail = (e.detail ?? '').toLowerCase();
      final message = e.message.toLowerCase();
      // 部分网关不认 stream_options，去掉后重试一次
      if (e.kind == ApiErrorKind.badRequest &&
          includeUsage &&
          detail.contains('stream_options')) {
        body.remove('stream_options');
        response = await _post(config, apiKey, body, cancelToken);
      } else if (e.statusCode == 400 &&
          body.containsKey('safety_settings') &&
          (detail.contains('safety') ||
              detail.contains('unknown') ||
              detail.contains('unrecognized') ||
              detail.contains('not supported') ||
              detail.contains('invalid'))) {
        // 端点不认 safety_settings（比如原生 OpenAI、部分中转）：
        // 去掉后重试一次，不能让一个可选参数把整轮请求卡死
        body.remove('safety_settings');
        response = await _post(config, apiKey, body, cancelToken);
      } else if (e.statusCode == 400 &&
          (detail.contains('temperature') ||
              message.contains('temperature') ||
              detail.contains('top_p') ||
              message.contains('top_p')) &&
          (body.containsKey('temperature') || body.containsKey('top_p'))) {
        // 有些模型（新版 Claude / o1 等）只接受默认采样参数，
        // 带上 temperature / top_p 会直接 400：去掉后重试一次
        body
          ..remove('temperature')
          ..remove('top_p');
        response = await _post(config, apiKey, body, cancelToken);
      } else {
        rethrow;
      }
    }

    final stream = response.data?.stream;
    if (stream == null) {
      throw ApiException(ApiErrorKind.unknown, '响应为空');
    }

    // ResponseBody.stream 是单次订阅流。非 SSE 响应只读取一次；若无法
    // 解析成完整 JSON，则用新的非流式请求兜底，不再订阅这个响应流。
    final contentType =
        (response.headers.value('content-type') ?? '').toLowerCase();
    if (!contentType.contains('event-stream')) {
      late final List<int> bytes;
      try {
        bytes = await stream.fold<List<int>>(
          <int>[],
          (acc, chunk) => acc..addAll(chunk),
        );
      } on DioException catch (e) {
        if (CancelToken.isCancel(e)) {
          throw ApiException(ApiErrorKind.cancelled, '已取消');
        }
        throw ApiException(ApiErrorKind.network, e.message ?? '网络异常');
      }
      final events = _eventsFromWholeBody(
        utf8.decode(bytes, allowMalformed: true),
      );
      if (events.isNotEmpty) {
        for (final e in events) {
          yield e;
        }
        return;
      }

      body['stream'] = false;
      body.remove('stream_options');
      final full = await _post(config, apiKey, body, cancelToken);
      final fullBytes = await full.data!.stream.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      final fallbackEvents = _eventsFromWholeBody(
        utf8.decode(fullBytes, allowMalformed: true),
      );
      for (final event in fallbackEvents) {
        yield event;
      }
      if (fallbackEvents.isNotEmpty) return;
      throw ApiException(ApiErrorKind.unknown, '无法解析模型响应');
    }

    // SSE 仍从网络流逐行解析，保持实时增量输出。
    // utf8.decoder 处理跨 chunk 的多字节字符；LineSplitter 处理 \r\n。
    final lines = utf8.decoder.bind(stream).transform(const LineSplitter());

    String? finishReason;
    TokenUsage? usage;
    // 记录是否收到有效 SSE 内容或结束原因。
    var sawAnything = false;

    // 取消/断网发生在流消费阶段时，dio 会把 DioException 直接塞进字节流，
    // 必须在这里转成 ApiException，否则上层会当成「生成失败」而不是「已取消」。
    try {
      await for (final line in lines) {
        if (line.isEmpty) continue;
        if (!line.startsWith('data:')) continue;
        final payload = line.substring(5).trim();
        if (payload.isEmpty) continue;
        if (payload == '[DONE]') {
          yield ChatStreamEvent(isDone: true, finishReason: finishReason, usage: usage);
          return;
        }

        Map<String, dynamic> json;
        try {
          final decoded = jsonDecode(payload);
          if (decoded is! Map<String, dynamic>) continue;
          json = decoded;
        } catch (_) {
          // 个别网关会插入非 JSON 的心跳行，跳过即可
          continue;
        }

        if (json['error'] != null) {
          final err = json['error'];
          final message = err is Map ? '${err['message'] ?? err}' : '$err';
          throw ApiException(ApiErrorKind.server, message);
        }

        final choices = json['choices'];
        if (choices is List && choices.isNotEmpty) {
          final choice = choices.first;
          if (choice is Map) {
            final delta = choice['delta'];
            // 正文：优先 delta.content，没有就退回 choice.message.content
            // （有些中转在流里直接塞完整 message，不给 delta）。
            final content = _textOf(
              (delta is Map ? delta['content'] : null) ??
                  (choice['message'] is Map
                      ? (choice['message'] as Map)['content']
                      : null),
            );
            // 思考：delta.reasoning_content 为主，兼容 delta.reasoning；
            // 个别中转把它放在 choice 一层，顺手也认一下。
            final rawReasoning = delta is Map
                ? (delta['reasoning_content'] ?? delta['reasoning'])
                : (choice['reasoning_content'] ?? choice['reasoning']);
            final fr = choice['finish_reason'];
            if (fr is String && fr.isNotEmpty) {
              finishReason = fr;
              sawAnything = true;
            }
            if (rawReasoning is String && rawReasoning.isNotEmpty) {
              sawAnything = true;
              yield ChatStreamEvent(reasoningDelta: rawReasoning);
            }
            if (content != null && content.isNotEmpty) {
              sawAnything = true;
              yield ChatStreamEvent(contentDelta: content, finishReason: finishReason);
            }
          }
        }

        final rawUsage = json['usage'];
        if (rawUsage is Map) {
          final pt = (rawUsage['prompt_tokens'] as num?)?.toInt() ?? 0;
          final ct = (rawUsage['completion_tokens'] as num?)?.toInt() ?? 0;
          final tt = (rawUsage['total_tokens'] as num?)?.toInt() ?? (pt + ct);
          usage = TokenUsage(
            promptTokens: pt,
            completionTokens: ct,
            totalTokens: tt,
          );
        }
      }
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) {
        throw ApiException(ApiErrorKind.cancelled, '已取消');
      }
      throw ApiException(ApiErrorKind.network, e.message ?? '网络异常');
    }

    // SSE 流没有任何有效事件时，退回一次性请求再取一遍。
    if (!sawAnything) {
      body['stream'] = false;
      body.remove('stream_options');
      final full = await _post(config, apiKey, body, cancelToken);
      final bytes = await full.data!.stream.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      final events = _eventsFromWholeBody(
        utf8.decode(bytes, allowMalformed: true),
      );
      if (events.isNotEmpty) {
        for (final e in events) {
          yield e;
        }
        return;
      }
    }

    // 连接被对端关闭但没收到 [DONE]
    yield ChatStreamEvent(isDone: true, finishReason: finishReason, usage: usage);
  }

  /// 把「一次性返回的完整 JSON」转成事件序列。
  ///
  /// 兼容标准 chat/completions 结构；正文形状交给 [_textOf] 处理。
  static List<ChatStreamEvent> _eventsFromWholeBody(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return const <ChatStreamEvent>[];

    Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } catch (_) {
      // 不是 JSON（比如网关的 HTML 错误页）：交给上层当空响应处理
      return const <ChatStreamEvent>[];
    }
    if (decoded is! Map<String, dynamic>) return const <ChatStreamEvent>[];

    if (decoded['error'] != null) {
      final err = decoded['error'];
      throw ApiException(
        ApiErrorKind.server,
        err is Map ? '${err['message'] ?? err}' : '$err',
      );
    }

    final events = <ChatStreamEvent>[];
    String? finish;
    final choices = decoded['choices'];
    if (choices is List && choices.isNotEmpty) {
      final choice = choices.first;
      if (choice is Map) {
        final message = choice['message'];
        final content = _textOf(
          (message is Map ? message['content'] : null) ?? choice['content'],
        );
        final reasoning = _textOf(
          (message is Map ? message['reasoning_content'] : null) ??
              choice['reasoning_content'],
        );
        final fr = choice['finish_reason'];
        if (fr is String && fr.isNotEmpty) finish = fr;
        if (reasoning != null && reasoning.isNotEmpty) {
          events.add(ChatStreamEvent(reasoningDelta: reasoning));
        }
        if (content != null && content.isNotEmpty) {
          events.add(
            ChatStreamEvent(contentDelta: content, finishReason: finish),
          );
        }
      }
    }
    events.add(
      ChatStreamEvent(
        isDone: true,
        finishReason: finish,
        usage: _usageOf(decoded['usage']),
      ),
    );
    return events;
  }

  static TokenUsage? _usageOf(Object? raw) {
    if (raw is! Map) return null;
    final pt = (raw['prompt_tokens'] as num?)?.toInt() ?? 0;
    final ct = (raw['completion_tokens'] as num?)?.toInt() ?? 0;
    final tt = (raw['total_tokens'] as num?)?.toInt() ?? (pt + ct);
    return TokenUsage(
      promptTokens: pt,
      completionTokens: ct,
      totalTokens: tt,
    );
  }

  /// 从各种形状里抠出正文字符串。
  ///
  /// 标准 OpenAI 流式是 `delta.content: "..."`，但 Gemini 系中转常给
  /// `content: [{"type":"text","text":"..."}]`，也有给 `{"text": "..."}` 的。
  /// 以前只认 String，其它形状会被静默丢掉 —— 表现就是「气泡是空的、也不报错」。
  static String? _textOf(Object? raw) {
    if (raw == null) return null;
    if (raw is String) return raw;
    if (raw is List) {
      final buf = StringBuffer();
      for (final part in raw) {
        final piece = _textOf(part);
        if (piece != null) buf.write(piece);
      }
      return buf.isEmpty ? null : buf.toString();
    }
    if (raw is Map) {
      for (final key in const <String>['text', 'content', 'value']) {
        final piece = _textOf(raw[key]);
        if (piece != null) return piece;
      }
      return null;
    }
    return null;
  }

  Future<Response<ResponseBody>> _post(
    ApiConfig config,
    String apiKey,
    Map<String, dynamic> body,
    CancelToken cancelToken,
  ) async {
    final roots = _candidateRoots(config.baseUrl);
    for (var i = 0; i < roots.length; i++) {
      try {
        final response = await _dio.post<ResponseBody>(
          '${roots[i]}/chat/completions',
          data: body,
          options: Options(
            responseType: ResponseType.stream,
            headers: _headers(config, apiKey),
          ),
          cancelToken: cancelToken,
        );
        final code = response.statusCode ?? 0;
        // 路径不对时换下一个根地址再试，别急着把 404 抛给用户
        if (code == 404 && i < roots.length - 1) continue;
        if (code >= 400) {
          final detail = await _readErrorBody(response.data);
          throw _mapError(code, detail);
        }
        return response;
      } on DioException catch (e) {
        if (CancelToken.isCancel(e)) {
          throw ApiException(ApiErrorKind.cancelled, '已取消');
        }
        if (e.type == DioExceptionType.connectionTimeout ||
            e.type == DioExceptionType.receiveTimeout ||
            e.type == DioExceptionType.sendTimeout) {
          throw ApiException(ApiErrorKind.timeout, '请求超时');
        }
        final code = e.response?.statusCode;
        if (code == 404 && i < roots.length - 1) continue;
        if (code != null) {
          final detail = await _readErrorBody(e.response?.data);
          throw _mapError(code, detail);
        }
        throw ApiException(ApiErrorKind.network, e.message ?? '网络异常');
      }
    }
    throw ApiException(
      ApiErrorKind.badRequest,
      '模型或路径不存在：请核对模型 ID、所选分组与 Base URL',
      statusCode: 404,
    );
  }

  static Future<String> _readErrorBody(dynamic data) async {
    if (data is ResponseBody) {
      try {
        final text = await utf8.decoder
            .bind(data.stream)
            .join()
            .timeout(const Duration(seconds: 3));
        return text.length > 600 ? text.substring(0, 600) : text;
      } catch (_) {
        return '';
      }
    }
    if (data is String) return data;
    return '';
  }

  static ApiException _mapError(int code, String detail) {
    final message = _extractMessage(detail);
    if (code == 401 || code == 403) {
      return ApiException(ApiErrorKind.auth, message, statusCode: code, detail: detail);
    }
    if (code == 429) {
      return ApiException(ApiErrorKind.rateLimit, message, statusCode: code, detail: detail);
    }
    if (code == 404) {
      return ApiException(
        ApiErrorKind.badRequest,
        message.isEmpty
            ? '模型或路径不存在：请核对模型 ID、所选分组与 Base URL'
            : '模型或路径不存在：$message',
        statusCode: code,
        detail: detail,
      );
    }
    if (code == 400 || code == 422) {
      return ApiException(ApiErrorKind.badRequest, message, statusCode: code, detail: detail);
    }
    return ApiException(ApiErrorKind.server, message, statusCode: code, detail: detail);
  }

  static String _extractMessage(String body) {
    if (body.isEmpty) return '';
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['error'] is Map) {
        return '${(decoded['error'] as Map)['message'] ?? body}';
      }
      if (decoded is Map && decoded['message'] != null) {
        return '${decoded['message']}';
      }
    } catch (_) {
      // 非 JSON 错误体，原样返回截断内容
    }
    return body;
  }

  /// 拉取可用模型列表：`GET /models`，同样会在两个候选根地址间回退。
  ///
  /// 返回按名称排序的 id 列表；服务端没给标准结构时返回空列表。
  Future<List<String>> fetchModels(ApiConfig config, String apiKey) async {
    final roots = _candidateRoots(config.baseUrl);
    var lastError = '';
    for (var i = 0; i < roots.length; i++) {
      try {
        final response = await _dio.get<dynamic>(
          '${roots[i]}/models',
          options: Options(
            headers: {
              if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
              ...config.extraHeaders,
            },
            responseType: ResponseType.json,
          ),
        );
        final code = response.statusCode ?? 0;
        if (code == 404 && i < roots.length - 1) continue;
        if (code >= 400) {
          throw _mapError(code, response.data?.toString() ?? '');
        }
        final data = response.data;
        final items = data is Map ? data['data'] : data;
        if (items is! List) return const <String>[];
        final ids = <String>[];
        for (final item in items) {
          if (item is Map && item['id'] != null) {
            final id = item['id'].toString().trim();
            if (id.isNotEmpty) ids.add(id);
          } else if (item is String && item.trim().isNotEmpty) {
            ids.add(item.trim());
          }
        }
        ids.sort();
        return ids;
      } on DioException catch (e) {
        if (e.type == DioExceptionType.connectionTimeout ||
            e.type == DioExceptionType.receiveTimeout) {
          throw ApiException(ApiErrorKind.timeout, '连接超时');
        }
        final code = e.response?.statusCode;
        if (code == 404 && i < roots.length - 1) continue;
        if (code != null) {
          throw _mapError(code, e.response?.data?.toString() ?? '');
        }
        throw ApiException(ApiErrorKind.network, e.message ?? '网络异常');
      } catch (e) {
        lastError = '$e';
      }
    }
    if (lastError.isNotEmpty) {
      throw ApiException(ApiErrorKind.unknown, '获取模型列表失败：$lastError');
    }
    return const <String>[];
  }

  /// 测试连接：GET /models（OpenAI 兼容端点几乎都支持）
  ///
  /// 与对话请求同样会试两个候选根地址，避免「只填域名」时误报 404。
  Future<String> testConnection(ApiConfig config, String apiKey) async {
    final roots = _candidateRoots(config.baseUrl);
    for (var i = 0; i < roots.length; i++) {
      try {
        final response = await _dio.get<dynamic>(
          '${roots[i]}/models',
          options: Options(
            headers: {
              if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
              ...config.extraHeaders,
            },
            responseType: ResponseType.json,
          ),
        );
        final code = response.statusCode ?? 0;
        if (code == 404 && i < roots.length - 1) continue;
        if (code >= 400) {
          throw _mapError(code, response.data?.toString() ?? '');
        }
        final data = response.data;
        var count = 0;
        if (data is Map && data['data'] is List) {
          count = (data['data'] as List).length;
        }
        return count > 0 ? '连接成功，可用模型 $count 个' : '连接成功';
      } on DioException catch (e) {
        if (e.type == DioExceptionType.connectionTimeout ||
            e.type == DioExceptionType.receiveTimeout) {
          throw ApiException(ApiErrorKind.timeout, '连接超时');
        }
        final code = e.response?.statusCode;
        if (code == 404 && i < roots.length - 1) continue;
        if (code != null) {
          throw _mapError(code, e.response?.data?.toString() ?? '');
        }
        throw ApiException(ApiErrorKind.network, e.message ?? '网络异常');
      }
    }
    throw ApiException(
      ApiErrorKind.badRequest,
      '模型或路径不存在：请核对 Base URL',
      statusCode: 404,
    );
  }
}
