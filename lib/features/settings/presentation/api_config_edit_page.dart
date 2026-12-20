import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app_providers.dart';
import '../../../core/network/api_exception.dart';
import '../../../shared/widgets/app_widgets.dart';
import '../../imagegen/domain/image_models.dart';
import '../data/settings_repository.dart';
import '../domain/settings_models.dart';
import 'model_picker_sheet.dart';
import 'settings_page.dart';

class ApiConfigEditPage extends ConsumerStatefulWidget {
  const ApiConfigEditPage({
    super.key,
    this.configId,
    this.initialKind = ApiConfig.kindChat,
  });

  final String? configId;

  /// 新建时的用途：对话模型 / 生图模型 / 语音模型
  final String initialKind;

  @override
  ConsumerState<ApiConfigEditPage> createState() => _ApiConfigEditPageState();
}

class _ApiConfigEditPageState extends ConsumerState<ApiConfigEditPage> {
  final _name = TextEditingController();
  final _baseUrl = TextEditingController();
  final _model = TextEditingController();
  final _apiKey = TextEditingController();
  final _maxTokens = TextEditingController();
  final _ttsVoice = TextEditingController();

  ApiConfig? _existing;
  bool _isDefault = false;
  bool _stream = true;

  /// 思考强度：空串 = 跟随模型默认；'off' / 'low' / 'medium' / 'high'
  String _reasoningEffort = '';

  /// 用途：对话模型（chat）/ 生图模型（image）/ 语音模型（tts）
  String _kind = ApiConfig.kindChat;

  /// 生图模型的尺寸
  String _imageSize = ImageGenConfig.defaultSize;
  bool _obscure = true;
  bool _saving = false;
  bool _fetchingModels = false;

  bool get _isImage => _kind == ApiConfig.kindImage;
  bool get _isTts => _kind == ApiConfig.kindTts;

  @override
  void initState() {
    super.initState();
    _kind = widget.initialKind == ApiConfig.kindImage
        ? ApiConfig.kindImage
        : (widget.initialKind == ApiConfig.kindTts
            ? ApiConfig.kindTts
            : ApiConfig.kindChat);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _name.dispose();
    _baseUrl.dispose();
    _model.dispose();
    _apiKey.dispose();
    _maxTokens.dispose();
    _ttsVoice.dispose();
    super.dispose();
  }

  void _load() {
    final repo = ref.read(settingsRepositoryProvider);
    if (widget.configId != null) {
      final config = repo.apiConfig(widget.configId!);
      if (config != null) {
        _existing = config;
        _name.text = config.name;
        _baseUrl.text = config.baseUrl;
        _model.text = config.model;
        _maxTokens.text = config.maxTokens?.toString() ?? '';
        _isDefault = config.isDefault;
        _stream = config.stream;
        _reasoningEffort = config.reasoningEffort;
        _kind = config.isImage
            ? ApiConfig.kindImage
            : (config.isTts ? ApiConfig.kindTts : ApiConfig.kindChat);
        _imageSize = config.imageSize.trim().isEmpty
            ? ImageGenConfig.defaultSize
            : config.imageSize;
        _ttsVoice.text = config.ttsVoice;
        setState(() {});
        return;
      }
    }
    final template = repo.newApiConfigTemplate();
    _existing = template;
    // 新建时不预填 URL / 模型名：由用户自己填或从模型列表里选
    setState(() {});
  }

  SettingsRepository get _repo => ref.read(settingsRepositoryProvider);

  ApiConfig _buildConfig() {
    final base = _existing!;
    return base.copyWith(
      name: _name.text.trim(),
      baseUrl: _baseUrl.text.trim(),
      model: _model.text.trim(),
      maxTokens: int.tryParse(_maxTokens.text.trim()),
      isDefault: _kind == ApiConfig.kindChat ? _isDefault : false,
      stream: _stream,
      reasoningEffort: _reasoningEffort,
      kind: _kind,
      imageSize: _isImage ? _imageSize : '',
      ttsVoice: _isTts ? _ttsVoice.text.trim() : '',
    );
  }

