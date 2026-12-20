import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

import '../../../core/network/api_exception.dart';
import '../../../core/network/tts_client.dart';
import '../../settings/data/settings_repository.dart';
import '../../settings/domain/settings_models.dart';
import '../domain/tts_models.dart';

/// 朗读状态：空闲 / 正在合成 / 正在播放
enum TtsPlaybackStatus { idle, loading, playing }

/// 朗读服务：取「语音模型」配置 → 调 /audio/speech 合成 → 用系统播放器播放。
///
/// 同一时间只播一段：点新的会先停掉旧的；对同一个 key 再点一次是停止。
class TtsService {
  TtsService({
    required TtsClient client,
    required SettingsRepository settings,
  })  : _client = client,
        _settings = settings;

  final TtsClient _client;
  final SettingsRepository _settings;

  final ValueNotifier<TtsPlaybackStatus> status =
      ValueNotifier<TtsPlaybackStatus>(TtsPlaybackStatus.idle);

  /// 当前正在朗读/合成的来源标识（消息 id、短句 hash 等），用于再次点击时停止
  final ValueNotifier<String?> currentKey = ValueNotifier<String?>(null);

  VideoPlayerController? _controller;
  File? _file;

  /// 每次新的合成/停止都会自增；异步回来的结果发现代数不对就直接丢弃
  int _generation = 0;

  /// 清洗朗读文本：去掉代码块、Markdown 标记与多余空白，过长截断。
  static String prepareText(String raw, {int maxChars = 2000}) {
    var s = raw;
    s = s.replaceAll(RegExp(r'```[\s\S]*?```'), ' ');
    s = s.replaceAllMapped(RegExp(r'`([^`]*)`'), (m) => m.group(1)!);
    s = s.replaceAllMapped(
        RegExp(r'!\[([^\]]*)\]\([^)]*\)'), (m) => m.group(1)!);
    s = s.replaceAllMapped(
        RegExp(r'\[([^\]]*)\]\([^)]*\)'), (m) => m.group(1)!);
    s = s.replaceAll(RegExp(r'^\s{0,3}#{1,6}\s*', multiLine: true), '');
    s = s.replaceAll(RegExp(r'[*_~#>|]'), '');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (s.length > maxChars) s = '${s.substring(0, maxChars)}…';
    return s;
  }

  /// 朗读一段文本。[key] 用来标识来源；对同一个 key 在朗读中再点一次 = 停止。
  Future<void> speak(String rawText, {String? key}) async {
    final text = prepareText(rawText);
    if (text.isEmpty) {
      throw ApiException(ApiErrorKind.badRequest, '没有可朗读的内容');
    }
    final same = key != null && currentKey.value == key;
    if (same && status.value != TtsPlaybackStatus.idle) {
      await stop();
      return;
    }

    final configs = _settings.ttsApiConfigs();
    if (configs.isEmpty) {
      throw ApiException(
        ApiErrorKind.badRequest,
        '还没有语音模型：请先到「设置 → API 配置」添加一条用途为语音模型的配置',
      );
    }
    final ApiConfig config = configs.first;
    final ttsConfig = TtsConfig(
      baseUrl: config.baseUrl,
      model: config.model,
      voice: config.ttsVoice,
    );
    final apiKey = await _settings.apiKey(config);

    final gen = ++_generation;
    await _disposePlayer();
    status.value = TtsPlaybackStatus.loading;
    currentKey.value = key;
    try {
      final bytes = await _client.synthesize(
        config: ttsConfig,
        apiKey: apiKey,
        text: text,
      );
      if (gen != _generation) return;
      final file = await _writeTemp(bytes);
      if (gen != _generation) {
        try {
          await file.delete();
        } catch (_) {}
        return;
      }
      _file = file;
      final controller = VideoPlayerController.file(file);
      _controller = controller;
      await controller.initialize();
      if (gen != _generation) {
        await _disposePlayer();
        return;
      }
      await controller.setVolume(1.0);
      controller.addListener(() => _onValue(gen, controller));
      await controller.play();
      if (gen == _generation) {
        status.value = TtsPlaybackStatus.playing;
      }
    } catch (e) {
      if (gen != _generation) return;
      await _disposePlayer();
      status.value = TtsPlaybackStatus.idle;
      currentKey.value = null;
      if (e is ApiException) rethrow;
      throw ApiException(ApiErrorKind.unknown, '朗读失败：$e');
    }
  }

  Future<void> stop() async {
    _generation++;
    await _disposePlayer();
    status.value = TtsPlaybackStatus.idle;
    currentKey.value = null;
  }

  void _onValue(int gen, VideoPlayerController controller) {
    if (gen != _generation) return;
    final v = controller.value;
    if (v.hasError || v.isCompleted) {
      _finish(gen);
    }
  }

  void _finish(int gen) {
    if (gen != _generation) return;
    _generation++;
    // 不在播放器自己的通知回调里同步 dispose，挪到微任务里做
    unawaited(Future<void>.microtask(_disposePlayer));
    status.value = TtsPlaybackStatus.idle;
    currentKey.value = null;
  }

  Future<void> _disposePlayer() async {
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      try {
        await controller.dispose();
      } catch (_) {}
    }
    final file = _file;
    _file = null;
    if (file != null) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }

  Future<File> _writeTemp(Uint8List bytes) async {
    final base = await getTemporaryDirectory();
    final dir = Directory(p.join(base.path, 'tts'));
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File(
      p.join(dir.path, 'speech_${DateTime.now().microsecondsSinceEpoch}.mp3'),
    );
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  void dispose() {
    _generation++;
    unawaited(_disposePlayer());
    status.dispose();
    currentKey.dispose();
  }
}
