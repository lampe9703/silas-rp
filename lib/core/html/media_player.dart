import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

/// 卡片里能内嵌的媒体类型。
enum MediaKind { video, audio, image }

/// 一段媒体地址解析后的结果。
///
/// 卡片作者写的往往只是一个文件名（`中文xxxx.mp4`），真实位置可能在应用目录、
/// 文档目录或外部私有目录里。解析不到就退回「标签」样式，不至于开天窗。
class MediaSource {
  const MediaSource({
    required this.raw,
    required this.kind,
    this.url,
    this.file,
  });

  final String raw;
  final MediaKind kind;

  /// 网络地址（http/https）
  final String? url;

  /// 本地文件
  final File? file;

  bool get playable => url != null || file != null;

  /// 展示用的名字：文件名，没有就原样。
  String get label {
    final value = raw.trim();
    if (value.isEmpty) return '';
    final clean = value.split('?').first.split('#').first;
    final index = clean.lastIndexOf(RegExp(r'[/\\]'));
    return index >= 0 ? clean.substring(index + 1) : clean;
  }
}

/// 把卡片里的地址解析成「能播的东西」。
///
/// 查找顺序：绝对路径 → 应用支持目录 / 文档目录 / 外部私有目录，
/// 以及它们下面的 media / videos / audio / images 子目录。
/// 结果按「类型 + 原值」缓存，滚动时不会反复打磁盘。
class MediaResolver {
  MediaResolver._();

  static final Map<String, Future<MediaSource>> _cache =
      <String, Future<MediaSource>>{};

  /// 解析出来的目录只缓存「结果」，不缓存进行中的 Future：
  /// 进行中的 Future 会绑定当时的 Zone，跨测试/跨引擎重启会一直等不到。
  static List<Directory>? _directories;

  static Future<MediaSource> resolve(String raw, MediaKind kind) {
    final key = '${kind.name}|$raw';
    return _cache.putIfAbsent(key, () => _resolve(raw, kind));
  }

  static Future<MediaSource> _resolve(String raw, MediaKind kind) async {
    final value = raw.trim();
    if (value.isEmpty) return MediaSource(raw: value, kind: kind);

    if (RegExp(r'^(https?:)?//', caseSensitive: false).hasMatch(value)) {
      return MediaSource(
        raw: value,
        kind: kind,
        url: value.startsWith('//') ? 'https:$value' : value,
      );
    }

    if (value.toLowerCase().startsWith('file:')) {
      try {
        final file = File(Uri.parse(value).toFilePath());
        if (file.existsSync()) {
          return MediaSource(raw: value, kind: kind, file: file);
        }
      } catch (_) {
        // 不是合法的 file URI，按相对路径继续找
      }
    }

    final file = await _findLocal(value);
    if (file != null) {
      return MediaSource(raw: value, kind: kind, file: file);
    }
    return MediaSource(raw: value, kind: kind);
  }

  /// 在应用目录里按「原值」或「文件名」找文件。
  static Future<File?> _findLocal(String name) async {
    if (name.isEmpty) return null;

    final candidates = <String>[];
    if (p.isAbsolute(name)) candidates.add(name);
    for (final directory in await _baseDirectories()) {
      candidates.add(p.join(directory.path, name));
      for (final sub in const <String>[
        'media',
        'videos',
        'audio',
        'images',
        'files',
      ]) {
        candidates.add(p.join(directory.path, sub, name));
      }
    }

    for (final path in candidates) {
      final file = File(path);
      if (file.existsSync()) return file;
    }
    return null;
  }

  static Future<List<Directory>> _baseDirectories() async {
    final cached = _directories;
    if (cached != null) return cached;
    final loaded = await _loadDirectories();
    _directories = loaded;
    return loaded;
  }

  static Future<List<Directory>> _loadDirectories() async {
    // 三个目录并发查，别串行等：任何一个卡住都不该拖慢整体。
    final results = await Future.wait<Directory?>(<Future<Directory?>>[
      _safeDirectory(getApplicationSupportDirectory),
      _safeDirectory(getApplicationDocumentsDirectory),
      _safeDirectory(getExternalStorageDirectory),
    ]);
    return results.whereType<Directory>().toList(growable: false);
  }

