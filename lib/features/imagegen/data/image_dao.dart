import '../../../core/db/app_database.dart';
import '../domain/image_models.dart';

/// 生图数据访问：生成的图片记录 + 提示词字块。
///
/// 两张表都不带外键（v20 起）：角色卡图库按 card_id 过滤、互不可见；
/// 全局图库用 [kGlobalImageScopeId] 作为 card_id，查看全部图片用 [allImages]。
/// 删除角色卡时由 [releaseCard] 把该卡图片改挂到全局、字块随卡删除。
class ImageDao {
  ImageDao(this._db);

  final AppDatabase _db;

  // ───────────────────────────── 图片 ─────────────────────────────

  List<GeneratedImage> imagesByCard(String cardId) {
    final rows = _db.select(
      'SELECT * FROM generated_images WHERE card_id = ? '
      'ORDER BY created_at DESC, id DESC',
      [cardId],
    );
    return rows.map(GeneratedImage.fromRow).toList();
  }

  /// 全局图库：所有已生成的图片（各角色卡 + 全局自己生成的）。
  List<GeneratedImage> allImages() {
    final rows = _db.select(
      'SELECT * FROM generated_images ORDER BY created_at DESC, id DESC',
    );
    return rows.map(GeneratedImage.fromRow).toList();
  }

  /// 角色卡被删除时调用：该卡的生图作品改挂到全局图库（保留），字块随卡删除。
  /// 返回被保留的图片数量。
  int releaseCard(String cardId) {
    final moved = countByCard(cardId);
    _db.transaction(() {
      _db.execute(
        'UPDATE generated_images SET card_id = ? WHERE card_id = ?',
        [kGlobalImageScopeId, cardId],
      );
      _db.execute(
        'DELETE FROM image_prompt_blocks WHERE card_id = ?',
        [cardId],
      );
    });
    return moved;
  }

  void insertImage(GeneratedImage image) {
    _db.execute(
      'INSERT INTO generated_images '
      '(id, card_id, session_id, message_id, prompt, negative, model, size, '
      'file_path, created_at) VALUES (?,?,?,?,?,?,?,?,?,?)',
      <Object?>[
        image.id,
        image.cardId,
        image.sessionId,
        image.messageId,
        image.prompt,
        image.negativePrompt,
        image.model,
        image.size,
        image.filePath,
        image.createdAt,
      ],
    );
  }

  void deleteImage(String id) {
    _db.execute('DELETE FROM generated_images WHERE id = ?', [id]);
  }

  int countByCard(String cardId) {
    final rows = _db.select(
      'SELECT COUNT(*) AS c FROM generated_images WHERE card_id = ?',
      [cardId],
    );
    return (rows.first['c'] as int?) ?? 0;
  }

  // ───────────────────────────── 提示词字块 ─────────────────────────────

  List<ImagePromptBlock> blocksByCard(String cardId) {
    final rows = _db.select(
      'SELECT * FROM image_prompt_blocks WHERE card_id = ? '
      'ORDER BY updated_at DESC, id DESC',
      [cardId],
    );
    return rows.map(ImagePromptBlock.fromRow).toList();
  }

  ImagePromptBlock? blockById(String id) {
    final rows = _db.select(
      'SELECT * FROM image_prompt_blocks WHERE id = ?',
      [id],
    );
    if (rows.isEmpty) return null;
    return ImagePromptBlock.fromRow(rows.first);
  }

  void saveBlock(ImagePromptBlock block) {
    _db.execute(
      'INSERT INTO image_prompt_blocks '
      '(id, card_id, title, content, negative, created_at, updated_at) '
      'VALUES (?,?,?,?,?,?,?) '
      'ON CONFLICT(id) DO UPDATE SET '
      'title = excluded.title, content = excluded.content, '
      'negative = excluded.negative, updated_at = excluded.updated_at',
      <Object?>[
        block.id,
        block.cardId,
        block.title,
        block.content,
        block.negative,
        block.createdAt,
        block.updatedAt,
      ],
    );
  }

  void deleteBlock(String id) {
    _db.execute('DELETE FROM image_prompt_blocks WHERE id = ?', [id]);
  }
}
