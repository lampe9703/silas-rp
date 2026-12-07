import 'dart:collection';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import 'html_css.dart';

/// 消息里的一段内容：要么是 Markdown 文本，要么是一块 HTML。
///
/// 角色卡的开场白经常是「几句 Markdown 叙述 + 一个 HTML 面板」，
/// 整段当 HTML 渲染会把 Markdown 语法变成字面量，整段当 Markdown
/// 渲染又会把 HTML 标签当正文显示。所以先切段，再分别交给两个渲染器。
class HtmlMessageSegment {
  const HtmlMessageSegment.text(this.content)
      : isHtml = false,
        isWeb = false;
  const HtmlMessageSegment.html(this.content)
      : isHtml = true,
        isWeb = false;

  /// 带 `<script>` 的整页：交给 WebView，不做清洗和切段。
  const HtmlMessageSegment.web(this.content)
      : isHtml = true,
        isWeb = true;

  final String content;
  final bool isHtml;
  final bool isWeb;
}

/// 一条消息预处理后的结果。
class PreparedHtmlMessage {
  const PreparedHtmlMessage(this.segments);

  final List<HtmlMessageSegment> segments;

  bool get hasHtml => segments.any((segment) => segment.isHtml);
}

/// 预处理（切段 + 内联 CSS）并按内容缓存。
///
/// 聊天气泡在滚动、流式输出、切换主题时会被反复重建，HtmlWidget 本身
/// 不便宜，CSS 内联更不便宜。同一段文字 + 同一套配色只算一次。
class HtmlMessagePreparer {
  HtmlMessagePreparer._();

  static final LinkedHashMap<String, PreparedHtmlMessage> _cache =
      LinkedHashMap<String, PreparedHtmlMessage>();

  static const int _cacheLimit = 40;

  static PreparedHtmlMessage prepare(
    String source, {
    required Brightness brightness,
    required Color color,
    required double fontSize,
  }) {
    final key = '${brightness.name}|${color.value}|$fontSize|$source';
    final cached = _cache.remove(key);
    if (cached != null) {
      _cache[key] = cached; // 命中后挪到队尾，维持 LRU 顺序
      return cached;
    }

    final prepared = _prepare(
      source,
      brightness: brightness,
      color: color,
      fontSize: fontSize,
    );
    _cache[key] = prepared;
    if (_cache.length > _cacheLimit) {
      _cache.remove(_cache.keys.first);
    }
    return prepared;
  }

  static PreparedHtmlMessage _prepare(
    String source, {
    required Brightness brightness,
    required Color color,
    required double fontSize,
  }) {
    final chunks = _splitFences(source);

    // 第一遍：把散落在各处的 <style> 收拢成一张样式表。
    // 浏览器里样式本来就是全局的，卡片作者也默认如此
    // （样式写在前面、结构写在后面）。
    final css = StringBuffer();
    final cleaned = <_Chunk>[];
    for (final chunk in chunks) {
      // 带脚本的整页要原样交给 WebView：抽掉 <style> 会让页面走样。
      if (chunk.isCode || (!chunk.fromFence && _containsScript(chunk.text))) {
        cleaned.add(chunk);
        continue;
      }
      final extracted = _extractStyles(chunk.text);
      css.write(extracted.css);
      css.write('\n');
      cleaned.add(_Chunk(
        extracted.text,
        false,
        fromFence: chunk.fromFence,
      ));
    }

    final inliner = CssInliner(
      css.toString(),
      dark: brightness == Brightness.dark,
      extraCss: _defaultCss(
        color: color,
        brightness: brightness,
        fontSize: fontSize,
      ),
    );

    // 第二遍：切段 + 内联。
    final segments = <HtmlMessageSegment>[];
    for (final chunk in cleaned) {
      if (chunk.isCode) {
        segments.add(HtmlMessageSegment.text(chunk.asMarkdown));
        continue;
      }
      segments.addAll(_segment(
        _normalizeMediaTags(chunk.text),
        inliner,
        allowWeb: !chunk.fromFence,
      ));
    }

    // 去掉首尾空段，避免气泡顶部多出一条空白。
    while (segments.isNotEmpty &&
        !segments.first.isHtml &&
        segments.first.content.trim().isEmpty) {
      segments.removeAt(0);
    }
    while (segments.isNotEmpty &&
        !segments.last.isHtml &&
        segments.last.content.trim().isEmpty) {
      segments.removeLast();
    }

    return PreparedHtmlMessage(List<HtmlMessageSegment>.unmodifiable(segments));
  }

