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

/// 生图工作台：两个大板块——「提示词字块」与「图库」。
///
/// 图库与字块都按角色卡隔离（表里按 card_id 过滤、文件按 card 分目录）。
/// 两种入口：
/// - 聊天页右上角菜单「生图工作台」：直接进来写提示词 / 看图库；
/// - 消息长按「生成当前图片」：[focusMessageId] + [autoDescribe]，
///   进页后先用内置技能「画面描述提炼」把那一刻的画面写成提示词，等玩家确认。
class ImageWorkbenchPage extends ConsumerStatefulWidget {
  const ImageWorkbenchPage({
    super.key,
    required this.cardId,
    this.sessionId,
    this.focusMessageId,
    this.autoDescribe = false,
  });

  final String cardId;
  final String? sessionId;

  /// 从哪条消息的「生成当前图片」进来的（AI 描述只取到这条为止，并记进图片溯源）
  final String? focusMessageId;

  /// 进页后自动跑一次「AI 描述当前画面」
  final bool autoDescribe;

  @override
  ConsumerState<ImageWorkbenchPage> createState() => _ImageWorkbenchPageState();
}

class _ImageWorkbenchPageState extends ConsumerState<ImageWorkbenchPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);
  final TextEditingController _prompt = TextEditingController();
  final TextEditingController _negative = TextEditingController();

  List<GeneratedImage> _images = <GeneratedImage>[];
  List<ImagePromptBlock> _blocks = <ImagePromptBlock>[];

  /// 用于「AI 描述当前画面」的对话模型；null = 跟随默认配置
  String? _textConfigId;

  /// 用于「生成图片」的生图模型（API 配置里用途为生图模型）；null = 第一项
  String? _imageConfigId;

  bool _describing = false;
  bool _generating = false;
  bool _autoRan = false;
  CancelToken? _describeCancel;
  CancelToken? _generateCancel;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reload();
      if (widget.autoDescribe && !_autoRan) {
        _autoRan = true;
        _describeScene();
      }
    });
  }

  @override
  void dispose() {
    _describeCancel?.cancel('disposed');
    _generateCancel?.cancel('disposed');
    _tabs.dispose();
    _prompt.dispose();
    _negative.dispose();
    super.dispose();
  }

  void _reload() {
    final repo = ref.read(imageRepositoryProvider);
    final images = repo.images(widget.cardId);
    final blocks = repo.blocks(widget.cardId);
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
                    '选择描述模型',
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
                    '用于把当前画面提炼成生图提示词的对话模型',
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

  /// 内置技能「画面描述提炼」：用已保存的对话模型把当前画面写成提示词。
  Future<void> _describeScene() async {
    if (_describing) return;
    parkKeyboard(context);
    final chatState = ref.read(chatControllerProvider(widget.cardId));
    final card = chatState.card;
    if (card == null) {
      showToast(context, '角色卡不存在');
      return;
    }
    // 描述画面用对话模型；生图模型不参与
    final configs = ref.read(settingsRepositoryProvider).chatApiConfigs();
    final config = _resolveTextConfig(configs);
    if (config == null) {
      showToast(context, '还没有可用的对话模型：先到「设置 → API 配置」添加');
      return;
    }
    final settings = ref.read(appSettingsProvider);
    final payload = ImagePromptSkill.buildMessages(
      card: card,
      messages: chatState.messages,
      userName: settings.userName,
      focusMessageId: widget.focusMessageId,
      systemPromptOverride: settings.imageSkillPrompt,
    );

    setState(() => _describing = true);
    final cancel = CancelToken();
    _describeCancel = cancel;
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
        showToast(context, '模型没有返回可用的画面描述，稍后再试或换一个模型');
        return;
      }
      _prompt.text = prompt;
      await _saveBlock(title: _autoTitle(prompt), silent: true);
      if (mounted) showToast(context, '画面描述已生成，确认或修改后再点「生成图片」');
    } on ApiException catch (e) {
      if (mounted && e.kind != ApiErrorKind.cancelled) {
        showToast(context, e.userMessage);
      }
    } catch (e) {
      if (mounted) showToast(context, '生成描述失败：$e');
    } finally {
      _describeCancel = null;
      if (mounted) setState(() => _describing = false);
    }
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
      cardId: widget.cardId,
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
    _tabs.animateTo(0);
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
      showToast(context, '先写一句画面描述（或点「AI 描述当前画面」）');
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
      final sessionId = widget.sessionId ??
          ref.read(chatControllerProvider(widget.cardId)).session?.id;
      await repo.saveGenerated(
        cardId: widget.cardId,
        sessionId: sessionId,
        messageId: widget.focusMessageId,
        prompt: prompt,
        negative: negative,
        model: cfg.model,
        size: cfg.size,
        bytes: bytes,
      );
      if (!mounted) return;
      _reload();
      _tabs.animateTo(1);
      showToast(context, '已生成并保存到图库');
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
    final ok = await showConfirmDialog(
      context,
      title: '删除图片',
      message: '这张图片将从「${ref.read(chatControllerProvider(widget.cardId)).card?.name ?? ''}」的图库中永久删除。',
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
                              _tabs.animateTo(0);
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
    final chatState = ref.watch(chatControllerProvider(widget.cardId));
    final cardName = chatState.card?.name ?? '';

    return Scaffold(
      appBar: AppBar(
        title: Text(
          cardName.isEmpty ? '生图工作台' : '生图工作台 · $cardName',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        bottom: TabBar(
          controller: _tabs,
          tabs: <Widget>[
            const Tab(text: '提示词字块'),
            Tab(text: '图库（${_images.length}）'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabs,
        children: <Widget>[
          _buildPromptTab(context, chatState),
          _buildGalleryTab(context),
        ],
      ),
    );
  }

  Widget _buildPromptTab(BuildContext context, ChatState chatState) {
    final scheme = Theme.of(context).colorScheme;
    final allConfigs = ref.watch(apiConfigsProvider);
    final imageConfigs =
        allConfigs.where((c) => c.isImage).toList(growable: false);
    final chatConfigs = allConfigs
        .where((c) => c.kind == ApiConfig.kindChat)
        .toList(growable: false);
    final imageConfig = _resolveImageConfig(imageConfigs);
    final textConfig = _resolveTextConfig(chatConfigs);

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
              '仅对「${chatState.card?.name ?? ''}」生效',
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
        // 描述模型：只列对话模型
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
                        ? '描述模型：未配置（先到「设置 → API 配置」添加对话模型）'
                        : '描述模型：${textConfig.name.isEmpty ? textConfig.model : textConfig.name} · ${textConfig.model}',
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
        Row(
          children: <Widget>[
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _describing ? null : _describeScene,
                icon: _describing
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.auto_fix_high_rounded, size: 18),
                label: Text(_describing ? '正在描述…' : 'AI 描述当前画面'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(46),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _generating
                  ? OutlinedButton.icon(
                      onPressed: () =>
                          _generateCancel?.cancel('user_cancelled'),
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
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: 8, left: 2),
          child: Text(
            '「AI 描述当前画面」会调用上面选中的对话模型，用内置技能「${ImagePromptSkill.name}」'
            '把当前画面提炼成提示词；确认或修改后再点「生成图片」。',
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
                '还没有字块：点「AI 描述当前画面」或「存为字块」保存提示词',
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
      return const EmptyState(
        icon: Icons.photo_library_outlined,
        title: '这张角色卡的图库还是空的',
        description: '在「提示词字块」里写好描述并点「生成图片」，'
            '或在聊天里长按一条回复选「生成当前图片」。\n'
            '图库按角色卡隔离，不同卡的图片不会混在一起。',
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
