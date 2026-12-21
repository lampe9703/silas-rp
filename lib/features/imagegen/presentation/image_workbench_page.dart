import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';

import '../../../app_providers.dart';
import '../../../core/network/api_exception.dart';
import '../../../core/utils/ids.dart';
import '../../../core/utils/time_utils.dart';
import '../../../shared/glass_route.dart';
import '../../../shared/widgets/app_widgets.dart';
import '../../chat/presentation/controllers/chat_controller.dart';
import '../../settings/domain/settings_models.dart';
import '../../settings/presentation/api_config_edit_page.dart';
import '../../settings/presentation/settings_page.dart' show apiConfigsProvider;
import '../domain/image_models.dart';
import '../domain/image_prompt_skill.dart';

/// 生图工作台：
/// - 角色卡工作台有三个页签（位于屏幕底部）：「提炼」「提示词字块」「图库」。
///   「提炼」只用于输入一段内容并选提炼模型，把内容提炼成生图提示词，
///   完成后自动填入「提示词字块」等用户确认后再生成。
/// - 全局工作台（[ImageWorkbenchPage.global]）只有「提示词字块」「图库」两个页签：
///   从角色卡仓库顶部进入，图库汇总所有角色卡与全局生成的图片；在这里生成的图片
///   记到全局作用域，不会出现在任何角色卡的图库里。
class ImageWorkbenchPage extends ConsumerStatefulWidget {
  const ImageWorkbenchPage({
    super.key,
    required this.cardId,
    this.sessionId,
  }) : global = false;

  /// 全局工作台：不绑定任何角色卡与会话，汇总全部已生成图片
  const ImageWorkbenchPage.global({super.key})
      : cardId = null,
        sessionId = null,
        global = true;

  /// 所属角色卡；全局工作台为 null
  final String? cardId;

  /// 是否全局工作台
  final bool global;
  final String? sessionId;

  @override
  ConsumerState<ImageWorkbenchPage> createState() => _ImageWorkbenchPageState();
}