  /// 填好 URL（和 Key）后拉一次模型列表，从里面选，避免手打模型名出错
  Future<void> _fetchModels() async {
    if (_baseUrl.text.trim().isEmpty) {
      showToast(context, '请先填写 Base URL');
      return;
    }
    setState(() => _fetchingModels = true);
    try {
      var key = _apiKey.text.trim();
      if (key.isEmpty && _existing != null) {
        key = await _repo.apiKey(_existing!);
      }
      final models =
          await ref.read(openAiClientProvider).fetchModels(_buildConfig(), key);
      if (!mounted) return;
      if (models.isEmpty) {
        showToast(context, '接口没有返回模型列表');
        return;
      }
      final picked = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (_) => ModelPickerSheet(models: models),
      );
      if (picked != null && mounted) {
        setState(() => _model.text = picked);
      }
    } on ApiException catch (e) {
      if (mounted) showToast(context, e.userMessage);
    } catch (e) {
      if (mounted) showToast(context, '获取模型列表失败：$e');
    } finally {
      if (mounted) setState(() => _fetchingModels = false);
    }
  }

  Future<void> _save() async {
    if (_baseUrl.text.trim().isEmpty) {
      showToast(context, '请填写 Base URL');
      return;
    }
    if (_model.text.trim().isEmpty) {
      showToast(context, '请填写模型名');
      return;
    }
    setState(() => _saving = true);
    try {
      final config = _buildConfig();
      final key = _apiKey.text.trim();
      final saved = await _repo.saveApiConfig(
        config,
        plainApiKey: key.isEmpty ? null : key,
      );
      if (_kind != ApiConfig.kindChat) {
        // 生图 / 语音模型不参与默认对话模型：如果之前它正好是默认配置，顺手清掉
        final settings = ref.read(appSettingsProvider);
        if (settings.defaultApiConfigId == saved.id) {
          ref.read(appSettingsProvider.notifier).setDefaultApiConfig(null);
        }
      } else if (_isDefault) {
        ref.read(appSettingsProvider.notifier).setDefaultApiConfig(saved.id);
      }
      ref.invalidate(apiConfigsProvider);
      if (!mounted) return;
      showToast(context, '已保存');
      Navigator.of(context).pop();
    } catch (e) {
      if (mounted) showToast(context, _friendlySaveError(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 把底层数据库异常翻译成用户能看懂的话（不再把 SQL 原文甩给用户）
  String _friendlySaveError(Object error) {
    final text = error.toString();
    if (text.contains('UNIQUE constraint failed: api_configs.is_default')) {
      return '同一时间只能有一个默认配置：请先取消原来那项的默认，'
          '或这次不勾选「设为默认配置」再保存。';
    }
    if (text.contains('UNIQUE constraint failed')) {
      return '和已有记录冲突了，请检查名称后重试。';
    }
    return '保存失败，请稍后重试。';
  }

  Future<void> _delete() async {
    final config = _existing;
    if (config == null || widget.configId == null) return;
    final ok = await showConfirmDialog(
      context,
      title: '删除 API 配置',
      message:
          '「${config.name.isEmpty ? config.model : config.name}」及其保存的 Key 都会被删除。',
      confirmText: '删除',
      danger: true,
    );
    if (!ok) return;
    await _repo.deleteApiConfig(config);
    if (config.isDefault) {
      ref.read(appSettingsProvider.notifier).setDefaultApiConfig(null);
    }
    ref.invalidate(apiConfigsProvider);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isNew = widget.configId == null;
    // 标题不按用途区分：对话模型与生图模型统一叫「API 配置」，
    // 用途只在页面顶部的分段按钮里体现。
    final title = isNew ? '添加 API 配置' : '编辑 API 配置';

    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        actions: [
          if (!isNew)
            IconButton(
              tooltip: '删除',
              onPressed: _delete,
              icon: Icon(Icons.delete_outline_rounded, color: scheme.error),
            ),
          TextButton(
            onPressed: _saving ? null : _save,
            child: const Text('保存'),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          _label('用途'),
          Align(
            alignment: Alignment.centerLeft,
            child: SegmentedButton<String>(
              // 三个用途并排：不带图标、字号收紧一点，窄屏上也不会挤爆
              style: const ButtonStyle(
                visualDensity: VisualDensity.compact,
                padding: WidgetStatePropertyAll(
                  EdgeInsets.symmetric(horizontal: 10),
                ),
              ),
              segments: const <ButtonSegment<String>>[
                ButtonSegment<String>(
                  value: ApiConfig.kindChat,
                  label: Text('对话模型', style: TextStyle(fontSize: 13)),
                ),
                ButtonSegment<String>(
                  value: ApiConfig.kindImage,
                  label: Text('生图模型', style: TextStyle(fontSize: 13)),
                ),
                ButtonSegment<String>(
                  value: ApiConfig.kindTts,
                  label: Text('语音模型', style: TextStyle(fontSize: 13)),
                ),
              ],
              selected: <String>{_kind},
              onSelectionChanged: (v) => setState(() => _kind = v.first),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6, left: 2),
            child: Text(
              _isImage
                  ? '生图模型供生图工作台使用：调用 Base URL 下的 /images/generations 接口。'
                  : _isTts
                      ? '语音模型供朗读使用：调用 Base URL 下的 /audio/speech 接口。'
                      : '对话模型供聊天使用；「设为默认配置」只对对话模型生效。',
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ),
          const SizedBox(height: 14),
          _label('名称'),
          TextField(
            controller: _name,
            decoration: const InputDecoration(
              hintText: '便于识别的名字，如「主力 GPT」',
            ),
          ),
          const SizedBox(height: 14),
          _label('Base URL'),
          TextField(
            controller: _baseUrl,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              hintText: 'https://api.openai.com/v1',
            ),
          ),
          const SizedBox(height: 14),
          _label('模型名'),
          TextField(
            controller: _model,
            decoration: InputDecoration(
              hintText: _isImage
                  ? 'gpt-image-1'
                  : _isTts
                      ? 'tts-1'
                      : 'gpt-4o-mini',
            ),
          ),
          const SizedBox(height: 14),
          _label('API Key'),
          TextField(
            controller: _apiKey,
            obscureText: _obscure,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(
              hintText: isNew ? 'sk-...（本地服务可不填）' : '留空表示不修改已保存的 Key',
              suffixIcon: IconButton(
                icon: Icon(
                  _obscure
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: 18,
                ),
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6, left: 2),
            child: Text(
              'Key 保存在系统 Keychain / Keystore，不写入数据库，也不会出现在日志里。',
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _fetchingModels ? null : _fetchModels,
            icon: _fetchingModels
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.playlist_add_check_rounded, size: 18),
            label: Text(_fetchingModels ? '获取中…' : '测试并获取模型列表'),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(46),
            ),
          ),
          if (_isTts) ...<Widget>[
            const SizedBox(height: 14),
            _label('音色（可选）'),
            TextField(
              controller: _ttsVoice,
              decoration: const InputDecoration(
                hintText: 'alloy / nova / shimmer（留空用服务端默认）',
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 2),
              child: Text(
                '常见音色：alloy / ash / echo / fable / onyx / nova / shimmer 等；'
                '实际可用音色与返回格式以服务端文档为准，朗读固定请求 mp3。',
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
            ),
          ] else if (_isImage) ...<Widget>[
            const SizedBox(height: 14),
            _label('尺寸'),
            InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: _pickImageSize,
              child: InputDecorator(
                decoration: const InputDecoration(
                  suffixIcon: Icon(Icons.expand_more_rounded, size: 20),
                  suffixIconConstraints:
                      BoxConstraints(minWidth: 36, minHeight: 36),
                ),
                child: Text(
                  _sizeLabel(_imageSize),
                  style: const TextStyle(fontSize: 14),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 2),
              child: Text(
                '调用 OpenAI 兼容的 /images/generations 接口，兼容 b64_json 与 url 两种返回；'
                '接本地 ComfyUI 桥接时选 auto 可保留工作流原生尺寸。',
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
            ),
          ] else ...<Widget>[
            const SizedBox(height: 14),
            _label('最大回复 tokens（可选）'),
            TextField(
              controller: _maxTokens,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(hintText: '留空由服务端决定'),
            ),
            const SizedBox(height: 14),
            _label('思考强度（可选）'),
            // 不用 DropdownButton：它的弹出菜单走透明主题，会和底下的文字叠在一起。
            // 改成与「测试并获取模型列表」后的模型选择窗同款的底部弹层（白底不透明）。
            InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: _pickReasoningEffort,
              child: InputDecorator(
                decoration: const InputDecoration(
                  suffixIcon: Icon(Icons.expand_more_rounded, size: 20),
                  suffixIconConstraints:
                      BoxConstraints(minWidth: 36, minHeight: 36),
                ),
                child: Text(
                  _reasoningLabel(_reasoningEffort),
                  style: const TextStyle(fontSize: 14),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 2),
              child: Text(
                '本字段仅确保将参数发送到对应服务端，是否生效及具体取值以服务端文档为准；'
                '若表现不符合预期，建议查阅服务端文档。',
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
            ),
            const SizedBox(height: 8),
            // 流式输出按模型单独设置：关掉后请求带 stream:false，等完整回复回来
            // 再一次性显示（部分中转 / 推理模型不认流式，或流式会被截断时用）。
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('流式输出', style: TextStyle(fontSize: 14)),
              subtitle: const Text(
                '开启：边生成边逐字显示；关闭：等完整回复后一次性显示',
                style: TextStyle(fontSize: 11.5),
              ),
              value: _stream,
              onChanged: (v) => setState(() => _stream = v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('设为默认配置', style: TextStyle(fontSize: 14)),
              subtitle: const Text(
                '新对话默认使用该配置',
                style: TextStyle(fontSize: 11.5),
              ),
              value: _isDefault,
              onChanged: (v) => setState(() => _isDefault = v),
            ),
          ],
        ],
      ),
    );
  }

  static String _sizeLabel(String value) {
    for (final entry in ImageGenConfig.sizes) {
      if (entry.key == value) return entry.value;
    }
    return value;
  }

  /// 尺寸选择窗：与模型选择窗同款底部弹层（showDragHandle + 不透明白底）
  Future<void> _pickImageSize() async {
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
                    '生图尺寸',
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
                    '不同模型支持的尺寸不同，不支持时服务端会报错',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const Divider(height: 1),
                for (final option in ImageGenConfig.sizes)
                  ListTile(
                    dense: true,
                    title: Text(
                      option.value,
                      style: const TextStyle(fontSize: 13.5),
                    ),
                    trailing: option.key == _imageSize
                        ? Icon(
                            Icons.check_rounded,
                            size: 18,
                            color: scheme.primary,
                          )
                        : null,
                    onTap: () => Navigator.of(sheetContext).pop(option.key),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (picked != null && mounted) {
      setState(() => _imageSize = picked);
    }
  }

  static String _reasoningLabel(String value) {
    switch (value) {
      case 'off':
        return '关闭思考（最低消耗）';
      case 'low':
        return '低';
      case 'medium':
        return '中';
      case 'high':
        return '高';
      default:
        return '跟随模型默认（不发送参数）';
    }
  }

  /// 思考强度选择窗：与 ModelPickerSheet 同款底部弹层（showDragHandle +
  /// 主题里的不透明白底），选中项打勾。
  Future<void> _pickReasoningEffort() async {
    const options = <MapEntry<String, String>>[
      MapEntry('', '跟随模型默认（不发送参数）'),
      MapEntry('off', '关闭思考（最低消耗）'),
      MapEntry('low', '低'),
      MapEntry('medium', '中'),
      MapEntry('high', '高'),
    ];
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
                    '思考强度',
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
                    '仅对当前 API 配置生效，保存后写入该配置',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const Divider(height: 1),
                for (final option in options)
                  ListTile(
                    dense: true,
                    title: Text(
                      option.value,
                      style: const TextStyle(fontSize: 13.5),
                    ),
                    trailing: option.key == _reasoningEffort
                        ? Icon(
                            Icons.check_rounded,
                            size: 18,
                            color: scheme.primary,
                          )
                        : null,
                    onTap: () => Navigator.of(sheetContext).pop(option.key),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (picked != null && mounted) {
      setState(() => _reasoningEffort = picked);
    }
  }

  Widget _label(String text) => Padding(
        padding: const EdgeInsets.only(left: 2, bottom: 6),
        child: Text(
          text,
          style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
        ),
      );
}
