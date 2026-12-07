import 'package:flutter/material.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
import 'package:fwfh_svg/fwfh_svg.dart';
import 'package:fwfh_url_launcher/fwfh_url_launcher.dart';
import 'package:html/dom.dart' as dom;

import '../prompt/user_name.dart';
import '../theme/fonts.dart';
import '../utils/markdown.dart';
import 'html_document.dart';
import 'media_player.dart';
import 'web_block.dart';

/// 聊天气泡正文：自动识别 HTML 并渲染，其余部分继续走 Markdown。
///
/// 为什么不是「整条消息丢给 HtmlWidget」：
/// 角色卡开场白常常是「两段中文叙述 + 一个 HTML 状态面板」。整条当 HTML，
/// Markdown 语法会变成字面量；整条当 Markdown，面板会变成一堆尖括号源码。
/// 这里按块切开，各走各的渲染器。
///
/// 为什么不是「整条消息都当 Markdown」：
/// 这就是现状——`<div style="...">` 原样显示。Markdown 渲染器不认识标签，
/// 也没有样式系统，卡片再精致也只剩源码。
///
/// 需要放在**宽度有限**的父级里（气泡由 `ConstrainedBox` 提供宽度）；
/// 放在无限宽的行/列里会触发布局断言。
class HtmlMessageBody extends StatelessWidget {
  const HtmlMessageBody(
    this.source, {
    super.key,
    this.busy = false,
    this.style,
    this.userName = '',
  });

  final String source;

  /// 主角姓名：正文里的 `{{user}}` 与独立的 `user` 会替换成它。
  final String userName;

  /// 流式输出中。此时只显示纯文本，输出完成后再整块渲染。
  final bool busy;

  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    final base = style ??
        DefaultTextStyle.of(context).style.copyWith(fontSize: 15, height: 1.6);
    final effective = base.color == null
        ? base.copyWith(color: DefaultTextStyle.of(context).style.color)
        : base;

    if (busy) {
      // 半截 HTML 每来一个字就重排一次，长卡片会明显卡顿，也没有可读性。
      return MarkdownText(
        applyUserNameToMarkdown(stripHtmlTags(source), userName),
        style: effective,
      );
    }

    final prepared = HtmlMessagePreparer.prepare(
      source,
      brightness: brightness,
      color: effective.color ?? Colors.black,
      fontSize: effective.fontSize ?? 15,
    );

    if (!prepared.hasHtml) {
      return MarkdownText(
        applyUserNameToMarkdown(source, userName),
        style: effective,
      );
    }

    final children = <Widget>[];
    for (final segment in prepared.segments) {
      if (segment.isWeb) {
        // 带 <script> 的整页：交给 WebView，静态渲染会丢掉脚本。
        children.add(Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: WebHtmlBlock(html: segment.content),
        ));
      } else if (segment.isHtml) {
        children.add(Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: SizedBox(
            width: double.infinity,
            child: _HtmlBlock(
              html: applyUserNameToHtml(segment.content, userName),
              textStyle: effective,
            ),
          ),
        ));
      } else if (segment.content.trim().isNotEmpty) {
        children.add(MarkdownText(
          applyUserNameToMarkdown(segment.content, userName),
          style: effective,
        ));
      }
    }

    if (children.length == 1) return children.first;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }
}

class _HtmlBlock extends StatelessWidget {
  const _HtmlBlock({required this.html, required this.textStyle});

  final String html;
  final TextStyle textStyle;

  @override
  Widget build(BuildContext context) {
    return HtmlWidget(
      html,
      // 卡片里写的 font-family 在 Android 上基本不存在，预处理阶段已经丢掉，
      // 这里统一挂应用内置的霞鹜文楷，中文才不会掉到日文字形。
      textStyle: textStyle.copyWith(
        fontFamily: kCjkFamily,
        fontFamilyFallback: kCjkFallback,
      ),
      factoryBuilder: () => _CardWidgetFactory(),
      // 卡片里的 <视频>/<音频>/本地图片：预处理时打上了 data-media-* 标记，
      // 这里换成真正的播放器。
      customWidgetBuilder: (element) {
        final kind = _attribute(element, 'data-media-kind');
        if (kind == null) return null;
        return HtmlMedia(
          src: _attribute(element, 'data-media-src') ?? '',
          kind: switch (kind) {
            'video' => MediaKind.video,
            'audio' => MediaKind.audio,
            _ => MediaKind.image,
          },
        );
      },
      // 同步构建：异步构建会先给一帧空白，滚动列表里看起来就是「闪一下」。
      // 预处理已经把 CSS 内联掉了，这里的解析量只有卡片本身。
      buildAsync: false,
    );
  }
}

/// attributes 的 key 可能是 String 也可能是 AttributeName，统一按名字取。
String? _attribute(dom.Element element, String name) {
  final direct = element.attributes[name];
  if (direct != null) return direct;
  for (final key in element.attributes.keys) {
    if (key.toString().toLowerCase() == name) {
      return element.attributes[key];
    }
  }
  return null;
}

/// 卡片专用工厂：SVG 走 flutter_svg、链接交给系统浏览器，
/// 其余（含 `<img>`）用 core 的默认实现（NetworkImage + Flutter 内存缓存）。
///
/// 注意：HtmlWidget 每次 build 都会 new 一个工厂（内部有 per-widget 状态），
/// 所以这里不能写成单例。
class _CardWidgetFactory extends WidgetFactory
    with SvgFactory, UrlLauncherFactory {}
