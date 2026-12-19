import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 生成图片的文件存储。
///
/// 目录结构：`images/<cardId>/<id>.<ext>`；数据库只存相对路径。
/// 按 cardId 分目录，既方便按卡隔离图库，也方便日后整卡清理。
class ImageStorage {
  ImageStorage._(this._baseDir);

  final Directory _baseDir;

  static Future<ImageStorage> create() async {
    final base = await getApplicationSupportDirectory();
    await Directory(p.join(base.path, 'images')).create(recursive: true);
    return ImageStorage._(base);
  }

  /// 按文件头判断扩展名：生图接口可能回 PNG / JPEG / WebP。
  static String extensionFor(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'jpg';
    }
    if (bytes.length >= 12 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'webp';
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46) {
      return 'gif';
    }
    return 'png';
  }

  Future<String> save(String cardId, String id, Uint8List bytes) async {
    final ext = extensionFor(bytes);
    final rel = p.join('images', cardId, '$id.$ext');
    final file = File(p.join(_baseDir.path, rel));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
    return rel;
  }

  File? file(String? relativePath) {
    if (relativePath == null || relativePath.isEmpty) return null;
    final f = File(p.join(_baseDir.path, relativePath));
    return f.existsSync() ? f : null;
  }

  Future<void> remove(String? relativePath) async {
    final f = file(relativePath);
    if (f == null) return;
    try {
      await f.delete();
    } catch (_) {
      // 文件已被删除或占用时忽略
    }
  }

  Future<Uint8List?> readBytes(String? relativePath) async {
    final f = file(relativePath);
    if (f == null) return null;
    try {
      return await f.readAsBytes();
    } catch (_) {
      return null;
    }
  }
}
