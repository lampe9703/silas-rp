import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'html_document.dart';

/// 带 `<script>` 的卡片内容：交给系统 WebView 跑真正的 JS。
///
/// 为什么需要它：`<视频>`、样式这些 fwfh 能画，但「点按钮换一张随机图」这种
/// 逻辑必须有 JS 引擎。这里的页面来自角色卡作者，属于「本地渲染一个网页」，
/// 所以直接开 `JavaScriptMode.unrestricted`，但把页面内的导航拦下来——
/// 外链一律交给系统浏览器，避免在气泡里跳走。
///
/// 高度靠注入的脚本回传 `scrollHeight`：WebView 本身没有「自适应内容高度」，
/// 不定高就是一块空白。
class WebHtmlBlock extends StatefulWidget {
  const WebHtmlBlock({super.key, required this.html});

  final String html;

  @override
  State<WebHtmlBlock> createState() => _WebHtmlBlockState();
}

class _WebHtmlBlockState extends State<WebHtmlBlock> {
  WebViewController? _controller;
  double _height = 240;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  Future<void> _initialize() async {
    try {
      final controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(const Color(0xFFFFFFFF))
        ..addJavaScriptChannel(
          'FlutterSize',
          onMessageReceived: (message) {
            final value = double.tryParse(message.message);
            if (value == null || !mounted) return;
            final next = value.clamp(60.0, 4000.0);
            if ((next - _height).abs() > 1) {
              setState(() => _height = next);
            }
          },
        )
        ..setNavigationDelegate(
          NavigationDelegate(
            onNavigationRequest: (request) {
              final url = request.url;
              final internal = url.startsWith('about:') ||
                  url.startsWith('data:') ||
                  url.startsWith('file:');
              if (internal) return NavigationDecision.navigate;
              // 页面里的链接不在气泡内跳转，交给系统浏览器
              _openExternally(url);
              return NavigationDecision.prevent;
            },
          ),
        );

      await controller.loadHtmlString(_prepare(widget.html));
      if (!mounted) return;
      setState(() => _controller = controller);
    } catch (_) {
      // 极少数 ROM 没有 WebView 内核：退回纯文本，别让气泡空着
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _openExternally(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      // 打不开就算了，不弹错误打断阅读
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.black.withOpacity(0.04),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          stripHtmlTags(widget.html),
          style: const TextStyle(fontSize: 13, height: 1.6),
        ),
      );
    }

    final controller = _controller;
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: SizedBox(
        width: double.infinity,
        height: _height,
        child: controller == null
            ? const ColoredBox(
                color: Color(0x0D000000),
                child: Center(
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              )
            : WebViewWidget(controller: controller),
      ),
    );
  }

  /// 补 viewport / 去默认边距，并注入「回传高度」的脚本。
  static String _prepare(String html) {
    const base = '<meta name="viewport" '
        'content="width=device-width, initial-scale=1.0, maximum-scale=1.0">'
        '<style>html, body { margin: 0; padding: 0; }</style>';

    const sizing = '''
<script>
(function () {
  function post() {
    try {
      var d = document.documentElement, b = document.body;
      var h = Math.max(d ? d.scrollHeight : 0, b ? b.scrollHeight : 0);
      if (h > 0) FlutterSize.postMessage(String(h));
    } catch (e) {}
  }
  document.addEventListener('DOMContentLoaded', post);
  window.addEventListener('load', post);
  window.addEventListener('load', function () {
    try {
      if (window.ResizeObserver && document.body) {
        new ResizeObserver(post).observe(document.body);
      }
    } catch (e) {}
  });
  // 兜底：图片/视频加载完高度会变，ResizeObserver 也有覆盖不到的情况
  setInterval(post, 800);
})();
</script>
''';

    var output = html;

    final head =
        RegExp(r'<head[^>]*>', caseSensitive: false).firstMatch(output);
    if (head != null) {
      output = output.replaceRange(head.end, head.end, base);
    } else {
      final htmlTag =
          RegExp(r'<html[^>]*>', caseSensitive: false).firstMatch(output);
      if (htmlTag != null) {
        output =
            output.replaceRange(htmlTag.end, htmlTag.end, '<head>$base</head>');
      } else {
        output = '$base$output';
      }
    }

    final bodyEnd = output.toLowerCase().lastIndexOf('</body>');
    if (bodyEnd >= 0) {
      return output.replaceRange(bodyEnd, bodyEnd, sizing);
    }
    return '$output$sizing';
  }
}