  // ── 分块：代码围栏里的内容不参与 HTML 解析 ────────────────────

  /// ```html 围栏会被当成 HTML 渲染，其余语言仍按代码块显示。
  ///
  /// 模型输出 HTML 时习惯加一层围栏，`\`\`\`html <div>…</div> \`\`\``；
  /// 如果按代码块渲染，用户看到的就是「源码」，正是要修的那个症状。
  static List<_Chunk> _splitFences(String source) {
    final lines = const LineSplitter().convert(source);
    final chunks = <_Chunk>[];
    final text = StringBuffer();
    final code = StringBuffer();
    var inFence = false;
    var language = '';

    void flushText() {
      if (text.isEmpty) return;
      chunks.add(_Chunk(text.toString(), false));
      text.clear();
    }

    void flushCode() {
      final body = code.toString();
      code.clear();
      final lang = language.toLowerCase();
      final asHtml = lang == 'html' ||
          lang == 'htm' ||
          lang == 'xhtml' ||
          // 没有语言标记但内容就是一张卡片：模型和角色卡作者经常这么写，
          // 按代码块显示的话，用户看到的就是源码。
          (lang.isEmpty && _looksLikeHtmlBlock(body));
      chunks.add(_Chunk(body, !asHtml, language: language, fromFence: true));
    }

    for (final line in lines) {
      final trimmed = line.trimLeft();
      final isFence = trimmed.startsWith('```') || trimmed.startsWith('~~~');

      if (isFence && !inFence) {
        flushText();
        inFence = true;
        language = trimmed.substring(3).trim();
        continue;
      }
      if (isFence && inFence) {
        flushCode();
        inFence = false;
        language = '';
        continue;
      }
      if (inFence) {
        code.writeln(line);
      } else {
        text.writeln(line);
      }
    }
    if (inFence) {
      flushCode();
    } else {
      flushText();
    }
    return chunks;
  }

  static bool _containsScript(String text) =>
      RegExp(r'<script\b', caseSensitive: false).hasMatch(text);

  /// 判断一段围栏内容是不是「一张卡片」，而不是示例代码。
  ///
  /// 条件收紧一点：必须是整段文档，或以块级标签开头且至少有一个闭合标签。
  /// 这样「下面是一个 div 的写法：`<div>`」这种半截示例仍然按代码显示。
  static bool _looksLikeHtmlBlock(String text) {
    final trimmed = text.trimLeft().toLowerCase();
    if (trimmed.isEmpty) return false;
    if (trimmed.startsWith('<!doctype') || trimmed.startsWith('<html')) {
      return true;
    }
    final startsWithBlockTag = RegExp(
      r'^<(div|section|main|article|aside|header|footer|nav|table|style|svg|p|ul|ol|h[1-6])\b',
    ).hasMatch(trimmed);
    if (!startsWithBlockTag) return false;
    return RegExp(r'</[a-z][\w-]*\s*>').hasMatch(trimmed);
  }

  // ── 媒体占位标签 ─────────────────────────────────────────────

  /// 卡片作者约定的媒体写法：`<视频>中文xxxx.mp4</视频>`、`<音频>…</音频>`、
  /// `<im g>…</im g>`。
  ///
  /// 这些标签名是中文（或带空格），HTML 解析器不认，会原样当正文吐出来——
  /// 也就是「只能看到源码」。这里在解析前换成真正的 HTML：统一打成
  /// `<div data-media-kind data-media-src>`，由 media_player.dart 里的
  /// 播放器接管（找不到文件时它自己退回标签样式）。
  static String _normalizeMediaTags(String html) {
    var output = html;

    for (final entry in _kMediaTags.entries) {
      final tag = RegExp.escape(entry.key);
      output = output.replaceAllMapped(
        RegExp(
          '<\\s*$tag\\s*>([\\s\\S]*?)<\\s*/\\s*$tag\\s*>',
          caseSensitive: false,
        ),
        (match) => _mediaChip(entry.value, match.group(1)!.trim()),
      );
    }

    // 落单的标签（模型写了一半）：去掉尖括号，别让它以源码形式露出来。
    for (final entry in _kMediaTags.entries) {
      output = output.replaceAll('<${entry.key}>', _mediaTitle(entry.value));
      output = output.replaceAll('</${entry.key}>', '');
    }

    // `<img>文件名</img>`：没有 src 的 img，内容其实写在标签里。
    output = output.replaceAllMapped(
      RegExp(r'<img\s*>([\s\S]*?)</img\s*>', caseSensitive: false),
      (match) => _mediaChip('image', match.group(1)!.trim()),
    );

    return output;
  }

