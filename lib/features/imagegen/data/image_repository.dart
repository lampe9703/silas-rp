import 'dart:io';
import 'dart:typed_data';

import '../../../core/utils/ids.dart';
import '../../../core/utils/time_utils.dart';
import '../../settings/data/settings_repository.dart';
import '../../settings/domain/settings_models.dart';
import '../domain/image_models.dart';
import 'image_dao.dart';
import 'image_storage.dart';

/// 生图仓储：生图模型来自统一的「API 配置」（kind = image），
/// 图片落盘 + 入库、字块增删也在这里。
class ImageRepository {
  ImageRepository({
    required ImageDao dao,
    required ImageStorage storage,
    required SettingsRepository settings,
  })  : _dao = dao,
        _storage = storage,
        _settings = settings;

  final ImageDao _dao;
  final ImageStorage _storage;
  final SettingsRepository _settings;

  // ───────────────────────────── 生图模型（来自 API 配置） ─────────────────────────────

  /// 已保存的生图模型配置（设置 → API 配置 里「用途」选生图模型的那批）。
  List<ApiConfig> imageConfigs() => _settings.imageApiConfigs();

  ApiConfig? imageConfigById(String id) {
    for (final c in imageConfigs()) {
      if (c.id == id) return c;
    }
    return null;
  }

  /// 把一条 API 配置翻成生图客户端要的轻量配置（Base URL / 模型 / 尺寸）。
  ImageGenConfig genConfigOf(ApiConfig config) => ImageGenConfig(
        baseUrl: config.baseUrl,
        model: config.model,
        size: config.imageSize.trim().isEmpty
            ? ImageGenConfig.defaultSize
            : config.imageSize,
      );

  Future<String> apiKey(ApiConfig config) => _settings.apiKey(config);

  // ───────────────────────────── 图片 ─────────────────────────────

  List<GeneratedImage> images(String cardId) => _dao.imagesByCard(cardId);

  /// 全局图库：所有角色卡 + 全局生成的图片
  List<GeneratedImage> allImages() => _dao.allImages();

  Future<GeneratedImage> saveGenerated({
    required String cardId,
    String? sessionId,
    String? messageId,
    required String prompt,
    required String negative,
    required String model,
    required String size,
    required Uint8List bytes,
  }) async {
    final id = newId();
    final rel = await _storage.save(cardId, id, bytes);
    final image = GeneratedImage(
      id: id,
      cardId: cardId,
      sessionId: sessionId,
      messageId: messageId,
      prompt: prompt,
      negativePrompt: negative,
      model: model,
      size: size,
      filePath: rel,
      createdAt: nowMs(),
    );
    _dao.insertImage(image);
    return image;
  }

  Future<void> deleteImage(GeneratedImage image) async {
    _dao.deleteImage(image.id);
    await _storage.remove(image.filePath);
  }

  File? fileOf(GeneratedImage image) => _storage.file(image.filePath);

  // ───────────────────────────── 提示词字块 ─────────────────────────────

  List<ImagePromptBlock> blocks(String cardId) => _dao.blocksByCard(cardId);

  ImagePromptBlock? block(String id) => _dao.blockById(id);

  void saveBlock(ImagePromptBlock block) => _dao.saveBlock(block);

  void deleteBlock(String id) => _dao.deleteBlock(id);
}
