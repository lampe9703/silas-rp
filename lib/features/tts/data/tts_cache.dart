import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// TTS 朗读音频的持久缓存。
///
/// 目录：`<ApplicationSupport>/tts_cache/<cardId>/<sessionId>/<messageId>_<textHash>_<voiceHash>.mp3`
/// 与临时目录不同，这里长期保存：同一条消息再次点「朗读」直接播放缓存，不再请求 TTS。
/// 文件名里的 textHash / voiceHash 让「消息被编辑」或「换了音色/模型」时自动失效，
/// 不会播到旧音频；删除会话（或角色卡）时整目录清掉。
///
/// 所有方法都吞掉 IO / 平台异常：缓存只是加速，读写失败不影响正常朗读。
class TtsCache {
  const TtsCache._();

  static const String dirName = 'tts_cache';

  /// 32 位 FNV-1a：稳定、跨进程一致（不依赖 Dart 运行时随机化的 String.hashCode）。
  static int fnv1a32(List<int> bytes) {
    var hash = 0x811c9dc5;
    for (final b in bytes) {
      hash ^= b & 0xff;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash;
  }

  static String fnv1a32Hex(String input) =>
      fnv1a32(utf8.encode(input)).toRadixString(16).padLeft(8, '0');

  static String _safe(String value) =>
      value.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');

  /// 缓存文件名：消息 id + 文本哈希 + 音色配置哈希
  static String fileName({
    required String messageId,
    required String text,
    required String voiceKey,
  }) =>
      '${_safe(messageId)}_${fnv1a32Hex(text)}_${fnv1a32Hex(voiceKey)}.mp3';

  static Future<Directory> _root() async {
    final base = await getApplicationSupportDirectory();
    return Directory(p.join(base.path, dirName));
  }

  static Future<Directory> _sessionDir(String cardId, String sessionId) async {
    final root = await _root();
    return Directory(p.join(root.path, _safe(cardId), _safe(sessionId)));
  }

  /// 查缓存：命中且非空返回文件，否则 null。
  static Future<File?> find({
    required String cardId,
    required String sessionId,
    required String messageId,
    required String text,
    required String voiceKey,
  }) async {
    try {
      final dir = await _sessionDir(cardId, sessionId);
      final file = File(p.join(
        dir.path,
        fileName(messageId: messageId, text: text, voiceKey: voiceKey),
      ));
      if (await file.exists() && await file.length() > 0) return file;
    } catch (_) {
      // 平台不可用 / 权限问题：当作未命中
    }
    return null;
  }

  /// 写入缓存，返回缓存文件；写失败抛异常由调用方兜底。
  static Future<File> save({
    required String cardId,
    required String sessionId,
    required String messageId,
    required String text,
    required String voiceKey,
    required List<int> bytes,
  }) async {
    final dir = await _sessionDir(cardId, sessionId);
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File(p.join(
      dir.path,
      fileName(messageId: messageId, text: text, voiceKey: voiceKey),
    ));
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  /// 删除某条消息的全部缓存文件（编辑 / 删除消息时调用）。
  static Future<void> removeMessage({
    required String cardId,
    required String sessionId,
    required String messageId,
  }) async {
    try {
      final dir = await _sessionDir(cardId, sessionId);
      if (!await dir.exists()) return;
      final prefix = '${_safe(messageId)}_';
      await for (final entity in dir.list()) {
        if (entity is File && p.basename(entity.path).startsWith(prefix)) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// 删除一个会话的全部缓存（删除会话 / 清空会话 / 切换开场白时调用）。
  static Future<void> clearSession({
    required String cardId,
    required String sessionId,
  }) async {
    try {
      final dir = await _sessionDir(cardId, sessionId);
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// 删除一张角色卡的全部缓存（删除角色卡时调用，其下所有会话一起清掉）。
  static Future<void> clearCard(String cardId) async {
    try {
      final root = await _root();
      final dir = Directory(p.join(root.path, _safe(cardId)));
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  /// 清空全部缓存（设置页「清空全部数据」时调用）。
  static Future<void> clearAll() async {
    try {
      final root = await _root();
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {}
  }
}