  static Future<Directory?> _safeDirectory(
    Future<Directory?> Function() loader,
  ) async {
    try {
      // 目录查询走平台通道；万一没响应（测试环境、异常 ROM），
      // 不能让播放器一直转圈，超时就当没有这个目录。
      return await loader().timeout(const Duration(milliseconds: 800));
    } catch (_) {
      // 平台不支持（比如 iOS 没有外部私有目录）就跳过
      return null;
    }
  }
}

/// fwfh 的自定义节点：卡片里的视频 / 音频 / 本地图片。
class HtmlMedia extends StatelessWidget {
  const HtmlMedia({super.key, required this.src, required this.kind});

  final String src;
  final MediaKind kind;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<MediaSource>(
      future: MediaResolver.resolve(src, kind),
      builder: (context, snapshot) {
        final source = snapshot.data;
        if (source == null) {
          return const _MediaFrame(
            child: SizedBox(
              height: 44,
              child: Center(
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
          );
        }
        if (!source.playable) {
          return MediaChip(kind: kind, label: source.label);
        }
        switch (kind) {
          case MediaKind.video:
            return _VideoCard(source: source);
          case MediaKind.audio:
            return _AudioCard(source: source);
          case MediaKind.image:
            return _ImageCard(source: source);
        }
      },
    );
  }
}

/// 找不到文件 / 不支持播放时的标签样式（和预处理阶段的 chip 保持一致）。
class MediaChip extends StatelessWidget {
  const MediaChip({
    super.key,
    required this.kind,
    required this.label,
    this.note,
  });

  final MediaKind kind;
  final String label;
  final String? note;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = <String>[
      mediaTitle(kind),
      if (label.isNotEmpty) label,
      if (note != null && note!.isNotEmpty) note!,
    ].join(' · ');

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: scheme.primary.withOpacity(0.10),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            text,
            style: TextStyle(fontSize: 13, color: scheme.primary),
          ),
        ),
      ),
    );
  }
}

String mediaTitle(MediaKind kind) => switch (kind) {
      MediaKind.video => '视频',
      MediaKind.audio => '音频',
      MediaKind.image => '图片',
    };

class _MediaFrame extends StatelessWidget {
  const _MediaFrame({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: child,
    );
  }
}

/// 视频：16:9（或视频自身比例）+ 一行控制条。
class _VideoCard extends StatefulWidget {
  const _VideoCard({required this.source});

  final MediaSource source;

  @override
  State<_VideoCard> createState() => _VideoCardState();
}