  static String _mediaTitle(String kind) => switch (kind) {
        'video' => '视频',
        'audio' => '音频',
        _ => '图片',
      };

  /// 媒体节点：交给播放器；地址为空时才退化成纯标签。
  ///
  /// 里面塞一个零宽空格是必要的：fwfh 对「没有子节点」的元素会整个跳过，
  /// 自定义组件也就轮不到被调用。
  static String _mediaChip(String kind, String label, {String? href}) {
    final target = (href ?? label).trim();
    final isUrl =
        RegExp(r'^(https?:)?//', caseSensitive: false).hasMatch(target);

    // 网络图片交给 fwfh 自己渲染（带内存缓存），没必要走自定义组件。
    if (kind == 'image' && isUrl) {
      return '<img src="${_escapeHtml(target)}" alt="${_escapeHtml(label)}" '
          'style="max-width: 100%; border-radius: 10px; margin: 4px 0;">';
    }

    if (target.isEmpty) {
      const style = 'display: inline-block; padding: 3px 10px; margin: 2px 0; '
          'border-radius: 999px; background: rgba(37, 99, 235, 0.10); '
          'color: #2563EB; font-size: 13px;';
      return '<div style="$style">${_mediaTitle(kind)}</div>';
    }

    return '<div data-media-kind="$kind" '
        'data-media-src="${_escapeHtml(target)}">&#8203;</div>';
  }

