import 'dart:async';

import 'package:flutter/material.dart';

/// 按时间延迟显示消息：`revealAtMs` 在未来时先隐藏，到点后淡入出现。
///
/// 「连发多条」的每个气泡都是独立消息，第 2 条起的时间戳按 2.5 秒递增；
/// 聊天页用它包住每条消息，于是同一轮回复的气泡会逐条、有间隔地出现。
/// 历史消息（时间戳在过去）立即显示；App 重启后也已过期，不会再延迟。
class DelayedReveal extends StatefulWidget {
  const DelayedReveal({
    super.key,
    required this.revealAtMs,
    required this.child,
  });

  /// 显示时刻（毫秒时间戳）
  final int revealAtMs;
  final Widget child;

  @override
  State<DelayedReveal> createState() => _DelayedRevealState();
}

class _DelayedRevealState extends State<DelayedReveal> {
  Timer? _timer;
  bool _visible = true;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(covariant DelayedReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revealAtMs != widget.revealAtMs) {
      _schedule();
    }
  }

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    final delayMs =
        widget.revealAtMs - DateTime.now().millisecondsSinceEpoch;
    if (delayMs <= 0) {
      _visible = true;
      return;
    }
    _visible = false;
    _timer = Timer(Duration(milliseconds: delayMs), () {
      _timer = null;
      if (mounted) setState(() => _visible = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: 1),
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOut,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(
          offset: Offset(0, 8 * (1 - t)),
          child: child,
        ),
      ),
      child: widget.child,
    );
  }
}
