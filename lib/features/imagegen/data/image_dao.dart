import '../../../core/db/app_database.dart';
import '../domain/image_models.dart';

/// 生图数据访问：生成的图片记录 + 提示词字块。
///
/// 两张表都带 `card_id` 外键（随角色卡删除级联），所有查询按卡过滤——
/// 不同角色卡之间的图库互不可见。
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