  static String _escapeHtml(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');

  // ── 抽 <style> ───────────────────────────────────────────────

  static _StyleExtraction _extractStyles(String text) {
    final css = StringBuffer();
    var cleaned = text.replaceAllMapped(
      RegExp(r'<style\b[^>]*>([\s\S]*?)</style\s*>', caseSensitive: false),
      (match) {
        css.writeln(match.group(1));
        return '';
      },
    );

    // 模型流式输出到一半时 `<style>` 常常还没闭合。不处理的话，
    // 整段 CSS 会被当成正文显示在气泡里。
    final unclosed = cleaned.toLowerCase().indexOf('<style');
    if (unclosed >= 0) {
      css.writeln(cleaned.substring(unclosed));
      cleaned = cleaned.substring(0, unclosed);
    }

    return _StyleExtraction(cleaned, css.toString());
  }

  // ── 切段 ─────────────────────────────────────────────────────

  static List<HtmlMessageSegment> _segment(
    String text,
    CssInliner inliner, {
    bool allowWeb = true,
  }) {
    if (text.trim().isEmpty) return const <HtmlMessageSegment>[];

    // 有脚本就不做静态渲染：切段/清洗都会把 <script> 丢掉，
    // 而这类内容的价值恰恰在那段脚本（随机图、按钮、动态高度）。
    if (allowWeb && _containsScript(text)) {
      return <HtmlMessageSegment>[HtmlMessageSegment.web(text)];
    }

    final fragment = html_parser.parseFragment(text);
    // 先处理媒体标签：`<source>` 在清洗阶段会被丢掉，得赶在前面读 src。
    _normalizeMediaElements(fragment);
    _sanitize(fragment);
    _normalizeTags(fragment);

    final segments = <HtmlMessageSegment>[];
    final buffer = StringBuffer();
    final html = StringBuffer();
    var elementCount = 0;
    var htmlCount = 0;

    void flushText() {
      if (buffer.isEmpty) return;
      segments.add(HtmlMessageSegment.text(buffer.toString()));
      buffer.clear();
    }

    // 相邻的块级元素合成一个 HtmlWidget：一张卡片被切成十几个 HtmlWidget
    // 既慢又会让段间距多出一截，视觉上像被拆成了好几张卡。
    void flushHtml() {
      if (html.isEmpty) return;
      segments.add(HtmlMessageSegment.html(
        inliner.inlineFragment(html.toString(), rootStyles: htmlCount == 0),
      ));
      html.clear();
      htmlCount++;
    }

    for (final node in fragment.nodes) {
      if (node is dom.Text) {
        if (node.text.trim().isEmpty) {
          // 块与块之间的空白没有意义，只有纯文本段落里的才保留。
          if (html.isEmpty) buffer.write(node.text);
          continue;
        }
        flushHtml();
        buffer.write(node.text);
        continue;
      }
      if (node is! dom.Element) continue;

      elementCount++;
      if (_kBlockTags.contains(node.localName)) {
        flushText();
        html.write(node.outerHtml);
      } else {
        // 行内标签（<b>、<a>、<span>…）留在 Markdown 段落里，
        // 降级成等价的 Markdown 写法，免得正文里露出尖括号。
        final inline = _inlineToMarkdown(node);
        if (html.isNotEmpty) flushHtml();
        buffer.write(inline);
      }
    }
    flushText();
    flushHtml();

    // 一个标签都没有：原样交回 Markdown，避免 DOM 往返改动标点/实体。
    if (elementCount == 0 || segments.isEmpty) {
      return <HtmlMessageSegment>[HtmlMessageSegment.text(text)];
    }
    return segments;
  }

  static String _inlineToMarkdown(dom.Element element) {
    final inner = element.nodes.map(_nodeToText).join();
    switch (element.localName) {
      case 'br':
        return '\n';
      case 'b':
      case 'strong':
        return inner.trim().isEmpty ? inner : '**$inner**';
      case 'i':
      case 'em':
        return inner.trim().isEmpty ? inner : '*$inner*';
      case 's':
      case 'del':
      case 'strike':
        return inner.trim().isEmpty ? inner : '~~$inner~~';
      case 'code':
        return inner.contains('`') ? inner : '`$inner`';
      case 'a':
        final href = _attr(element, 'href');
        if (href == null || href.trim().isEmpty || inner.trim().isEmpty) {
          return inner;
        }
        return '[$inner]($href)';
      case 'img':
        final src = _attr(element, 'src');
        if (src == null || src.trim().isEmpty) return '';
        return '![${_attr(element, 'alt') ?? ''}]($src)';
      default:
        return inner;
    }
  }

  static String _nodeToText(dom.Node node) {
    if (node is dom.Text) return node.text;
    if (node is dom.Element) return _inlineToMarkdown(node);
    return '';
  }

  /// `<video>` / `<audio>` 在 fwfh 里没有渲染器，`<img>` 也读不了本地文件名。
  /// 统一换成「可点开的标签」：网址走系统播放器/浏览器，文件名只显示名字。
  static void _normalizeMediaElements(dom.Node node) {
    for (final child in node.nodes.toList(growable: false)) {
      if (child is! dom.Element) continue;
      final name = child.localName ?? '';

      if (name == 'video' || name == 'audio') {
        var source = _attr(child, 'src');
        if (source == null || source.trim().isEmpty) {
          for (final inner in child.children) {
            if (inner.localName == 'source') {
              source = _attr(inner, 'src');
              break;
            }
          }
        }
        final value = (source ?? '').trim();
        final chip = html_parser
            .parseFragment(_mediaChip(name, _fileName(value), href: value))
            .children
            .first;
        child.replaceWith(chip);
        continue;
      }

      if (name == 'img') {
        final src = (_attr(child, 'src') ?? '').trim();
        if (src.isEmpty) {
          child.remove();
          continue;
        }
        if (!_isLoadableSrc(src)) {
          final chip = html_parser
              .parseFragment(_mediaChip('image', _fileName(src)))
              .children
              .first;
          child.replaceWith(chip);
          continue;
        }
      }

      _normalizeMediaElements(child);
    }
  }

  static bool _isLoadableSrc(String src) => RegExp(
        r'^(https?:|data:image/|asset:|file:)',
        caseSensitive: false,
      ).hasMatch(src);

  static String _fileName(String value) {
    if (value.isEmpty) return '';
    final clean = value.split('?').first.split('#').first;
    final index = clean.lastIndexOf('/');
    return index >= 0 ? clean.substring(index + 1) : clean;
  }

  // ── 清洗 ─────────────────────────────────────────────────────

  static void _sanitize(dom.Node node) {
    for (final child in node.nodes.toList(growable: false)) {
      if (child is dom.Text) continue;
      if (child is! dom.Element) {
        child.remove();
        continue;
      }

      final name = child.localName ?? '';
      if (_kDropTags.contains(name)) {
        child.remove();
        continue;
      }

      _sanitizeAttributes(child);
      _sanitize(child);

      if (_kUnwrapTags.contains(name)) {
        final parent = child.parent;
        if (parent == null) continue;
        final index = parent.nodes.indexOf(child);
        final inner = child.nodes.toList(growable: false);
        for (final innerNode in inner) {
          innerNode.remove();
        }
        for (var i = 0; i < inner.length; i++) {
          parent.nodes.insert(index + i, inner[i]);
        }
        child.remove();
      }
    }
  }

  static void _sanitizeAttributes(dom.Element element) {
    for (final key in element.attributes.keys.toList(growable: false)) {
      final name = key.toString().toLowerCase();
      final value = (element.attributes[key] ?? '').trim();

      if (name.startsWith('on') || name == 'srcdoc' || name == 'formaction') {
        element.attributes.remove(key);
        continue;
      }
      if (name == 'href' || name == 'src' || name == 'xlink:href') {
        final lower = value.toLowerCase();
        if (lower.startsWith('javascript:') || lower.startsWith('vbscript:')) {
          element.attributes.remove(key);
        }
        if (name != 'src' && lower.startsWith('data:text/html')) {
          element.attributes.remove(key);
        }
      }
    }
  }

  /// 少量标签的等价替换：`<center>` 在 fwfh 里没有默认样式。
  static void _normalizeTags(dom.Node node) {
    for (final child in node.nodes.toList(growable: false)) {
      if (child is! dom.Element) continue;
      if (child.localName == 'center') {
        final replacement = dom.Element.tag('div');
        final style = _attr(child, 'style');
        _setAttr(
          replacement,
          'style',
          'text-align: center${style == null || style.trim().isEmpty ? '' : '; $style'}',
        );
        for (final inner in child.nodes.toList(growable: false)) {
          replacement.append(inner);
        }
        child.replaceWith(replacement);
        continue;
      }
      _normalizeTags(child);
    }
  }

  // ── 默认样式 ─────────────────────────────────────────────────

  /// 卡片没写的部分才生效：优先级最低，作者样式一律覆盖它。
  static String _defaultCss({
    required Color color,
    required Brightness brightness,
    required double fontSize,
  }) {
    final ink = _hex(color);
    final faint = _hex(
      color.withOpacity(brightness == Brightness.dark ? 0.30 : 0.22),
    );
    final accent = _hex(
      brightness == Brightness.dark
          ? const Color(0xFF7FA8FF)
          : const Color(0xFF2563EB),
    );
    final h1 = fontSize * 1.5;
    final h2 = fontSize * 1.3;
    final h3 = fontSize * 1.15;

    // 除根容器外，一律用「标签选择器」而不是 `.fwfh-root 标签`：
    // 权重都是 (0,0,1)，卡片自己写的同名规则因为排在后面会自然覆盖。
    // 若加上 `.fwfh-root` 前缀，权重变成 (0,1,1)，作者写的
    // `td { border-bottom: … }` 就压不过默认的 `border: 1px solid`，
    // 表格会多出一圈没人要的竖线。
    return '''
.$kHtmlRootClass { color: $ink; font-size: ${fontSize}px; line-height: 1.6; }
p { margin: 0 0 6px; }
h1 { font-size: ${h1}px; font-weight: 700; line-height: 1.35; margin: 10px 0 6px; }
h2 { font-size: ${h2}px; font-weight: 700; line-height: 1.35; margin: 9px 0 5px; }
h3 { font-size: ${h3}px; font-weight: 600; line-height: 1.4; margin: 8px 0 4px; }
h4, h5, h6 { font-size: ${fontSize}px; font-weight: 600; margin: 6px 0 4px; }
ul, ol { margin: 4px 0; padding-left: 22px; }
li { margin: 2px 0; }
blockquote { margin: 6px 0; padding-left: 10px; border-left: 3px solid $faint; color: $faint; }
hr { margin: 8px 0; border: 0; border-top: 1px solid $faint; }
a { color: $accent; text-decoration: underline; }
img { max-width: 100%; }
table { border-collapse: collapse; }
td, th { padding: 4px 6px; }
th { font-weight: 700; }
code, pre { font-size: ${fontSize * 0.92}px; }
''';
  }

  static String _hex(Color color) {
    final value = color.value.toRadixString(16).padLeft(8, '0');
    return '#${value.substring(2)}';
  }
}

/// 只取纯文本：流式输出中途、以及用户主动复制时用。
///
/// 直接对半截 HTML 跑完整渲染，每来一个字就要重排一次，长卡片会明显掉帧；
/// 输出完成后再切成完整的块渲染。
String stripHtmlTags(String source) {
  // 只认「像标签」的尖括号：`1 < 2`、`a < b > c` 这类正文不能被当成标签吃掉。
  final looksLikeHtml = RegExp(r'<[a-zA-Z/!][^>]*>').hasMatch(source);
  if (!looksLikeHtml && !source.contains('&')) return source;
  final text = source
      .replaceAll(
          RegExp(r'<(script|style)\b[^>]*>[\s\S]*?</\1\s*>',
              caseSensitive: false),
          '')
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(
          RegExp(r'</(p|div|li|tr|h[1-6])\s*>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<[^>]+>'), '');
  return _decodeEntities(text);
}

String _decodeEntities(String text) {
  const named = <String, String>{
    '&nbsp;': ' ',
    '&amp;': '&',
    '&lt;': '<',
    '&gt;': '>',
    '&quot;': '"',
    '&#39;': "'",
    '&apos;': "'",
  };
  var result = text;
  named.forEach((key, value) => result = result.replaceAll(key, value));
  result = result.replaceAllMapped(
    RegExp(r'&#(\d+);'),
    (match) => String.fromCharCode(int.parse(match.group(1)!)),
  );
  result = result.replaceAllMapped(
    RegExp(r'&#x([0-9a-fA-F]+);'),
    (match) => String.fromCharCode(int.parse(match.group(1)!, radix: 16)),
  );
  return result.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
}

String? _attr(dom.Element element, String name) {
  final direct = element.attributes[name];
  if (direct != null) return direct;
  for (final key in element.attributes.keys) {
    if (key.toString().toLowerCase() == name) return element.attributes[key];
  }
  return null;
}

void _setAttr(dom.Element element, String name, String value) {
  for (final key in element.attributes.keys
      .where((key) => key.toString().toLowerCase() == name)
      .toList(growable: false)) {
    element.attributes.remove(key);
  }
  element.attributes[name] = value;
}

class _Chunk {
  const _Chunk(
    this.text,
    this.isCode, {
    this.language = '',
    this.fromFence = false,
  });