class _ImageWorkbenchPageState extends ConsumerState<ImageWorkbenchPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  final TextEditingController _prompt = TextEditingController();
  final TextEditingController _negative = TextEditingController();
  final TextEditingController _refineInput = TextEditingController();

  List<GeneratedImage> _images = <GeneratedImage>[];
  List<ImagePromptBlock> _blocks = <ImagePromptBlock>[];

  /// 用于「提炼」页的对话模型（提炼模型）；null = 跟随默认配置
  String? _textConfigId;

  /// 用于「生成图片」的生图模型（API 配置里用途为生图模型）；null = 第一项
  String? _imageConfigId;

  bool _refining = false;
  bool _generating = false;
  CancelToken? _refineCancel;
  CancelToken? _generateCancel;

  bool get _isGlobal => widget.global;

  /// 角色卡工作台：0 提炼 / 1 提示词字块 / 2 图库；全局工作台：0 提示词字块 / 1 图库
  int get _promptTabIndex => _isGlobal ? 0 : 1;
  int get _galleryTabIndex => _isGlobal ? 1 : 2;

  /// 当前作用域的 card_id：角色卡工作台 = 卡 id；全局工作台 = 全局占位值
  String get _scopeId => widget.cardId ?? kGlobalImageScopeId;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: _isGlobal ? 2 : 3, vsync: this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reload();
    });
  }

  @override
  void dispose() {
    _refineCancel?.cancel('disposed');
    _generateCancel?.cancel('disposed');
    _tabs.dispose();
    _prompt.dispose();
    _negative.dispose();
    _refineInput.dispose();
    super.dispose();
  }

  void _reload() {
    final repo = ref.read(imageRepositoryProvider);
    final images =
        _isGlobal ? repo.allImages() : repo.images(_scopeId);
    final blocks = repo.blocks(_scopeId);
    if (!mounted) return;
    setState(() {
      _images = images;
      _blocks = blocks;
    });
  }

  ApiConfig? _resolveTextConfig(List<ApiConfig> configs) {
    if (configs.isEmpty) return null;
    final id = _textConfigId;
    if (id != null) {
      for (final c in configs) {
        if (c.id == id) return c;
      }
    }
    final def = ref.read(appSettingsProvider).defaultApiConfigId;
    if (def != null && def.isNotEmpty) {
      for (final c in configs) {
        if (c.id == def) return c;
      }
    }
    return configs.first;
  }

  ApiConfig? _resolveImageConfig(List<ApiConfig> imageConfigs) {
    if (imageConfigs.isEmpty) return null;
    final id = _imageConfigId;
    if (id != null) {
      for (final c in imageConfigs) {
        if (c.id == id) return c;
      }
    }
    return imageConfigs.first;
  }

  /// 选生图模型：列出所有用途为「生图模型」的 API 配置，最后一项可新建。
  Future<void> _pickImageConfig(List<ApiConfig> imageConfigs) async {
    parkKeyboard(context);
    const addSentinel = '__add_image_config__';
    final current = _resolveImageConfig(imageConfigs)?.id;
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        final scheme = Theme.of(sheetContext).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                  child: Text(
                    '选择生图模型',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                  child: Text(
                    '来自「设置 → API 配置」里用途为「生图模型」的配置',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const Divider(height: 1),
                for (final config in imageConfigs)
                  ListTile(
                    dense: true,
                    title: Text(
                      config.name.isEmpty ? config.model : config.name,
                      style: const TextStyle(fontSize: 13.5),
                    ),
                    subtitle: Text(
                      '${config.model} · ${config.imageSize.isEmpty ? ImageGenConfig.defaultSize : config.imageSize}',
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    trailing: config.id == current
                        ? Icon(
                            Icons.check_rounded,
                            size: 18,
                            color: scheme.primary,
                          )
                        : null,
                    onTap: () => Navigator.of(sheetContext).pop(config.id),
                  ),
                const Divider(height: 1),
                ListTile(
                  dense: true,
                  leading: Icon(
                    Icons.add_photo_alternate_outlined,
                    size: 18,
                    color: scheme.primary,
                  ),
                  title: Text(
                    '添加生图模型…',
                    style: TextStyle(fontSize: 13.5, color: scheme.primary),
                  ),
                  onTap: () => Navigator.of(sheetContext).pop(addSentinel),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (!mounted || picked == null) return;
    if (picked == addSentinel) {
      await _openImageConfigEditor(null);
      return;
    }
    setState(() => _imageConfigId = picked);
  }

  /// 打开生图模型的新建/编辑页（就是设置里同一个「API 配置」页，用途预设为生图模型）。
  Future<void> _openImageConfigEditor(ApiConfig? config) async {
    parkKeyboard(context);
    await Navigator.of(context).push(
      glassPageRoute<void>(
        ApiConfigEditPage(
          configId: config?.id,
          initialKind: ApiConfig.kindImage,
        ),
      ),
    );
    if (!mounted) return;
    // 配置可能被删掉：清掉指向已不存在配置的选择
    final remaining = ref.read(imageRepositoryProvider).imageConfigs();
    if (_imageConfigId != null &&
        !remaining.any((c) => c.id == _imageConfigId)) {
      setState(() => _imageConfigId = null);
    }
    _reload();
  }

  static String _autoTitle(String prompt) {
    final flat = prompt.replaceAll(RegExp(r'\s+'), '').trim();
    if (flat.isEmpty) return '未命名字块';
    return flat.length > 14 ? '${flat.substring(0, 14)}…' : flat;
  }

  Future<void> _pickTextConfig(List<ApiConfig> configs) async {
    parkKeyboard(context);
    final current = _resolveTextConfig(configs)?.id;
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        final scheme = Theme.of(sheetContext).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                  child: Text(
                    '选择提炼模型',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                  child: Text(
                    '用于在「提炼」页把输入内容提炼成生图提示词的对话模型',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const Divider(height: 1),
                for (final config in configs)
                  ListTile(
                    dense: true,
                    title: Text(
                      config.name.isEmpty ? config.model : config.name,
                      style: const TextStyle(fontSize: 13.5),
                    ),
                    subtitle: Text(
                      config.model,
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    trailing: config.id == current
                        ? Icon(
                            Icons.check_rounded,
                            size: 18,
                            color: scheme.primary,
                          )
                        : null,
                    onTap: () => Navigator.of(sheetContext).pop(config.id),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (picked != null && mounted) setState(() => _textConfigId = picked);
  }

  Future<void> _saveBlock({String? title, bool silent = false}) async {
    final content = _prompt.text.trim();
    if (content.isEmpty) {
      if (!silent) showToast(context, '提示词还是空的，先写一句画面描述');
      return;
    }
    final now = nowMs();
    final block = ImagePromptBlock(
      id: newId(),
      cardId: _scopeId,
      title: title ?? _autoTitle(content),
      content: content,
      negative: _negative.text.trim(),
      createdAt: now,
      updatedAt: now,
    );
    ref.read(imageRepositoryProvider).saveBlock(block);
    _reload();
    if (!silent && mounted) showToast(context, '已存为字块');
  }

  void _useBlock(ImagePromptBlock block) {
    _prompt.text = block.content;
    _negative.text = block.negative;
    _tabs.animateTo(_promptTabIndex);
    showToast(context, '已填入提示词，可直接生成或修改');
  }

  Future<void> _deleteBlock(ImagePromptBlock block) async {
    final ok = await showConfirmDialog(
      context,
      title: '删除字块',
      message: '「${block.title}」将从字块列表里删除。',
      confirmText: '删除',
      danger: true,
    );
    if (!ok) return;
    ref.read(imageRepositoryProvider).deleteBlock(block.id);
    _reload();
  }

  Future<void> _generate() async {
    if (_generating) return;
    parkKeyboard(context);
    final prompt = _prompt.text.trim();
    if (prompt.isEmpty) {
      showToast(context, '先写一句画面描述（或到「提炼」页让 AI 生成提示词）');
      return;
    }
    final repo = ref.read(imageRepositoryProvider);
    final imageConfigs = repo.imageConfigs();
    final imageConfig = _resolveImageConfig(imageConfigs);
    if (imageConfig == null) {
      showToast(context, '还没有生图模型：在「设置 → API 配置」添加一个，用途选「生图模型」');
      await _openImageConfigEditor(null);
      return;
    }
    final cfg = repo.genConfigOf(imageConfig);

    setState(() => _generating = true);
    final cancel = CancelToken();
    _generateCancel = cancel;
    try {
      final key = await repo.apiKey(imageConfig);
      final negative = _negative.text.trim();
      final bytes = await ref.read(imageGenClientProvider).generate(
            config: cfg,
            apiKey: key,
            prompt: prompt,
            negativePrompt: negative,
            cancelToken: cancel,
          );
      final sessionId = _isGlobal
          ? null
          : (widget.sessionId ??
              ref.read(chatControllerProvider(widget.cardId!)).session?.id);
      await repo.saveGenerated(
        cardId: _scopeId,
        sessionId: sessionId,
        messageId: null,
        prompt: prompt,
        negative: negative,
        model: cfg.model,
        size: cfg.size,
        bytes: bytes,
      );
      if (!mounted) return;
      _reload();
      _tabs.animateTo(_galleryTabIndex);
      showToast(context, _isGlobal ? '已生成并保存到全局图库' : '已生成并保存到图库');
    } on ApiException catch (e) {
      if (mounted && e.kind != ApiErrorKind.cancelled) {
        showToast(context, e.userMessage);
      }
    } catch (e) {
      if (mounted) showToast(context, '生成失败：$e');
    } finally {
      _generateCancel = null;
      if (mounted) setState(() => _generating = false);
    }
  }

  Future<void> _deleteImage(GeneratedImage image) async {
    final String message;
    if (_isGlobal) {
      message = image.isGlobalScope
          ? '这张图片将从全局图库中永久删除。'
          : '这张图片将从全局图库中永久删除，同时也会从它所属角色卡的图库中消失。';
    } else {
      final cardName =
          ref.read(chatControllerProvider(widget.cardId!)).card?.name ?? '';
      message = '这张图片将从「$cardName」的图库中永久删除。';
    }
    final ok = await showConfirmDialog(
      context,
      title: '删除图片',
      message: message,
      confirmText: '删除',
      danger: true,
    );
    if (!ok) return;
    await ref.read(imageRepositoryProvider).deleteImage(image);
    _reload();
    if (mounted) showToast(context, '已删除');
  }

  Widget _viewerAction({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    Color? color,
  }) {
    return TextButton.icon(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        minimumSize: const Size(0, 36),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: color,
      ),
      icon: Icon(icon, size: 16),
      label: Text(label, style: TextStyle(fontSize: 13, color: color)),
    );
  }

  /// 下载 = 保存到系统相册（Android 的「相册 / Pictures」、iOS 的照片）。
  /// 用 gal 走 MediaStore / Photos：Android 10+ 不需要任何权限，
  /// 10 以下会在第一次保存时弹一次存储权限申请。
  Future<void> _downloadImage(GeneratedImage image) async {
    final file = ref.read(imageRepositoryProvider).fileOf(image);
    if (file == null) {
      showToast(context, '图片文件已丢失，无法下载');
      return;
    }
    try {
      var granted = await Gal.hasAccess(toAlbum: true);
      if (!granted) {
        granted = await Gal.requestAccess(toAlbum: true);
      }
      if (!granted) {
        if (mounted) showToast(context, '没有相册写入权限，无法保存');
        return;
      }
      await Gal.putImage(file.path, album: 'Silas RP');
      if (mounted) showToast(context, '已保存到相册「Silas RP」');
    } on GalException catch (e) {
      if (mounted) showToast(context, '保存失败：${e.type.message}');
    } catch (e) {
      if (mounted) showToast(context, '保存失败：$e');
    }
  }

  Future<void> _openViewer(GeneratedImage image) async {
    final file = ref.read(imageRepositoryProvider).fileOf(image);
    final screen = MediaQuery.of(context).size;
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black87,
      builder: (dialogContext) {
        final scheme = Theme.of(dialogContext).colorScheme;
        return Dialog(
          insetPadding: const EdgeInsets.all(12),
          clipBehavior: Clip.antiAlias,
          child: SizedBox(
            height: screen.height * 0.74,
            child: Column(
              children: <Widget>[
                Expanded(
                  child: InteractiveViewer(
                    maxScale: 4,
                    child: file == null
                        ? const Center(child: Text('图片文件已丢失'))
                        : Image.file(
                            file,
                            fit: BoxFit.contain,
                            errorBuilder: (_, __, ___) =>
                                const Center(child: Text('图片无法解码')),
                          ),
                  ),
                ),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '${formatDateTime(image.createdAt)} · ${image.model}'
                        '${image.size.isEmpty ? '' : ' · ${image.size}'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 92),
                        child: SingleChildScrollView(
                          child: Text(
                            image.prompt,
                            style: const TextStyle(fontSize: 12.5, height: 1.5),
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      // 用 Wrap 而不是 Row：四个按钮在窄屏上自动换行，不会溢出
                      Wrap(
                        spacing: 2,
                        runSpacing: 0,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          _viewerAction(
                            icon: Icons.copy_rounded,
                            label: '复制提示词',
                            onPressed: () async {
                              await Clipboard.setData(
                                ClipboardData(text: image.prompt),
                              );
                              if (dialogContext.mounted) {
                                Navigator.of(dialogContext).pop();
                              }
                              if (mounted) showToast(context, '提示词已复制');
                            },
                          ),
                          _viewerAction(
                            icon: Icons.replay_rounded,
                            label: '用作提示词',
                            onPressed: () {
                              Navigator.of(dialogContext).pop();
                              _prompt.text = image.prompt;
                              _negative.text = image.negativePrompt;
                              _tabs.animateTo(_promptTabIndex);
                            },
                          ),
                          _viewerAction(
                            icon: Icons.download_rounded,
                            label: '下载',
                            onPressed: () {
                              Navigator.of(dialogContext).pop();
                              _downloadImage(image);
                            },
                          ),
                          _viewerAction(
                            icon: Icons.delete_outline_rounded,
                            label: '删除',
                            color: scheme.error,
                            onPressed: () {
                              Navigator.of(dialogContext).pop();
                              _deleteImage(image);
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final cardName = _isGlobal
        ? ''
        : (ref.watch(chatControllerProvider(widget.cardId!)).card?.name ?? '');

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _isGlobal
              ? '生图工作台 · 全局'
              : (cardName.isEmpty ? '生图工作台' : '生图工作台 · $cardName'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: TabBarView(
        controller: _tabs,
        children: <Widget>[
          if (!_isGlobal) _buildRefineTab(context, cardName),
          _buildPromptTab(context, cardName),
          _buildGalleryTab(context),
        ],
      ),
      // 页签按钮放在屏幕底部（「提炼」「提示词字块」「图库」）
      bottomNavigationBar: Material(
        color: Theme.of(context).colorScheme.surface,
        child: SafeArea(
          top: false,
          child: TabBar(
            controller: _tabs,
            tabs: <Widget>[
              if (!_isGlobal) const Tab(text: '提炼'),
              const Tab(text: '提示词字块'),
              Tab(text: '图库（${_images.length}）'),
            ],
          ),
        ),
      ),
    );
  }

  /// 「提炼」页签（仅角色卡工作台）：用户输入一段内容 + 选提炼模型 → 提炼成生图提示词
  /// → 自动填入「提示词字块」并保存字块，等用户确认后点「生成图片」。
  Widget _buildRefineTab(BuildContext context, String cardName) {
    final scheme = Theme.of(context).colorScheme;
    final allConfigs = ref.watch(apiConfigsProvider);
    final chatConfigs = allConfigs
        .where((c) => c.kind == ApiConfig.kindChat)
        .toList(growable: false);
    final textConfig = _resolveTextConfig(chatConfigs);

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '输入提炼',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            ),
            Text(
              '仅对「$cardName」生效',
              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _refineInput,
          maxLines: 10,
          minLines: 5,
          style: const TextStyle(fontSize: 14, height: 1.55),
          decoration: const InputDecoration(
            hintText: '输入一段场景、设定或剧情（角色外貌服饰、动作神态、场景光线、画风等），'
                'AI 会把它提炼成生图提示词',
          ),
        ),
        const SizedBox(height: 6),
        // 提炼模型：只列对话模型
        InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: chatConfigs.isEmpty ? null : () => _pickTextConfig(chatConfigs),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.psychology_outlined,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    textConfig == null
                        ? '提炼模型：未配置（先到「设置 → API 配置」添加对话模型）'
                        : '提炼模型：${textConfig.name.isEmpty ? textConfig.model : textConfig.name} · ${textConfig.model}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                if (chatConfigs.isNotEmpty)
                  Icon(
                    Icons.expand_more_rounded,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 6),
        SizedBox(
          width: double.infinity,
          child: _refining
              ? OutlinedButton.icon(
                  onPressed: () => _refineCancel?.cancel('user_cancelled'),
                  icon: const Icon(Icons.stop_circle_outlined, size: 18),
                  label: const Text('取消提炼'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(46),
                  ),
                )
              : FilledButton.icon(
                  onPressed: _refineToPrompt,
                  icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                  label: const Text('提炼为生图提示词'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(46),
                  ),
                ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 8, left: 2),
          child: Text(
            '用上面选中的提炼模型和内置技能「${ImagePromptSkill.name}」把输入内容提炼成生图提示词'
            '（会附带当前角色卡的名字、设定与性格，用于补全角色外貌；输入内容仍为主，'
            '与角色无关时不会硬套角色）。提炼完成后会自动填入「提示词字块」，确认或修改后再点「生成图片」。',
            style: TextStyle(
              fontSize: 11,
              height: 1.5,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  /// 输入提炼：把「提炼」页的输入交给对话模型，结果填入提示词字块并保存字块。
  Future<void> _refineToPrompt() async {
    if (_refining) return;
    parkKeyboard(context);
    final input = _refineInput.text.trim();
    if (input.isEmpty) {
      showToast(context, '先输入一段内容，再点「提炼为生图提示词」');
      return;
    }
    final configs = ref.read(settingsRepositoryProvider).chatApiConfigs();
    final config = _resolveTextConfig(configs);
    if (config == null) {
      showToast(context, '还没有可用的提炼模型：先到「设置 → API 配置」添加对话模型');
      return;
    }
    final settings = ref.read(appSettingsProvider);
    // 把当前角色卡一起交给提炼模型：输入片段往往没写角色外貌，靠角色设定补全
    final card = ref.read(characterRepositoryProvider).byId(widget.cardId!);
    final payload = ImagePromptSkill.buildRefineMessages(
      text: input,
      card: card,
      systemPromptOverride: settings.imageSkillPrompt,
    );
    setState(() => _refining = true);
    final cancel = CancelToken();
    _refineCancel = cancel;
    try {
      final key = await ref.read(settingsRepositoryProvider).apiKey(config);
      final buffer = StringBuffer();
      await for (final event
          in ref.read(openAiClientProvider).streamChat(
                config: config,
                apiKey: key,
                messages: payload,
                cancelToken: cancel,
                maxTokens: 600,
                temperature: 0.8,
                topP: config.topP ?? settings.topP,
              )) {
        final delta = event.contentDelta;
        if (delta != null) buffer.write(delta);
      }
      final prompt = ImagePromptSkill.cleanOutput(buffer.toString());
      if (!mounted) return;
      if (prompt.isEmpty) {
        showToast(context, '提炼模型没有返回可用的提示词，稍后再试或换一个模型');
        return;
      }
      _prompt.text = prompt;
      await _saveBlock(title: _autoTitle(prompt), silent: true);
      if (!mounted) return;
      _tabs.animateTo(_promptTabIndex);
      showToast(context, '已提炼并填入「提示词字块」，确认或修改后点「生成图片」');
    } on ApiException catch (e) {
      if (mounted && e.kind != ApiErrorKind.cancelled) {
        showToast(context, e.userMessage);
      }
    } catch (e) {
      if (mounted) showToast(context, '提炼失败：$e');
    } finally {
      _refineCancel = null;
      if (mounted) setState(() => _refining = false);
    }
  }

  Widget _buildPromptTab(BuildContext context, String cardName) {
    final scheme = Theme.of(context).colorScheme;
    final allConfigs = ref.watch(apiConfigsProvider);
    final imageConfigs =
        allConfigs.where((c) => c.isImage).toList(growable: false);
    final imageConfig = _resolveImageConfig(imageConfigs);

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '提示词字块',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            ),
            Text(
              _isGlobal ? '全局字块（不归属任何角色卡）' : '仅对「$cardName」生效',
              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _prompt,
          maxLines: 6,
          minLines: 4,
          style: const TextStyle(fontSize: 14, height: 1.55),
          decoration: const InputDecoration(
            hintText: '描述你想生成的画面：主体、外貌服饰、动作神态、构图、光线、场景、画风…',
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _negative,
          maxLines: 2,
          minLines: 1,
          style: const TextStyle(fontSize: 13, height: 1.5),
          decoration: const InputDecoration(
            hintText: '负面提示词（可选）：不希望出现的内容',
          ),
        ),
        const SizedBox(height: 6),
        // 生图模型：从「设置 → API 配置」里用途为「生图模型」的配置里选
        InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => _pickImageConfig(imageConfigs),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.image_outlined,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    imageConfig == null
                        ? '生图模型：未配置（点此添加，用途选「生图模型」）'
                        : '生图模型：${imageConfig.name.isEmpty ? imageConfig.model : imageConfig.name} · ${imageConfig.model}'
                            '${imageConfig.imageSize.isEmpty ? '' : ' · ${imageConfig.imageSize}'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                Icon(
                  Icons.expand_more_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
        // 提示词字块页签只负责「确认提示词并开始生图」；
        // 选提炼模型 / 让 AI 生成提示词统一由「提炼」页签承担（全局工作台没有该页签）
        SizedBox(
          width: double.infinity,
          child: _generating
              ? OutlinedButton.icon(
                  onPressed: () => _generateCancel?.cancel('user_cancelled'),
                  icon: const Icon(Icons.stop_circle_outlined, size: 18),
                  label: const Text('取消生成'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(46),
                  ),
                )
              : FilledButton.icon(
                  onPressed: _generate,
                  icon: const Icon(Icons.image_rounded, size: 18),
                  label: const Text('生成图片'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(46),
                  ),
                ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 8, left: 2),
          child: Text(
            _isGlobal
                ? '全局工作台不绑定聊天记录：直接写提示词点「生成图片」即可；'
                    '这里生成的图片只保存在全局图库，不会出现在任何角色卡的图库里。'
                : '确认或修改提示词后点「生成图片」；需要 AI 生成提示词请到「提炼」页签。',
            style: TextStyle(
              fontSize: 11,
              height: 1.5,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '已存字块（${_blocks.length}）',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: () => _saveBlock(),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: const Text('存为字块'),
            ),
          ],
        ),
        if (_blocks.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: Center(
              child: Text(
                '还没有字块：点「存为字块」保存当前提示词，或到「提炼」页让 AI 生成',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ),
          )
        else
          for (final block in _blocks) _buildBlockCard(context, block),
      ],
    );
  }

  Widget _buildBlockCard(BuildContext context, ImagePromptBlock block) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _useBlock(block),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      block.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      block.content,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      formatDateTime(block.updatedAt),
                      style: TextStyle(
                        fontSize: 10.5,
                        color: scheme.onSurfaceVariant.withOpacity(0.85),
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '复制',
                icon: const Icon(Icons.copy_rounded, size: 17),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: block.content));
                  if (!mounted) return;
                  showToast(this.context, '已复制');
                },
              ),
              IconButton(
                tooltip: '删除',
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 18,
                  color: scheme.error,
                ),
                onPressed: () => _deleteBlock(block),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildGalleryTab(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_images.isEmpty) {
      return EmptyState(
        icon: Icons.photo_library_outlined,
        title: _isGlobal ? '全局图库还是空的' : '这张角色卡的图库还是空的',
        description: _isGlobal
            ? '在「提示词字块」里写好描述并点「生成图片」，'
                '或在各角色卡的生图工作台里生成图片——所有角色卡的图片都会汇总到这里。\n'
                '删除角色卡后，它的图片也会保留在全局图库。'
            : '在「提示词字块」里写好描述并点「生成图片」，'
                '或在「提炼」里输入一段内容让 AI 提炼成提示词。\n'
                '图库按角色卡隔离，不同卡的图片不会混在一起；删除角色卡后图片会回退到全局图库。',
      );
    }
    final repo = ref.read(imageRepositoryProvider);
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 32),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        childAspectRatio: 0.78,
      ),
      itemCount: _images.length,
      itemBuilder: (context, index) {
        final image = _images[index];
        final file = repo.fileOf(image);
        return GestureDetector(
          onTap: () => _openViewer(image),
          onLongPress: () => _deleteImage(image),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                file == null
                    ? Container(
                        color: scheme.surfaceContainerHighest,
                        alignment: Alignment.center,
                        child: Text(
                          '图片已丢失',
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      )
                    : Image.file(
                        file,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => Container(
                          color: scheme.surfaceContainerHighest,
                          alignment: Alignment.center,
                          child: Icon(
                            Icons.broken_image_outlined,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(8, 16, 8, 6),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: <Color>[
                          Colors.transparent,
                          Colors.black.withOpacity(0.62),
                        ],
                      ),
                    ),
                    child: Text(
                      formatDateTime(image.createdAt),
                      style: const TextStyle(fontSize: 10.5, color: Colors.white),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
