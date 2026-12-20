import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app_providers.dart';
import '../../../core/network/api_exception.dart';
import '../../../core/prompt/response_auditor.dart';
import '../../../core/theme/glass_theme.dart';
import '../../../core/utils/time_utils.dart';
import '../../../shared/glass_route.dart';
import '../../../shared/widgets/app_widgets.dart';
import '../data/chat_export_service.dart';
import '../domain/chat_models.dart';
import '../domain/session_tag.dart';
import 'controllers/chat_controller.dart';
import 'widgets/chat_input_bar.dart';
import 'widgets/message_bubble.dart';
import 'widgets/session_tag_picker.dart';
import 'widgets/model_picker_sheet.dart';
import 'widgets/status_panel.dart';
import '../../characters/domain/character_card.dart';
import '../../characters/presentation/card_generation_sheet.dart';
import '../../imagegen/presentation/image_workbench_page.dart';
import '../../settings/domain/settings_models.dart';
import '../../settings/presentation/api_config_edit_page.dart';
import '../../tts/data/tts_service.dart';

class ChatPage extends ConsumerStatefulWidget {
  const ChatPage({super.key, required this.cardId});

  final String cardId;

  @override
  ConsumerState<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends ConsumerState<ChatPage> {
  final _inputController = TextEditingController();
  final _focusNode = FocusNode();
  final _scrollController = ScrollController();
  int _lastMessageCount = 0;

  /// 返回拦截去重：收键盘的短暂延迟期间连按返回不会重入
  bool _popping = false;

  /// 参数提示只在本页生命周期内弹一次
  bool _paramNoticeShown = false;

  /// 状态栏面板的 key：点消息区任意位置时用它把面板收起来
  final GlobalKey<StatusPanelState> _statusKey = GlobalKey<StatusPanelState>();

  @override
  void dispose() {
    _inputController.dispose();
    _focusNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToBottom({bool animate = true}) {
    if (!_scrollController.hasClients) return;
    if (animate) {
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    } else {
      _scrollController.jumpTo(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = chatControllerProvider(widget.cardId);
    final state = ref.watch(provider);
    final controller = ref.read(provider.notifier);

    _maybeShowParamNotice(state);

    // 新消息到达时贴底（列表为 reverse，offset 0 即底部）
    ref.listen<ChatState>(provider, (previous, next) {
      if (next.messages.length > _lastMessageCount) {
        _lastMessageCount = next.messages.length;
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
      }
    });
    _lastMessageCount = state.messages.length;

    final card = state.card;
    if (card == null) {
      return Scaffold(
        appBar: AppBar(),
        body: EmptyState(
          icon: Icons.error_outline_rounded,
          title: state.error ?? '角色卡不存在',
          description: '它可能已被删除，返回角色卡仓库看看。',
        ),
      );
    }

    final avatarFile = ref.watch(avatarStorageProvider).file(card.avatarPath);

    return PopScope(
      // 拦截返回（AppBar 返回键与系统返回键都走 maybePop）。
      // 「键盘已下沉但焦点还在输入框」时直接 pop：退场过程中的焦点移交
      // 会把输入法重新唤出、盖在主页上——在上个版本里是 pop 完才补 unfocus，
      // 时机太晚。现在先收起 IME 并释放焦点，确认生效后再真正离开。
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop || _popping) return;
        _popping = true;
        final navigator = Navigator.of(context);
        try {
          // 1) 释放输入焦点：关闭 TextInputConnection，之后不会再有 show 请求
          FocusManager.instance.primaryFocus?.unfocus();
          // 2) 平台通道强制收起 IME 窗口——无论焦点/连接处于什么状态都能收
          await SystemChannels.textInput.invokeMethod('TextInput.hide');
          // 3) 留出消息生效时间，避免退场动画中途 IME 又被唤起
          await Future<void>.delayed(const Duration(milliseconds: 60));
        } finally {
          _popping = false;
        }
        if (mounted) navigator.pop();
      },
      child: Scaffold(
        appBar: AppBar(
          titleSpacing: 0,
          title: InkWell(
            onTap: () {
              // 打开任何弹窗前先释放输入焦点，防止弹窗关闭时焦点还原唤出输入法
              parkKeyboard(context);
              _showSessions(context, state, controller);
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  CharacterAvatar(file: avatarFile, name: card.name, size: 34),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          card.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          '${state.session?.messageCount ?? 0} 条消息'
                          '${controller.contextUsageHint.isEmpty ? '' : ' · ${controller.contextUsageHint}'}',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w400,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Icon(Icons.unfold_more_rounded, size: 16),
                  const SizedBox(width: 6),
                ],
              ),
            ),
          ),
          actions: [
            // 在菜单**打开前**就释放输入焦点：菜单路由会抢走焦点，关闭时把焦点
            // 还原给输入框——那正是「点空白处关弹窗却唤出输入法」的根源。
            // onTapDown 在指针按下的瞬间触发，早于菜单打开。
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (_) => parkKeyboard(context),
              child: PopupMenuButton<String>(
                icon: const Icon(Icons.more_vert_rounded),
                onCanceled: () => parkKeyboard(context),
                onSelected: (value) => _onMenuAction(value, state, controller),
                itemBuilder: (context) => const [
                  PopupMenuItem(value: 'new', child: Text('新建会话')),
                  PopupMenuItem(value: 'greeting', child: Text('切换开场白')),
                  PopupMenuItem(value: 'params', child: Text('生成参数')),
                  PopupMenuItem(value: 'reasoning', child: Text('查看思考过程')),
                  PopupMenuItem(value: 'imagegen', child: Text('生图工作台')),
                  PopupMenuItem(value: 'tts', child: Text('朗读短句')),
                  PopupMenuItem(value: 'export', child: Text('导出聊天记录')),
                  PopupMenuItem(value: 'clear', child: Text('清空当前对话')),
                  PopupMenuItem(value: 'delete', child: Text('删除当前会话')),
                ],
              ),
            ),
          ],
        ),
        body: Stack(
          children: <Widget>[
            // 有封面的卡：用封面极度模糊后做背景（iris music 那种氛围感）
            if (avatarFile != null)
              Positioned.fill(child: _CoverBackdrop(file: avatarFile)),
            Column(
              children: [
                Expanded(
                  child: GestureDetector(
                    // 点消息区任意位置收起状态面板。
                    // 输入框与顶部标题栏不在这个子树里，天然被排除。
                    behavior: HitTestBehavior.translucent,
                    onTap: _collapseStatusPanel,
                    child: state.messages.isEmpty
                        ? const EmptyState(
                            icon: Icons.chat_bubble_outline_rounded,
                            title: '还没有对话',
                            description: '在下方输入框说点什么，开始这段角色扮演。',
                          )
                        : state.messages.length == 1 &&
                                !state.messages.first.isUser
                            // 只有开场白时贴顶显示。
                            // reverse 列表在内容不足一屏时会贴底排列，表现为开场白挤在
                            // 输入框上方；这里单独渲染成顶部的普通滚动内容，符合「开场白
                            // 在聊天区顶部」的预期。开始对话（≥2 条）后回到正常反向列表，
                            // 开场白自然成为最上面那条。用户首条发言仍走正常贴底逻辑。
                            ? SingleChildScrollView(
                                padding:
                                    const EdgeInsets.only(top: 8, bottom: 8),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: <Widget>[
                                    MessageBubble(
                                      message: state.messages.first,
                                      card: card,
                                      cardAvatar: avatarFile,
                                      userName: ref
                                          .watch(appSettingsProvider)
                                          .userName,
                                      onTapAudit: () =>
                                          _showAudit(state.messages.first),
                                      onLongPress: () => _showMessageActions(
                                        context,
                                        state.messages.first,
                                        state,
                                        controller,
                                      ),
                                    ),
                                  ],
                                ),
                              )
                            : ListView.builder(
                                controller: _scrollController,
                                reverse: true,
                                padding:
                                    const EdgeInsets.only(top: 8, bottom: 8),
                                itemCount: state.messages.length + 1,
                                itemBuilder: (context, index) {
                                  if (index == state.messages.length) {
                                    return _buildTopLoader(state, controller);
                                  }
                                  final message = state.messages[
                                      state.messages.length - 1 - index];
                                  return MessageBubble(
                                    message: message,
                                    card: card,
                                    cardAvatar: avatarFile,
                                    userName:
                                        ref.watch(appSettingsProvider).userName,
                                    onTapAudit: () => _showAudit(message),
                                    onLongPress: () => _showMessageActions(
                                      context,
                                      message,
                                      state,
                                      controller,
                                    ),
                                  );
                                },
                              ),
                  ),
                ),
                if (state.error != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                    child: GlassSurface(
                      radius: 14,
                      blur: 14,
                      lift: 0.5,
                      tint: const Color(0xFFD9636B).withOpacity(0.10),
                      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
                      child: Row(
                        children: <Widget>[
                          const Icon(Icons.info_outline_rounded,
                              size: 15, color: Color(0xFFD9636B)),
                          const SizedBox(width: 8),
                          Expanded(
                            // 报错原文常是排查中转站问题的唯一线索（上游 message、
                            // 状态码、HTML 标题等），必须能选中或一键带走。
                            child: SelectableText(
                              state.error!,
                              style: TextStyle(
                                fontSize: 11.5,
                                height: 1.45,
                                color: GlassPalette.inkOf(
                                  Theme.of(context).brightness,
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.copy_rounded, size: 15),
                            visualDensity: VisualDensity.compact,
                            tooltip: '复制报错',
                            onPressed: () async {
                              await Clipboard.setData(
                                ClipboardData(text: state.error!),
                              );
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('报错信息已复制'),
                                  duration: Duration(seconds: 1),
                                ),
                              );
                            },
                          ),
                          IconButton(
                            icon: const Icon(Icons.close_rounded, size: 16),
                            visualDensity: VisualDensity.compact,
                            tooltip: '关闭',
                            onPressed: controller.clearError,
                          ),
                        ],
                      ),
                    ),
                  ),
                // 只要卡片开了状态栏就渲染面板。
                //
                // 以前这里还要求 statusState 非空，于是下面几种情况整块面板直接消失，
                // 看起来就是「状态栏时不时不见」：
                //   · 作者只写了状态栏模板、没写初始状态（种子为空）
                //   · 老会话的 status_state 是 '{}'，且卡片的初始状态/模板都空
                //   · 本次回复没有可解析的状态块，状态一直没被写进去
                // 没数据时面板自己会给占位（模板骨架 / 未设定），不会误导成「已关闭」。
                if (card.statusEnabled)
                  StatusPanel(
                    key: _statusKey,
                    status:
                        state.session?.statusState ?? const <String, dynamic>{},
                    template: card.statusTemplate,
                  ),
                ChatInputBar(
                  controller: _inputController,
                  focusNode: _focusNode,
                  isStreaming: state.isStreaming,
                  modelLabel: controller.resolveApiConfig()?.model ?? '未配置',
                  onTapModel: () =>
                      showModelPickerSheet(context, ref, controller),
                  onStop: controller.stop,
                  onSend: () async {
                    final text = _inputController.text;
                    if (text.trim().isEmpty) return;
                    _inputController.clear();
                    await controller.send(text);
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopLoader(ChatState state, ChatController controller) {
    if (!state.hasMoreHistory) {
      return const SizedBox(height: 12);
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: TextButton(
          onPressed: controller.loadMoreHistory,
          child: const Text('加载更早的消息'),
        ),
      ),
    );
  }

  /// 导出当前会话（只这一个，不含角色卡定义）。
  /// Markdown 给人看，JSON 给机器看。
  Future<void> _showExportSheet(ChatState state) async {
    final card = state.card;
    final session = state.session;
    if (card == null || session == null) return;
    if (state.messages.isEmpty) {
      showToast(context, '当前会话还没有消息，没有可导出的内容');
      return;
    }

    var includeReasoning = false;
    final brightness = Theme.of(context).brightness;
    final faint = GlassPalette.inkFaintOf(brightness);
    // 列表只装「当前选中的那条分支」，而 messageCount 统计的是全部行。
    // 重 roll 过的会话两者会对不上，这里说清楚略过了多少，免得用户以为漏导。
    final visible = state.messages.length;
    final skipped =
        session.messageCount > visible ? session.messageCount - visible : 0;

    final format = await showModalBottomSheet<ChatExportFormat>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheetState) => SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 2),
                child: Text(
                  '导出聊天记录',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: GlassPalette.inkOf(brightness),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text(
                  '只导出当前会话 · $visible 条消息'
                  '${skipped > 0 ? '，已略过 $skipped 条未选中的备选' : ''}',
                  style: TextStyle(fontSize: 11.5, color: faint),
                ),
              ),
              CheckboxListTile(
                value: includeReasoning,
                onChanged: (v) =>
                    setSheetState(() => includeReasoning = v ?? false),
                controlAffinity: ListTileControlAffinity.leading,
                dense: true,
                title: const Text('包含思考过程', style: TextStyle(fontSize: 13)),
                subtitle: Text(
                  '模型没返回思考时该项无内容；勾选后文件会明显变大',
                  style: TextStyle(fontSize: 11, color: faint),
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.description_outlined, size: 20),
                title:
                    const Text('导出为 Markdown', style: TextStyle(fontSize: 14)),
                subtitle: Text(
                  '可读文本，按时间排列，适合存档或分享',
                  style: TextStyle(fontSize: 11.5, color: faint),
                ),
                onTap: () =>
                    Navigator.of(sheetContext).pop(ChatExportFormat.markdown),
              ),
              ListTile(
                leading: const Icon(Icons.data_object_rounded, size: 20),
                title: const Text('导出为 JSON', style: TextStyle(fontSize: 14)),
                subtitle: Text(
                  '完整字段：角色、模型、时间戳、状态、token',
                  style: TextStyle(fontSize: 11.5, color: faint),
                ),
                onTap: () =>
                    Navigator.of(sheetContext).pop(ChatExportFormat.json),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );

    if (format == null || !mounted) return;
    await exportSession(
      context,
      card: card,
      session: session,
      messages: state.messages,
      format: format,
      includeReasoning: includeReasoning,
    );
  }

  /// 本地审校详情。只展示「能用规则判出来」的问题，
  /// 每条都带命中的原文，避免用户只看到一句结论。
  Future<void> _showAudit(ChatMessage message) async {
    final report = message.audit;
    if (report == null || report.issues.isEmpty) return;
    final issues = report.sorted;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        final brightness = Theme.of(sheetContext).brightness;
        final scheme = Theme.of(sheetContext).colorScheme;
        final faint = GlassPalette.inkFaintOf(brightness);
        final soft = GlassPalette.inkSoftOf(brightness);

        Color colorOf(AuditSeverity s) => switch (s) {
              AuditSeverity.error => scheme.error,
              AuditSeverity.warn => brightness == Brightness.dark
                  ? const Color(0xFFEF9F27)
                  : const Color(0xFFBA7517),
              AuditSeverity.info => faint,
            };

        return FractionallySizedBox(
          heightFactor: 0.72,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Row(
                  children: <Widget>[
                    Text(
                      '审校结果',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: GlassPalette.inkOf(brightness),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${report.issues.length} 项',
                        style: TextStyle(fontSize: 11.5, color: faint),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  itemCount: issues.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 10),
                  itemBuilder: (context, index) {
                    final issue = issues[index];
                    final color = colorOf(issue.severity);
                    return Container(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                      decoration: BoxDecoration(
                        color: color.withOpacity(0.07),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: color.withOpacity(0.28)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: color.withOpacity(0.16),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  issue.severity.label,
                                  style: TextStyle(fontSize: 9.5, color: color),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  issue.type.label,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: GlassPalette.inkOf(brightness),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Text(
                            issue.detail,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.6,
                              color: soft,
                            ),
                          ),
                          if ((issue.evidence ?? '').isNotEmpty) ...<Widget>[
                            const SizedBox(height: 8),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                              decoration: BoxDecoration(
                                color: color.withOpacity(0.08),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                issue.evidence!,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  height: 1.5,
                                  color: soft,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
                child: Text(
                  '审校只检查能用规则判断的东西：状态块、记忆体、人称、重复、拒绝。'
                  '不评价文笔和尺度，也不消耗 token。',
                  style: TextStyle(fontSize: 11, height: 1.5, color: faint),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// 「查看思考过程」：把最近一条带 reasoning 的回复的思考过程展示出来。
  ///
  /// 只读、不参与任何提示词；模型不返回 reasoning 时给一句明确提示，
  /// 而不是弹一个空面板。
  Future<void> _showReasoning(ChatState state) async {
    ChatMessage? target;
    for (final m in state.messages.reversed) {
      if (m.role == ChatRole.assistant && m.reasoning.trim().isNotEmpty) {
        target = m;
        break;
      }
    }
    if (target == null) {
      showToast(context, '当前会话没有可查看的思考内容：这个模型可能不返回 reasoning');
      return;
    }

    final reasoning = target.reasoning.trim();
    final preview = target.content.replaceAll(RegExp(r'\s+'), ' ').trim();
    final model = target.model;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        final brightness = Theme.of(sheetContext).brightness;
        final faint = GlassPalette.inkFaintOf(brightness);
        final soft = GlassPalette.inkSoftOf(brightness);
        return FractionallySizedBox(
          heightFactor: 0.78,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Row(
                  children: <Widget>[
                    Text(
                      '思考过程',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: GlassPalette.inkOf(brightness),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${reasoning.runes.length} 字'
                        '${model == null || model.isEmpty ? '' : ' · $model'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: faint),
                      ),
                    ),
                  ],
                ),
              ),
              if (preview.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                  child: Text(
                    '对应回复：$preview',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, height: 1.5, color: soft),
                  ),
                ),
              const Divider(height: 1),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
                  child: SelectableText(
                    reasoning,
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.75,
                      color: soft,
                    ),
                  ),
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
                child: Text(
                  '思考内容不会进入上下文，只在这里查看。',
                  style: TextStyle(fontSize: 11, color: faint),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _onMenuAction(
    String value,
    ChatState state,
    ChatController controller,
  ) async {
    switch (value) {
      case 'new':
        controller.newSession();
        break;
      case 'greeting':
        await _showGreetings(state, controller);
        break;
      case 'params':
        await _showGenerationParams(state);
        break;
      case 'reasoning':
        await _showReasoning(state);
        break;
      case 'imagegen':
        parkKeyboard(context);
        await Navigator.of(context).push(
          glassPageRoute<void>(
            ImageWorkbenchPage(
              cardId: widget.cardId,
              sessionId: state.session?.id,
            ),
          ),
        );
        break;
      case 'tts':
        await _showQuickSpeak();
        break;
      case 'export':
        await _showExportSheet(state);
        break;
      case 'clear':
        final ok = await showConfirmDialog(
          context,
          title: '清空当前对话',
          message: '当前会话的所有消息会被删除（角色卡本身不受影响）。',
          confirmText: '清空',
          danger: true,
        );
        if (ok) controller.clearMessages();
        break;
      case 'delete':
        final session = state.session;
        if (session == null) return;
        final ok = await showConfirmDialog(
          context,
          title: '删除会话',
          message: '该会话的全部消息将被永久删除。',
          confirmText: '删除',
          danger: true,
        );
        if (ok) controller.deleteSession(session.id);
        break;
    }
  }

  Future<void> _showMessageActions(
    BuildContext context,
    ChatMessage message,
    ChatState state,
    ChatController controller,
  ) async {
    parkKeyboard(context);
    final isLastAssistant = message.role == ChatRole.assistant &&
        state.messages.isNotEmpty &&
        state.messages.last.id == message.id;
    final tts = ref.read(ttsServiceProvider);

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.copy_rounded),
              title: const Text('复制内容'),
              onTap: () async {
                Navigator.of(sheetContext).pop();
                await Clipboard.setData(ClipboardData(text: message.content));
                if (context.mounted) showToast(context, '已复制');
              },
            ),
            // 朗读这条内容：正在读它时变成「停止朗读」
            ListenableBuilder(
              listenable: Listenable.merge([tts.status, tts.currentKey]),
              builder: (context, _) {
                final active = tts.currentKey.value == message.id &&
                    tts.status.value != TtsPlaybackStatus.idle;
                final loading = active &&
                    tts.status.value == TtsPlaybackStatus.loading;
                return ListTile(
                  leading: Icon(
                    active
                        ? Icons.stop_circle_outlined
                        : Icons.volume_up_rounded,
                  ),
                  title: Text(
                    loading ? '取消朗读（生成中…）' : (active ? '停止朗读' : '朗读'),
                  ),
                  subtitle: const Text(
                    '用已保存的语音模型朗读这条内容',
                    style: TextStyle(fontSize: 11.5),
                  ),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    if (active) {
                      tts.stop();
                    } else {
                      _speak(message.content, key: message.id);
                    }
                  },
                );
              },
            ),
            if (message.isAssistant)
              ListTile(
                leading: const Icon(Icons.image_outlined),
                title: const Text('生成当前图片'),
                subtitle: const Text(
                  '用内置技能把这条回复的画面写成提示词',
                  style: TextStyle(fontSize: 11.5),
                ),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  _openImageWorkbenchForMessage(message, state);
                },
              ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: Text(message.isUser ? '编辑并重新生成' : '编辑内容'),
              onTap: () async {
                Navigator.of(sheetContext).pop();
                await _editMessage(message, controller);
              },
            ),
            if (isLastAssistant)
              ListTile(
                leading: const Icon(Icons.refresh_rounded),
                title: const Text('重新生成'),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  controller.regenerateLast();
                },
              ),
            ListTile(
              leading: Icon(
                Icons.delete_outline_rounded,
                color: Theme.of(context).colorScheme.error,
              ),
              title: Text(
                '删除这条消息',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              onTap: () {
                Navigator.of(sheetContext).pop();
                controller.deleteMessage(message);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  /// 朗读一段文本（消息内容 / 短句）。没配语音模型时给出提示。
  Future<void> _speak(String rawText, {String? key}) async {
    final tts = ref.read(ttsServiceProvider);
    final text = TtsService.prepareText(rawText);
    if (text.isEmpty) {
      showToast(context, '没有可朗读的内容');
      return;
    }
    if (ref.read(settingsRepositoryProvider).ttsApiConfigs().isEmpty) {
      showToast(context, '还没有语音模型：请先在「设置 → API 配置」添加一条用途为语音模型的配置');
      return;
    }
    final toggling = key != null &&
        tts.currentKey.value == key &&
        tts.status.value != TtsPlaybackStatus.idle;
    if (!toggling) showToast(context, '正在生成语音…');
    try {
      await tts.speak(text, key: key);
    } on ApiException catch (e) {
      if (mounted) showToast(context, e.userMessage);
    } catch (e) {
      if (mounted) showToast(context, '朗读失败：$e');
    }
  }

  /// 右上角菜单「朗读短句」：输入一段自定义文字，用已保存的语音模型朗读。
  Future<void> _showQuickSpeak() async {
    parkKeyboard(context);
    final configs = ref.read(settingsRepositoryProvider).ttsApiConfigs();
    final current = configs.isEmpty ? null : configs.first;
    final controller = TextEditingController();
    final text = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) {
        final scheme = Theme.of(sheetContext).colorScheme;
        return SafeArea(
          child: Padding(
            padding: EdgeInsets.only(
              left: 20,
              right: 20,
              bottom: MediaQuery.of(sheetContext).viewInsets.bottom + 16,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '朗读短句',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  current == null
                      ? '还没有语音模型：先到「设置 → API 配置」添加一条用途为语音模型的配置'
                      : '语音模型：${current.name.isEmpty ? current.model : current.name} · ${current.model}'
                          '${current.ttsVoice.trim().isEmpty ? '' : ' · ${current.ttsVoice.trim()}'}',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                if (current == null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.tonalIcon(
                      onPressed: () {
                        Navigator.of(sheetContext).pop();
                        Navigator.of(context).push(
                          glassPageRoute<void>(
                            const ApiConfigEditPage(
                              initialKind: ApiConfig.kindTts,
                            ),
                          ),
                        );
                      },
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: const Text('添加语音模型'),
                    ),
                  )
                else ...<Widget>[
                  TextField(
                    controller: controller,
                    autofocus: true,
                    minLines: 2,
                    maxLines: 5,
                    style: const TextStyle(fontSize: 14, height: 1.5),
                    decoration: const InputDecoration(
                      hintText: '输入要朗读的文字，例如一句台词或旁白',
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: () =>
                          Navigator.of(sheetContext).pop(controller.text),
                      icon: const Icon(Icons.volume_up_rounded, size: 18),
                      label: const Text('朗读'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
    // 弹层退场动画还在用这个 controller，延迟一点再释放
    Future<void>.delayed(const Duration(milliseconds: 400), controller.dispose);
    if (text != null && text.trim().isNotEmpty) {
      await _speak(text, key: 'quick:${text.hashCode}');
    }
  }

  /// 长按消息「生成当前图片」：带着这条消息进生图工作台，自动跑一次 AI 描述。
  Future<void> _openImageWorkbenchForMessage(
    ChatMessage message,
    ChatState state,
  ) async {
    parkKeyboard(context);
    await Navigator.of(context).push(
      glassPageRoute<void>(
        ImageWorkbenchPage(
          cardId: widget.cardId,
          sessionId: state.session?.id,
          focusMessageId: message.id,
          autoDescribe: true,
        ),
      ),
    );
  }

  Future<void> _editMessage(
      ChatMessage message, ChatController controller) async {
    parkKeyboard(context);
    final textController = TextEditingController(text: message.content);
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(message.isUser ? '编辑消息并重新生成' : '编辑消息'),
        content: SizedBox(
          width: double.maxFinite,
          child: TextField(
            controller: textController,
            maxLines: 10,
            minLines: 4,
            autofocus: true,
            style: const TextStyle(fontSize: 14, height: 1.5),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(textController.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (result == null || result.trim().isEmpty) return;
    if (message.isUser) {
      await controller.editAndResend(message, result);
    } else {
      controller.editMessage(message, result);
    }
  }

  Future<void> _showSessions(
    BuildContext context,
    ChatState state,
    ChatController controller,
  ) async {
    parkKeyboard(context);
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _SessionsSheet(state: state, controller: controller),
    );
  }

  Future<void> _showGreetings(
      ChatState state, ChatController controller) async {
    parkKeyboard(context);
    final card = state.card;
    if (card == null) return;
    final greetings = card.allGreetings;
    if (greetings.isEmpty) {
      showToast(context, '这张角色卡没有开场白');
      return;
    }

    final selected = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 420),
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: greetings.length,
            itemBuilder: (context, index) => ListTile(
              leading: Icon(
                index == state.session?.greetingSeq
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_unchecked_rounded,
                size: 20,
              ),
              title: Text(
                index == 0 ? '主开场白' : '备选开场白 $index',
                style: const TextStyle(fontSize: 14),
              ),
              subtitle: Text(
                greetings[index],
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, height: 1.4),
              ),
              onTap: () => Navigator.of(sheetContext).pop(index),
            ),
          ),
        ),
      ),
    );

    if (selected == null) return;
    if (selected == state.session?.greetingSeq) return;
    if (!mounted) return;
    final ok = await showConfirmDialog(
      context,
      title: '切换开场白',
      message: '切换会用新的开场白重置当前会话，已有消息将被删除。',
      confirmText: '切换',
      danger: true,
    );
    if (ok) controller.switchGreeting(selected);
  }

  /// 点消息区任意位置收起状态面板。
  /// 只有展开态才需要收；收起态调用是空操作。
  void _collapseStatusPanel() => _statusKey.currentState?.collapse();

  /// 进聊天时提示一次：生成参数已全量搬到角色卡菜单。
  ///
  /// 玩家在参数面板里勾选「已确认」后，这张卡不再提示；
  /// 取消勾选会恢复提示。同一页面生命周期内只弹一次，避免重建时反复弹。
  void _maybeShowParamNotice(ChatState state) {
    if (_paramNoticeShown) return;
    final card = state.card;
    if (card == null) return;
    _paramNoticeShown = true;
    final ack = ref.read(cardGenerationDaoProvider).isAcknowledged(card.id);
    if (ack) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _showParamNotice(card);
    });
  }

  Future<void> _showParamNotice(CharacterCard card) async {
    final open = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('生成参数已改为按角色卡设置', style: TextStyle(fontSize: 16)),
        content: const Text(
          '叙述视角、温度、上下文上限、单次回复上限，现在都在角色卡菜单里调整'
          '（在卡库长按封面即可打开「生成参数」）。\n\n'
          '这张卡还没有单独设置过，会沿用内置默认值。默认值不一定贴合它的写法，'
          '有可能让角色表现偏离预期。\n\n'
          '建议先打开「生成参数」核对一遍；确认合适后勾选面板底部的'
          '「已确认这些参数符合我的需求」，这张卡之后就不会再提示。',
          style: TextStyle(fontSize: 13, height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('稍后'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('去设置'),
          ),
        ],
      ),
    );
    if (open == true && mounted) {
      await showCardGenerationSheet(context, ref, card);
    }
  }

  /// 生成参数：改为按「这张卡」设置（原来改的是全局值，会波及所有卡）。
  /// 全局默认仍在设置页里调。
  Future<void> _showGenerationParams(ChatState state) async {
    final card = state.card;
    if (card == null) return;
    await showCardGenerationSheet(context, ref, card);
  }
}

/// 角色卡封面模糊背景
class _CoverBackdrop extends StatelessWidget {
  const _CoverBackdrop({required this.file});

  final File file;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        // 先降到 160px 再放大模糊：视觉一致，代价极低
        ImageFiltered(
          imageFilter: ImageFilter.blur(
            sigmaX: 70,
            sigmaY: 70,
            tileMode: TileMode.decal,
          ),
          child: Image.file(
            file,
            fit: BoxFit.cover,
            cacheWidth: 160,
            errorBuilder: (_, __, ___) => const SizedBox.shrink(),
          ),
        ),
        // 压一层浅色/深色蒙版，保证文字可读
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: isDark
                  ? <Color>[
                      Colors.black.withOpacity(0.42),
                      Colors.black.withOpacity(0.62),
                    ]
                  : <Color>[
                      Colors.white.withOpacity(0.34),
                      Colors.white.withOpacity(0.56),
                    ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 会话记录面板：普通态点选切换；管理态多选（全选/反选）、打标签、批量删除。
class _SessionsSheet extends ConsumerStatefulWidget {
  const _SessionsSheet({required this.state, required this.controller});

  final ChatState state;
  final ChatController controller;

  @override
  ConsumerState<_SessionsSheet> createState() => _SessionsSheetState();
}

class _SessionsSheetState extends ConsumerState<_SessionsSheet> {
  bool _managing = false;
  final Set<String> _selected = <String>{};

  /// 会话 id -> 标签。列表渲染用，改完标签后重读一次。
  Map<String, List<SessionTag>> _tags = const <String, List<SessionTag>>{};

  @override
  void initState() {
    super.initState();
    _reloadTags();
  }

  List<ChatSession> get _sessions => widget.state.sessions;

  void _reloadTags() {
    final ids = _sessions.map((s) => s.id).toList();
    final map = ref.read(sessionTagDaoProvider).bySessions(ids);
    if (!mounted) return;
    setState(() => _tags = map);
  }

  void _toggleManage() {
    setState(() {
      _managing = !_managing;
      _selected.clear();
    });
  }

  void _selectAll() {
    setState(() {
      _selected
        ..clear()
        ..addAll(_sessions.map((s) => s.id));
    });
  }

  void _invertSelection() {
    setState(() {
      final next = <String>{
        for (final s in _sessions)
          if (!_selected.contains(s.id)) s.id,
      };
      _selected
        ..clear()
        ..addAll(next);
    });
  }

  void _toggleOne(String id) {
    setState(() {
      if (_selected.contains(id)) {
        _selected.remove(id);
      } else {
        _selected.add(id);
      }
    });
  }

  Future<void> _deleteSelected() async {
    if (_selected.isEmpty) return;
    final ok = await showConfirmDialog(
      context,
      title: '删除会话',
      message: '选中的 ${_selected.length} 个会话及其全部消息将被永久删除。',
      confirmText: '删除',
      danger: true,
    );
    if (ok != true) return;
    final ids = _selected.toList();
    if (mounted) Navigator.of(context).pop();
    widget.controller.deleteSessions(ids);
  }

  Future<void> _tagSelected() async {
    if (_selected.isEmpty) return;
    final picked = await showSessionTagPicker(
      context,
      sessionCount: _selected.length,
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    ref.read(sessionTagDaoProvider).attachMany(_selected.toList(), picked);
    _reloadTags();
    if (mounted) {
      showToast(
        context,
        '已给 ${_selected.length} 个会话加上 ${picked.length} 个标签',
      );
    }
  }

  /// 标签胶囊。高度写死 16，和有/无标签的行保持同一行高。
  Widget _tagChip(SessionTag tag) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      height: 16,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: scheme.primary.withOpacity(0.10),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        tag.name,
        style: TextStyle(fontSize: 10, height: 1, color: scheme.primary),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final faint = GlassPalette.inkFaintOf(brightness);
    final sessions = _sessions;

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 8, 4),
            child: Row(
              children: <Widget>[
                Text(
                  '会话记录',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: GlassPalette.inkOf(brightness),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${sessions.length} 个',
                  style: TextStyle(fontSize: 11.5, color: faint),
                ),
                const Spacer(),
                TextButton(
                  onPressed: _toggleManage,
                  child: Text(_managing ? '完成' : '管理'),
                ),
              ],
            ),
          ),
          // 管理态：全选 / 反选 / 已选数量
          if (_managing)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 12, 4),
              child: Row(
                children: <Widget>[
                  TextButton(
                    onPressed: sessions.isEmpty ? null : _selectAll,
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    child: const Text('全选', style: TextStyle(fontSize: 13)),
                  ),
                  TextButton(
                    onPressed: sessions.isEmpty ? null : _invertSelection,
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    child: const Text('反选', style: TextStyle(fontSize: 13)),
                  ),
                  const Spacer(),
                  Text(
                    _selected.isEmpty ? '未选择' : '已选 ${_selected.length}',
                    style: TextStyle(fontSize: 11.5, color: faint),
                  ),
                ],
              ),
            ),
          if (!_managing) ...<Widget>[
            ListTile(
              leading: const Icon(Icons.add_comment_outlined),
              title: const Text('新建会话'),
              onTap: () {
                widget.controller.newSession();
                Navigator.of(context).pop();
              },
            ),
            const Divider(height: 1),
          ],
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 380),
            child: ListView(
              shrinkWrap: true,
              children: sessions.map((session) {
                final active = session.id == widget.state.session?.id;
                final checked = _selected.contains(session.id);
                final tags = _tags[session.id] ?? const <SessionTag>[];
                return ListTile(
                  leading: _managing
                      ? Checkbox(
                          value: checked,
                          onChanged: (_) => _toggleOne(session.id),
                        )
                      : Icon(
                          active
                              ? Icons.radio_button_checked_rounded
                              : Icons.radio_button_unchecked_rounded,
                          size: 20,
                          color: active ? scheme.primary : scheme.outline,
                        ),
                  title: Text(
                    session.title.isEmpty ? '未命名会话' : session.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 14),
                  ),
                  // 副标题固定一行：标签跟在日期后面。
                  // 高度写死，有没有标签的行一样高，列表不会忽高忽低。
                  subtitle: SizedBox(
                    height: 18,
                    child: Row(
                      children: <Widget>[
                        Text(
                          '${session.messageCount} 条 · '
                          '${session.lastMessageAt == null ? '尚无消息' : formatRelative(session.lastMessageAt!)}',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        if (tags.isNotEmpty) ...<Widget>[
                          const SizedBox(width: 8),
                          // 标签多了横向滚动，不换行、不撑高
                          Expanded(
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: <Widget>[
                                  for (final tag in tags)
                                    Padding(
                                      padding: const EdgeInsets.only(right: 4),
                                      child: _tagChip(tag),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  trailing: _managing
                      ? null
                      : IconButton(
                          icon: const Icon(
                            Icons.delete_outline_rounded,
                            size: 18,
                          ),
                          onPressed: () {
                            Navigator.of(context).pop();
                            widget.controller.deleteSession(session.id);
                          },
                        ),
                  onTap: _managing
                      ? () => _toggleOne(session.id)
                      : () {
                          Navigator.of(context).pop();
                          widget.controller.switchSession(session.id);
                        },
                );
              }).toList(),
            ),
          ),
          if (_managing)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _selected.isEmpty ? null : _tagSelected,
                      icon: const Icon(Icons.label_outline_rounded, size: 18),
                      label: const Text('打标签'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size.fromHeight(44),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _selected.isEmpty ? null : _deleteSelected,
                      icon: const Icon(Icons.delete_sweep_rounded, size: 18),
                      label: Text(
                        _selected.isEmpty
                            ? '删除所选'
                            : '删除所选（${_selected.length}）',
                      ),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(44),
                        backgroundColor: scheme.error,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}