class _VideoCardState extends State<_VideoCard> {
  VideoPlayerController? _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final controller = createController(widget.source);
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      await controller.setLooping(false);
      setState(() => _controller = controller);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error.toString());
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (_error != null) {
      return MediaChip(
        kind: MediaKind.video,
        label: widget.source.label,
        note: '无法播放',
      );
    }
    if (controller == null) {
      return _MediaFrame(
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: Container(
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.06),
              borderRadius: BorderRadius.circular(12),
            ),
            child: const Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          ),
        ),
      );
    }

    final scheme = Theme.of(context).colorScheme;
    final aspect = controller.value.aspectRatio;
    return _MediaFrame(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            AspectRatio(
              aspectRatio: aspect > 0 ? aspect : 16 / 9,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  ColoredBox(
                    color: Colors.black,
                    child: VideoPlayer(controller),
                  ),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => togglePlayback(controller),
                    child: ValueListenableBuilder<VideoPlayerValue>(
                      valueListenable: controller,
                      builder: (context, value, _) {
                        if (value.isPlaying) return const SizedBox.shrink();
                        return Center(
                          child: Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Colors.black.withOpacity(0.45),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 28,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            Container(
              color: Colors.black.withOpacity(0.06),
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: Row(
                children: <Widget>[
                  _PlayButton(controller: controller),
                  Expanded(
                    child: VideoProgressIndicator(
                      controller,
                      allowScrubbing: true,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      colors: VideoProgressColors(
                        playedColor: scheme.primary,
                        bufferedColor: scheme.primary.withOpacity(0.24),
                        backgroundColor: scheme.primary.withOpacity(0.10),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  _TimeLabel(controller: controller),
                  _MuteButton(controller: controller),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 音频：一条紧凑的播放条（播放键 + 文件名 + 进度）。
class _AudioCard extends StatefulWidget {
  const _AudioCard({required this.source});

  final MediaSource source;

  @override
  State<_AudioCard> createState() => _AudioCardState();
}

class _AudioCardState extends State<_AudioCard> {
  VideoPlayerController? _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final controller = createController(widget.source);
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() => _controller = controller);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error.toString());
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (_error != null) {
      return MediaChip(
        kind: MediaKind.audio,
        label: widget.source.label,
        note: '无法播放',
      );
    }
    if (controller == null) {
      return MediaChip(kind: MediaKind.audio, label: widget.source.label);
    }

    final scheme = Theme.of(context).colorScheme;
    return _MediaFrame(
      child: ValueListenableBuilder<VideoPlayerValue>(
        valueListenable: controller,
        builder: (context, value, _) {
          final total = value.duration.inMilliseconds;
          final progress = total <= 0
              ? 0.0
              : (value.position.inMilliseconds / total).clamp(0.0, 1.0);
          return InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => togglePlayback(controller),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.primary.withOpacity(0.08),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: <Widget>[
                  Icon(
                    value.isPlaying
                        ? Icons.pause_circle_filled_rounded
                        : Icons.play_circle_fill_rounded,
                    size: 30,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          widget.source.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                        const SizedBox(height: 5),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(3),
                          child: LinearProgressIndicator(
                            value: progress,
                            minHeight: 3,
                            backgroundColor: scheme.primary.withOpacity(0.16),
                            valueColor: AlwaysStoppedAnimation<Color>(
                              scheme.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    '${_format(value.position)} / ${_format(value.duration)}',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: scheme.primary.withOpacity(0.75),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 本地图片：解析到文件就直接画，找不到才退回标签。
class _ImageCard extends StatefulWidget {
  const _ImageCard({required this.source});

  final MediaSource source;

  @override
  State<_ImageCard> createState() => _ImageCardState();
}

class _ImageCardState extends State<_ImageCard> {
  bool _failed = false;

  @override
  Widget build(BuildContext context) {
    final file = widget.source.file;
    if (file == null || _failed) {
      return MediaChip(kind: MediaKind.image, label: widget.source.label);
    }
    return _MediaFrame(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.file(
          file,
          fit: BoxFit.contain,
          errorBuilder: (context, error, stack) {
            // 文件在但解不开（不是图片 / 损坏）：降级成标签
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) setState(() => _failed = true);
            });
            return MediaChip(
              kind: MediaKind.image,
              label: widget.source.label,
            );
          },
        ),
      ),
    );
  }
}

class _PlayButton extends StatelessWidget {
  const _PlayButton({required this.controller});

  final VideoPlayerController controller;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        return IconButton(
          visualDensity: VisualDensity.compact,
          iconSize: 20,
          tooltip: value.isPlaying ? '暂停' : '播放',
          icon: Icon(
            value.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
          ),
          onPressed: () => togglePlayback(controller),
        );
      },
    );
  }
}

class _MuteButton extends StatelessWidget {
  const _MuteButton({required this.controller});

  final VideoPlayerController controller;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        return IconButton(
          visualDensity: VisualDensity.compact,
          iconSize: 18,
          tooltip: value.volume > 0 ? '静音' : '取消静音',
          icon: Icon(
            value.volume > 0
                ? Icons.volume_up_rounded
                : Icons.volume_off_rounded,
          ),
          onPressed: () => controller.setVolume(value.volume > 0 ? 0 : 1),
        );
      },
    );
  }
}

class _TimeLabel extends StatelessWidget {
  const _TimeLabel({required this.controller});

  final VideoPlayerController controller;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        return Text(
          '${_format(value.position)} / ${_format(value.duration)}',
          style: const TextStyle(fontSize: 10.5),
        );
      },
    );
  }
}

/// 同一时间只放一个：点开新的自动暂停上一个，避免两条音频叠在一起。
VideoPlayerController? _active;

void togglePlayback(VideoPlayerController controller) {
  if (controller.value.isPlaying) {
    controller.pause();
    if (identical(_active, controller)) _active = null;
    return;
  }
  final previous = _active;
  if (previous != null && !identical(previous, controller)) {
    previous.pause();
  }
  _active = controller;
  controller.play();
}

VideoPlayerController createController(MediaSource source) {
  final url = source.url;
  if (url != null) return VideoPlayerController.networkUrl(Uri.parse(url));
  return VideoPlayerController.file(source.file!);
}

String _format(Duration duration) {
  final total = duration.inSeconds;
  final hours = total ~/ 3600;
  final minutes = (total % 3600) ~/ 60;
  final seconds = total % 60;
  final mm = minutes.toString().padLeft(2, '0');
  final ss = seconds.toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$mm:$ss' : '$mm:$ss';
}