  final String text;
  final bool isCode;
  final String language;

  /// 来自代码围栏（```…```）。围栏里的内容一律不做 WebView 执行：
  /// 「示例代码」和「卡片本体」在围栏里分不清，宁可静态渲染。
  final bool fromFence;

  /// 代码块交回 Markdown 渲染器时要把围栏补回去，否则会被当成正文。
  String get asMarkdown => '```$language\n${text.trimRight()}\n```';
}

class _StyleExtraction {
  const _StyleExtraction(this.text, this.css);

  final String text;
  final String css;
}

/// 卡片作者约定的媒体占位标签 → 内部类型。
const Map<String, String> _kMediaTags = <String, String>{
  '视频': 'video',
  '音频': 'audio',
  '图片': 'image',
  'im g': 'image',
};

/// 这些标签独占一行，遇到就断段。
const Set<String> _kBlockTags = <String>{
  'div',
  'p',
  'section',
  'article',
  'aside',
  'header',
  'footer',
  'main',
  'nav',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'ul',
  'ol',
  'li',
  'dl',
  'dt',
  'dd',
  'table',
  'thead',
  'tbody',
  'tfoot',
  'tr',
  'td',
  'th',
  'blockquote',
  'pre',
  'hr',
  'figure',
  'figcaption',
  'details',
  'summary',
  'center',
  'form',
  'fieldset',
  'legend',
  'address',
  'svg',
  'img',
  'video',
  'audio',
  'canvas',
  'iframe',
  'style',
};

/// 连同内容一起丢掉。
const Set<String> _kDropTags = <String>{
  'script',
  'noscript',
  'template',
  'style',
  'head',
  'meta',
  'link',
  'title',
  'base',
  'iframe',
  'object',
  'embed',
  'canvas',
  'input',
  'select',
  'textarea',
  'source',
  'track',
  'map',
  'area',
};

/// 去掉标签、保留内容。
const Set<String> _kUnwrapTags = <String>{
  'html',
  'body',
  'form',
  'fieldset',
  'dialog',
};
