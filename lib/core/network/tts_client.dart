import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../features/tts/domain/tts_models.dart';
import 'api_exception.dart';

/// OpenAI 兼容的语音合成客户端：`POST {base}/audio/speech`。
///
/// 请求体：model / input / voice / response_format=mp3；正常返回原始音频字节。
/// 少数中转把音频包成 JSON（`{"audio": "<base64>"}`）或返回错误 JSON，
/// 这里按 content-type 与内容形状兜底识别。
class TtsClient {
  TtsClient({Dio? dio})
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 20),
                receiveTimeout: const Duration(seconds: 120),
                sendTimeout: const Duration(seconds: 30),
                validateStatus: (code) => code != null && code < 500,
              ),
            );

  final Dio _dio;

  /// 候选根地址：与对话 / 生图客户端同一套规则——先按用户填的来；
  /// 填了完整端点就退回到根；只填域名时再补一个 `/v1` 重试。
  static List<String> _candidateRoots(String baseUrl) {
    var base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    const suffixes = <String>[
      '/audio/speech',
      '/images/generations',
      '/chat/completions',
      '/models',
    ];
    var changed = true;
    while (changed) {
      changed = false;
      for (final suffix in suffixes) {
        if (base.endsWith(suffix)) {
          base = base
              .substring(0, base.length - suffix.length)
              .replaceAll(RegExp(r'/+$'), '');
          changed = true;
        }
      }
    }
    if (base.isEmpty) return <String>[base];
    final lower = base.toLowerCase();
    if (lower.endsWith('/v1')) {
      return <String>[base, base.substring(0, base.length - 3)];
    }
    return <String>[base, '$base/v1'];
  }

  /// 把一段文本合成成音频（默认 mp3），返回音频字节。
  Future<Uint8List> synthesize({
    required TtsConfig config,
    required String apiKey,
    required String text,
    CancelToken? cancelToken,
  }) async {
    final cleanText = text.trim();
    if (cleanText.isEmpty) {
      throw ApiException(ApiErrorKind.badRequest, '朗读文本不能为空');
    }
    final body = <String, dynamic>{
      'model': config.model.trim(),
      'input': cleanText,
      'voice': config.effectiveVoice,
      'response_format': 'mp3',
    };
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'audio/mpeg, application/json',
      if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
    };

    final roots = _candidateRoots(config.baseUrl);
    for (var i = 0; i < roots.length; i++) {
      final url = '${roots[i]}/audio/speech';
      try {
        var r = await _dio.post<List<int>>(
          url,
          data: body,
          options: Options(
            headers: headers,
            responseType: ResponseType.bytes,
          ),
          cancelToken: cancelToken,
        );
        var code = r.statusCode ?? 0;

        // 部分服务端不认 response_format：去掉后再试一次（同一根地址）
        if (code == 400 && body.containsKey('response_format')) {
          final detail = _decodeText(r.data ?? const <int>[]);
          if (detail.toLowerCase().contains('response_format')) {
            body.remove('response_format');
            r = await _dio.post<List<int>>(
              url,
              data: body,
              options: Options(
                headers: headers,
                responseType: ResponseType.bytes,
              ),
              cancelToken: cancelToken,
            );
            code = r.statusCode ?? 0;
          }
        }

        final bytes = r.data ?? const <int>[];
        if (code == 404 && i < roots.length - 1) continue;
        if (code >= 400) {
          throw _mapError(code, _decodeText(bytes));
        }
        return _audioFrom(bytes, r.headers.value('content-type') ?? '');
      } on DioException catch (e) {
        if (CancelToken.isCancel(e)) {
          throw ApiException(ApiErrorKind.cancelled, '已取消');
        }
        if (e.type == DioExceptionType.connectionTimeout ||
            e.type == DioExceptionType.receiveTimeout ||
            e.type == DioExceptionType.sendTimeout) {
          throw ApiException(ApiErrorKind.timeout, '语音请求超时');
        }
        final code = e.response?.statusCode;
        if (code == 404 && i < roots.length - 1) continue;
        if (code != null) {
          final raw = e.response?.data;
          final detail = raw is List<int>
              ? _decodeText(raw)
              : (raw?.toString() ?? '');
          throw _mapError(code, detail);
        }
        throw ApiException(ApiErrorKind.network, e.message ?? '网络异常');
      }
    }
    throw ApiException(
      ApiErrorKind.badRequest,
      '语音接口不存在：请核对 Base URL 与模型名',
      statusCode: 404,
    );
  }

  static String _decodeText(List<int> bytes) =>
      utf8.decode(bytes, allowMalformed: true);

  static Uint8List _audioFrom(List<int> raw, String contentType) {
    final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
    if (bytes.isEmpty) {
      throw ApiException(ApiErrorKind.unknown, '语音接口返回了空响应');
    }
    final ct = contentType.toLowerCase();
    final looksJson = ct.contains('json') ||
        ct.contains('text/') ||
        (bytes.isNotEmpty && bytes.first == 0x7B); // '{'
    if (looksJson) {
      final text = utf8.decode(bytes, allowMalformed: true);
      dynamic decoded;
      try {
        decoded = jsonDecode(text);
      } catch (_) {
        // 不是 JSON 就当普通错误文本
      }
      if (decoded is Map) {
        if (decoded['error'] != null) {
          final err = decoded['error'];
          throw ApiException(
            ApiErrorKind.server,
            err is Map ? '${err['message'] ?? err}' : '$err',
          );
        }
        final b64 =
            (decoded['audio'] ?? decoded['data'] ?? decoded['b64_json'])
                ?.toString();
        if (b64 != null && b64.trim().isNotEmpty) {
          var payload = b64.trim();
          final comma = payload.indexOf(',');
          if (payload.startsWith('data:') && comma > 0) {
            payload = payload.substring(comma + 1);
          }
          try {
            return Uint8List.fromList(base64Decode(payload));
          } catch (_) {
            throw ApiException(
              ApiErrorKind.unknown,
              '语音接口返回的音频不是合法 base64',
            );
          }
        }
      }
      throw ApiException(ApiErrorKind.unknown, '语音接口返回了无法解析的内容');
    }
    return bytes;
  }

  static ApiException _mapError(int code, String detail) {
    final message = _extractMessage(detail);
    if (code == 401 || code == 403) {
      return ApiException(ApiErrorKind.auth, message,
          statusCode: code, detail: detail);
    }
    if (code == 429) {
      return ApiException(ApiErrorKind.rateLimit, message,
          statusCode: code, detail: detail);
    }
    if (code == 404) {
      return ApiException(
        ApiErrorKind.badRequest,
        message.isEmpty ? '语音接口不存在：请核对 Base URL 与模型名' : message,
        statusCode: code,
        detail: detail,
      );
    }
    if (code == 400 || code == 422) {
      return ApiException(ApiErrorKind.badRequest, message,
          statusCode: code, detail: detail);
    }
    return ApiException(ApiErrorKind.server, message,
        statusCode: code, detail: detail);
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
      // 非 JSON 错误体，原样返回
    }
    return body.length > 300 ? '${body.substring(0, 300)}…' : body;
  }
}
