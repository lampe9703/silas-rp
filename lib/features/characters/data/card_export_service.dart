import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../domain/character_card.dart';
import 'png_codec.dart';

/// 角色卡导出。
///
/// JSON 导出为 Character Card V2；
/// PNG 导出会把 JSON 以 base64 写回 tEXt(chara)，可直接被 SillyTavern 读取。
class CardExportService {
  const CardExportService();

  Future<Directory> _exportDir() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'exports'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  String toJsonString(
    CharacterCard card, {
    Map<String, dynamic>? extraExtensions,
  }) =>
      const JsonEncoder.withIndent('  ')
          .convert(card.toTavernJson(extraExtensions: extraExtensions));

  Future<File> exportJson(
    CharacterCard card, {
    Map<String, dynamic>? extraExtensions,
  }) async {
    final dir = await _exportDir();
    final file = File(p.join(dir.path, '${_safeName(card.name)}.json'));
    await file.writeAsString(
      toJsonString(card, extraExtensions: extraExtensions),
      encoding: utf8,
    );
    return file;
  }

  /// 把卡片数据嵌入 PNG（若没有头像则生成一张纯色占位图不可行，直接抛错由调用方降级为 JSON）
  ///
  /// 头像字节常常来自导入的那张 PNG 卡，里面已经带着旧的 chara / ccv3 块；
  /// 写入前必须把它们剔掉，否则读取方取到的是第一个块，也就是导入时的原始卡。
  Future<File?> exportPng(
    CharacterCard card,
    Uint8List? avatarBytes, {
    Map<String, dynamic>? extraExtensions,
  }) async {
    if (avatarBytes == null) return null;
    // 旧版本换封面时可能把 JPEG 直接存成了 .png，这里兜底转一次；
    // 新保存的头像在 AvatarStorage 里已经统一成 PNG。
    final source = await PngCodec.toPng(avatarBytes);
    if (source == null) return null;
    final payload = base64.encode(
      utf8.encode(
          jsonEncode(card.toTavernJson(extraExtensions: extraExtensions))),
    );
    final embedded = PngCodec.embedText(
      source,
      'chara',
      payload,
      replaceKeywords: const <String>{'chara', 'ccv3'},
    );
    final dir = await _exportDir();
    final file = File(p.join(dir.path, '${_safeName(card.name)}.png'));
    await file.writeAsBytes(embedded);
    return file;
  }

  /// 导出全部角色卡为一个 JSON 文件
  ///
  /// [extraExtensions] 按 card.id 附加，用于把每张卡的生成参数一起带走。
  Future<File> exportAll(
    List<CharacterCard> cards, {
    Map<String, Map<String, dynamic>>? extraExtensions,
  }) async {
    final dir = await _exportDir();
    final stamp =
        DateTime.now().toIso8601String().replaceAll(':', '-').split('.').first;
    final file = File(p.join(dir.path, 'characters_$stamp.json'));
    final payload = cards
        .map((c) => c.toTavernJson(extraExtensions: extraExtensions?[c.id]))
        .toList();
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(payload),
      encoding: utf8,
    );
    return file;
  }

  static String _safeName(String name) {
    final cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '_').trim();
    return cleaned.isEmpty ? 'character' : cleaned;
  }
}
