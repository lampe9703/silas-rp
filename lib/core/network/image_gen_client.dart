import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../features/imagegen/domain/image_models.dart';
import 'api_exception.dart';

/// OpenAI 兼容的图片生成客户端：`POST {base}/images/generations`。
///
/// 兼容两种返回：
/// - `data[0].b64_json`（gpt-image 系 / 多数中转）→ 直接 base64 解码；
/// - `data[0].url`（dall-e 系 / 部分中转）→ 再下载一次图片字节。
/// 请求里不带 `response_format`：gpt-image 系不接受该参数，dall-e 默认回 url，
/// 两种形状上面都能吃下。
class ImageGenClient {
  ImageGenClient({Dio? dio})
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 20),
                receiveTimeout: const Duration(seconds: 240),
                sendTimeout: const Duration(seconds: 30),
                validateStatus: (code) => code != null && code < 500,
              ),
            );

  final Dio _dio;

  /// 候选根地址：与对话客户端同一套规则——先按用户填的来；
  /// 填了完整端点就退回到根；只填域名时再补一个 `/v1` 重试。
  static List<String> _candidateRoots(String baseUrl) {
    var base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    const suffixes = <String>[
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

  /// 生成一张图，返回图片字节（PNG / JPEG / WebP 原样返回）。
  Future<Uint8List> generate({
    required ImageGenConfig config,
    required String apiKey,
    required String prompt,
    String negativePrompt = '',
    CancelToken? cancelToken,
  }) async {
    final cleanPrompt = prompt.trim();
    if (cleanPrompt.isEmpty) {
      throw ApiException(ApiErrorKind.badRequest, '提示词不能为空');
    }
    // 标准 images/generations 没有独立的负面提示词字段：并进 prompt 里，
    // 让支持自然语言的中转/模型自己理解。
    final fullPrompt = negativePrompt.trim().isEmpty
        ? cleanPrompt
        : '$cleanPrompt\n\n负面提示词（画面中不要出现）：${negativePrompt.trim()}';

    final body = <String, dynamic>{
      'model': config.model.trim(),
      'prompt': fullPrompt,
      'n': 1,
      if (config.size.trim().isNotEmpty) 'size': config.size.trim(),
    };
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
    };

    final roots = _candidateRoots(config.baseUrl);
    Response<dynamic>? response;
    for (var i = 0; i < roots.length; i++) {
      try {
        final r = await _dio.post<dynamic>(
          '${roots[i]}/images/generations',
          data: body,
          options: Options(
            headers: headers,
            responseType: ResponseType.json,
          ),
          cancelToken: cancelToken,
        );
        final code = r.statusCode ?? 0;
        if (code == 404 && i < roots.length - 1) continue;
        if (code >= 400) {
          throw _mapError(code, _detailOf(r.data));
        }
        response = r;
        break;
      } on DioException catch (e) {
        if (CancelToken.isCancel(e)) {
          throw ApiException(ApiErrorKind.cancelled, '已取消');
        }
        if (e.type == DioExceptionType.connectionTimeout ||
            e.type == DioExceptionType.receiveTimeout ||
            e.type == DioExceptionType.sendTimeout) {
          throw ApiException(ApiErrorKind.timeout, '生图请求超时');
        }
        final code = e.response?.statusCode;
        if (code == 404 && i < roots.length - 1) continue;
        if (code != null) {
          throw _mapError(code, _detailOf(e.response?.data));
        }
        throw ApiException(ApiErrorKind.network, e.message ?? '网络异常');
      }
    }
    if (response == null) {
      throw ApiException(
        ApiErrorKind.badRequest,
        '生图接口不存在：请核对 Base URL 与模型名',
        statusCode: 404,
      );
    }

    return _bytesFromResponse(response.data, cancelToken: cancelToken);
  }

  Future<Uint8List> _bytesFromResponse(
    dynamic raw, {
    CancelToken? cancelToken,
  }) async {
    Map<String, dynamic>? map;
    if (raw is Map<String, dynamic>) {
      map = raw;
    } else if (raw is Map) {
      map = raw.map((k, v) => MapEntry(k.toString(), v));
    } else if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          map = decoded.map((k, v) => MapEntry(k.toString(), v));
        }
      } catch (_) {
        // 非 JSON 响应交给下面的统一报错
      }
    }
    if (map == null) {
      throw ApiException(ApiErrorKind.unknown, '生图接口返回了无法解析的响应');
    }
    if (map['error'] != null) {
      final err = map['error'];
      throw ApiException(
        ApiErrorKind.server,
        err is Map ? '${err['message'] ?? err}' : '$err',
      );
    }

    final data = map['data'];
    if (data is! List || data.isEmpty || data.first is! Map) {
      throw ApiException(
        ApiErrorKind.unknown,
        '生图接口没有返回图片数据（可能中转返回了非标准结构）',
      );
    }
    final item = data.first as Map;
    final b64 = (item['b64_json'] ?? item['b64'] ?? item['image'])?.toString();
    if (b64 != null && b64.trim().isNotEmpty) {
      var payload = b64.trim();
      final comma = payload.indexOf(',');
      if (payload.startsWith('data:') && comma > 0) {
        payload = payload.substring(comma + 1);
      }
      try {
        return Uint8List.fromList(base64Decode(payload));
      } catch (_) {
        throw ApiException(ApiErrorKind.unknown, '生图接口返回的图片数据不是合法 base64');
      }
    }

    final url = item['url']?.toString().trim() ?? '';
    if (url.isNotEmpty) {
      return _download(url, cancelToken: cancelToken);
    }
    throw ApiException(
      ApiErrorKind.unknown,
      '生图接口返回里既没有 b64_json 也没有 url',
    );
  }

  Future<Uint8List> _download(String url, {CancelToken? cancelToken}) async {
    try {
      final r = await _dio.get<List<int>>(
        url,
        options: Options(responseType: ResponseType.bytes),
        cancelToken: cancelToken,
      );
      final code = r.statusCode ?? 0;
      if (code >= 400) {
        throw _mapError(code, '下载生成的图片失败');
      }
      final bytes = r.data;
      if (bytes == null || bytes.isEmpty) {
        throw ApiException(ApiErrorKind.unknown, '下载到的图片是空的');
      }
      return Uint8List.fromList(bytes);
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) {
        throw ApiException(ApiErrorKind.cancelled, '已取消');
      }
      if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.receiveTimeout) {
        throw ApiException(ApiErrorKind.timeout, '下载生成的图片超时');
      }
      throw ApiException(ApiErrorKind.network, '下载生成的图片失败：${e.message ?? '网络异常'}');
    }
  }

  static String _detailOf(dynamic data) {
    if (data == null) return '';
    if (data is String) return data;
    try {
      return jsonEncode(data);
    } catch (_) {
      return '$data';
    }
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
        message.isEmpty ? '生图接口不存在：请核对 Base URL 与模型名' : message,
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
