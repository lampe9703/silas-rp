import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

/// 卡片 HTML 的最外层容器 class。
///
/// 角色卡里的 `<style>` 常常写 `html, body { ... }`、`:root { ... }`，
/// 但这些标签在「消息气泡」里并不存在。预处理时会把正文包进
/// `<div class="fwfh-root">`，并让 html/body/:root 选择器命中它。
const String kHtmlRootClass = 'fwfh-root';

/// 把 `<style>` 里的 CSS 内联成元素的 `style=""` 属性。
///
/// 为什么必须自己做这一步：flutter_widget_from_html 只认
/// **内联 style + customStylesBuilder**，不解析 `<style>` 标签、也不认
/// class/id 选择器。角色卡几乎清一色用 `<style>` + `.class` 写样式，
/// 直接把 HTML 丢给 HtmlWidget，出来的就是「没有样式的裸文本」。
///
/// 这里实现的是浏览器层叠（cascade）的一个子集：
/// * 选择器：`*`、标签、`.class`、`#id`、`[attr]`、`[attr=value]`、
///   后代 `A B`、子代 `A > B`、相邻 `A + B`、兄弟 `A ~ B`，
///   以及 `:root` / `:first-child` / `:last-child` / `:nth-child(n)` / `:not(...)`。
/// * 优先级：`!important` > 内联 > (id, class, tag) 三元组 > 出现顺序。
/// * `@media`：不判断宽度（消息气泡宽度本来就窄），直接展开；
///   `prefers-color-scheme` 按当前明暗主题取舍。
/// * `var(--x, fallback)`：支持，值从 `:root` / 元素自身收集。
/// * 不支持的属性（position/transform/animation/box-shadow/grid…）：
///   丢弃。fwfh 本来也画不出来，留着只会让解析器做无用功。
///
/// 用法：
/// ```dart
/// final inliner = CssInliner(css, dark: true, extraCss: defaults);
/// final html = inliner.inlineFragment('<div class="card">…</div>');
/// ```
class CssInliner {
  CssInliner(String css, {bool dark = false, String extraCss = ''}) {
    if (extraCss.isNotEmpty) _parseSheet(extraCss, dark);
    if (css.isNotEmpty) _parseSheet(css, dark);
    _collectVariables();
  }

  final List<_Rule> _rules = <_Rule>[];
  final Map<String, String> _variables = <String, String>{};

  /// 把一段 HTML 片段里的所有元素内联样式算好，返回可交给 HtmlWidget 的 HTML。
  ///
  /// 片段会被包进 `<div class="fwfh-root">`，返回值包含这个根容器——
  /// 这样 `body { padding: … }` 之类的规则才有落点。
  ///
  /// [rootStyles] 为 false 时，根容器只保留文字类样式（颜色、字号、行高）。
  /// 一条消息被切成多块 HTML 时，只有第一块承担 `body` 的背景/内边距，
  /// 否则每块都会各自画一次卡片底色，看起来像叠了好几张卡。
  String inlineFragment(String fragment, {bool rootStyles = true}) {
    final document = html_parser.parseFragment(
      '<div class="$kHtmlRootClass">$fragment</div>',
    );
    final root = document.children.isEmpty ? null : document.children.first;
    if (root == null) return fragment;

    _applyToElement(root, isRoot: true, rootStyles: rootStyles);
    for (final child in root.children) {
      _applyToTree(child);
    }
    _adjustFlex(root);
    _materializeEmptyBoxes(root);

    // 根容器上的默认样式（颜色、字号）不能丢，但空 style 属性要清掉。
    final style = _attr(root, 'style');
    if (style != null && style.trim().isEmpty) root.attributes.remove('style');
    return root.outerHtml;
  }

  // ── 层叠计算 ────────────────────────────────────────────────

  /// flex 容器的收尾处理。
  ///
  /// fwfh 的 flex 只能排「已经是独立 widget」的子节点；而 `<span>` 默认是
  /// 行内元素，会先被合并成一整段文字，于是 `space-between`、`gap` 全部失效
  /// ——卡片里的「左标题 + 右标签」「左名称 + 右数值」就会挤成一坨。
  ///
  /// 浏览器里 flex 子项本来就会被 blockify，这里补上这一步；
  /// 同时把 `margin-left: auto`（推右）近似成 `justify-content: space-between`。
  void _adjustFlex(dom.Element element) {
    final style = _attr(element, 'style') ?? '';
    final isFlex = RegExp(r'display\s*:\s*(inline-)?flex').hasMatch(style);
    final columns = _gridColumnCount(
      RegExp(r'grid-template-columns\s*:\s*([^;]+)')
          .firstMatch(style)
          ?.group(1),
    );

    if (isFlex && columns > 1) {
      // grid 降级：父级回到 block，子项改成 inline-block 按列宽排。
      // 用 inline 布局而不是 flex，是因为宽度算不准时（padding 会把盒子
      // 撑大）浏览器式的换行至少不会溢出气泡，flex 会直接顶出去。
      _setAttr(
        element,
        'style',
        style
            .replaceFirst(
              RegExp(r'display\s*:\s*(inline-)?flex\s*;?'),
              'display: block;',
            )
            .replaceAll(RegExp(r'grid-template-columns\s*:\s*[^;]+;?'), ''),
      );

      final percent = (100 / columns) - 10;
      for (final child in element.children) {
        final childStyle = _attr(child, 'style') ?? '';
        if (!RegExp(r'display\s*:').hasMatch(childStyle)) {
          _appendStyle(child, 'display: inline-block');
        }
        if (!RegExp(r'(^|;)\s*width\s*:').hasMatch(childStyle)) {
          _appendStyle(child, 'width: ${percent.toStringAsFixed(1)}%');
        }
      }

      for (final child in element.children) {
        _adjustFlex(child);
      }
      return;
    }

    if (isFlex) {
      var children = element.children.toList(growable: false);
      var autoIndex = children.indexWhere(
        (child) => RegExp(r'margin-left\s*:\s*auto')
            .hasMatch(_attr(child, 'style') ?? ''),
      );

      // `margin-left: auto` 在浏览器里把这一项推到最右，前面的项保持贴左。
      // 直接换成 space-between 会让中间项飘到正中（「标题」被推到头像和
      // 徽章中间），所以先把前面的兄弟包进一个容器，父级就只剩两项。
      if (autoIndex > 1) {
        final wrapper = dom.Element.tag('div');
        final gap = RegExp(r'gap\s*:\s*([^;]+)').firstMatch(style)?.group(1);
        final alignItems =
            RegExp(r'align-items\s*:\s*([^;]+)').firstMatch(style)?.group(1) ??
                'center';
        _setAttr(
          wrapper,
          'style',
          'display: flex; align-items: ${alignItems.trim()}'
              '${gap == null ? '' : '; gap: ${gap.trim()}'}',
        );
        element.insertBefore(wrapper, children.first);
        for (var i = 0; i < autoIndex; i++) {
          wrapper.append(children[i]);
        }
        children = element.children.toList(growable: false);
        autoIndex = children.indexWhere(
          (child) => RegExp(r'margin-left\s*:\s*auto')
              .hasMatch(_attr(child, 'style') ?? ''),
        );
      }

      if (autoIndex >= 0) {
        final autoChild = children[autoIndex];
        _setAttr(
          autoChild,
          'style',
          (_attr(autoChild, 'style') ?? '')
              .replaceAll(RegExp(r'margin-left\s*:\s*auto\s*;?'), ''),
        );
        if (!style.contains('justify-content')) {
          _appendStyle(element, 'justify-content: space-between');
        }
      }

      for (final child in element.children) {
        // 已经有 display 的（flex/table/block）不再覆盖。
        if (!RegExp(r'display\s*:').hasMatch(_attr(child, 'style') ?? '')) {
          _appendStyle(child, 'display: block');
        }
      }
    }

    for (final child in element.children) {
      _adjustFlex(child);
    }
  }

  /// 空元素不会渲染，连背景一起丢。
  ///
  /// fwfh 的背景/边框是挂在「子节点」上的：`<span class="dot">` 这种
  /// 纯装饰的空盒子没有子节点，于是整个元素消失——卡片上的小圆点、
  /// 进度条底槽、色块都会不见。塞一个零宽空格进去，让它变成一个
  /// 真实存在的文字盒子，宽高和底色才画得出来。
  void _materializeEmptyBoxes(dom.Element element) {
    final style = _attr(element, 'style') ?? '';
    final hasPaint = RegExp(r'(background|border)\s*[:\-]').hasMatch(style);
    final hasSize =
        RegExp(r'(^|;)\s*(width|height|min-height)\s*:').hasMatch(style);

    if (hasPaint &&
        hasSize &&
        element.nodes.isEmpty &&
        element.children.isEmpty) {
      element.append(dom.Text('\u200b'));
    }

    for (final child in element.children) {
      _materializeEmptyBoxes(child);
    }
  }

  void _applyToTree(dom.Element element) {
    _applyToElement(element);
    for (final child in element.children) {
      _applyToTree(child);
    }
  }

  void _applyToElement(
    dom.Element element, {
    bool isRoot = false,
    bool rootStyles = true,
  }) {
    final winners = <String, _Candidate>{};

    for (final rule in _rules) {
      var specificity = -1;
      for (final selector in rule.selectors) {
        if (selector.matches(element) && selector.specificity > specificity) {
          specificity = selector.specificity;
        }
      }
      if (specificity < 0) continue;
      for (final declaration in rule.declarations) {
        final candidate = _Candidate(
          value: declaration.value,
          important: declaration.important,
          specificity: specificity,
          order: rule.order,
        );
        final current = winners[declaration.property];
        if (current == null || candidate.beats(current)) {
          winners[declaration.property] = candidate;
        }
      }
    }

    // 行内 style 优先级最高（除 !important 外），也允许它定义局部变量。
    final inline = _parseDeclarations(_attr(element, 'style') ?? '');
    final localVars = <String, String>{};
    for (final declaration in inline) {
      if (declaration.property.startsWith('--')) {
        localVars[declaration.property] = declaration.value;
        continue;
      }
      final current = winners[declaration.property];
      final inlineCandidate = _Candidate(
        value: declaration.value,
        important: declaration.important,
        specificity: 100000,
        order: 1 << 20,
      );
      if (current == null || inlineCandidate.beats(current)) {
        winners[declaration.property] = inlineCandidate;
      }
    }

    // 自定义属性只用于解析 var()，不该写进 style 属性里。
    for (final property in winners.keys.toList(growable: false)) {
      if (property.startsWith('--')) {
        localVars[property] = winners[property]!.value;
        winners.remove(property);
      }
    }

    if (isRoot && !rootStyles) {
      winners.removeWhere(
        (property, _) => !_kInheritedTextProperties.contains(property),
      );
    }

    if (winners.isEmpty) {
      _removeAttr(element, 'style');
      return;
    }

    final vars = <String, String>{..._variables, ...localVars};
    final resolved = <String, String>{};
    winners.forEach((property, candidate) {
      final value = _resolveVars(candidate.value, vars);
      if (value.trim().isEmpty) return;
      resolved[property] = value;
    });

    final normalized = _normalize(resolved);
    if (normalized.isEmpty) {
      _removeAttr(element, 'style');
      return;
    }

    _setAttr(
      element,
      'style',
      normalized.entries
          .map((entry) => '${entry.key}: ${entry.value}')
          .join('; '),
    );
  }

  void _collectVariables() {
    for (final rule in _rules) {
      for (final declaration in rule.declarations) {
        if (declaration.property.startsWith('--')) {
          // 同名变量后写的覆盖先写的，和浏览器一致。
          _variables[declaration.property] = declaration.value;
        }
      }
    }
  }

  // ── CSS 解析 ────────────────────────────────────────────────

  void _parseSheet(String css, bool dark) {
    final source = _stripComments(css);
    _parseBlock(source, dark);
  }

  void _parseBlock(String source, bool dark) {
    var index = 0;
    final length = source.length;

    while (index < length) {
      while (index < length &&
          (source[index].trim().isEmpty || source[index] == ';')) {
        index++;
      }
      if (index >= length) break;

      final preludeStart = index;
      var depth = 0;
      var quote = '';
      while (index < length) {
        final char = source[index];
        if (quote.isNotEmpty) {
          if (char == quote) quote = '';
        } else if (char == '"' || char == "'") {
          quote = char;
        } else if (char == '(') {
          depth++;
        } else if (char == ')') {
          depth = depth > 0 ? depth - 1 : 0;
        } else if (depth == 0 && (char == '{' || char == ';')) {
          break;
        }
        index++;
      }
      if (index >= length) break;

      final prelude = source.substring(preludeStart, index).trim();
      if (source[index] == ';') {
        // @import / @charset 之类，直接跳过
        index++;
        continue;
      }

      final bodyStart = index + 1;
      var brace = 1;
      quote = '';
      index = bodyStart;
      while (index < length && brace > 0) {
        final char = source[index];
        if (quote.isNotEmpty) {
          if (char == quote) quote = '';
        } else if (char == '"' || char == "'") {
          quote = char;
        } else if (char == '{') {
          brace++;
        } else if (char == '}') {
          brace--;
        }
        index++;
      }
      final bodyEnd = index - 1 < bodyStart ? bodyStart : index - 1;
      final body = source.substring(bodyStart, bodyEnd);

      if (prelude.isEmpty) continue;

      if (prelude.startsWith('@')) {
        final name =
            prelude.substring(1).split(RegExp(r'[\s{;]')).first.toLowerCase();
        if (name == 'media' ||
            name == 'supports' ||
            name == 'layer' ||
            name == 'document') {
          if (name == 'media' && !_mediaMatches(prelude, dark)) continue;
          // 条件块一律展开：气泡宽度不可控，按最宽情况排更稳。
          _parseBlock(body, dark);
        }
        // @font-face / @keyframes / @page：fwfh 用不上，跳过。
        continue;
      }

      final declarations = _parseDeclarations(body);
      if (declarations.isEmpty) continue;

      final selectors = <_Selector>[];
      for (final part in _splitTopLevel(prelude, ',')) {
        final selector = _Selector.parse(part);
        if (selector != null) selectors.add(selector);
      }
      if (selectors.isEmpty) continue;

      _rules.add(_Rule(selectors, declarations, _rules.length));
    }
  }

  /// `prefers-color-scheme` 按主题取舍；其余媒体查询（宽度、屏幕）一律放行。
  bool _mediaMatches(String prelude, bool dark) {
    final lower = prelude.toLowerCase();
    if (!lower.contains('prefers-color-scheme')) return true;
    final wantsDark = lower.contains('dark');
    final wantsLight = lower.contains('light');
    if (wantsDark && wantsLight) return true;
    if (wantsDark) return dark;
    if (wantsLight) return !dark;
    return true;
  }

  List<_Declaration> _parseDeclarations(String body) {
    final declarations = <_Declaration>[];
    for (final chunk in _splitTopLevel(body, ';')) {
      final colon = chunk.indexOf(':');
      if (colon <= 0) continue;
      final property = chunk.substring(0, colon).trim().toLowerCase();
      var value = chunk.substring(colon + 1).trim();
      if (property.isEmpty || value.isEmpty) continue;

      var important = false;
      final marker =
          RegExp(r'!\s*important\s*$', caseSensitive: false).firstMatch(value);
      if (marker != null) {
        important = true;
        value = value.substring(0, marker.start).trim();
      }
      declarations.add(_Declaration(property, value, important));
    }
    return declarations;
  }

  // ── 值处理 ──────────────────────────────────────────────────

  String _resolveVars(String value, Map<String, String> vars, [int depth = 0]) {
    if (depth > 8 || !value.contains('var(')) return value;
    return value.replaceAllMapped(
      RegExp(r'var\(\s*(--[\w-]+)\s*(?:,\s*([^)]*))?\)'),
      (match) {
        final name = match.group(1)!;
        final fallback = match.group(2);
        final replacement = vars[name] ??
            (fallback == null ? '' : _resolveVars(fallback, vars, depth + 1));
        return replacement.isEmpty
            ? ''
            : _resolveVars(replacement, vars, depth + 1);
      },
    );
  }

  /// 把「浏览器有、fwfh 没有」的写法换成等价或最接近的写法。
  Map<String, String> _normalize(Map<String, String> input) {
    final output = <String, String>{};

    // font 简写 → 单独属性（fwfh 不认简写）
    final font = input['font'];
    if (font != null) {
      final size = RegExp(r'(\d+(?:\.\d+)?)(px|pt|em|rem|%)').firstMatch(font);
      if (size != null) {
        output['font-size'] = '${size.group(1)}${size.group(2)}';
        final rest = font.substring(size.end).trim();
        final lineHeight =
            RegExp(r'^/\s*([\d.]+(?:px|pt|em|rem|%)?)').firstMatch(rest);
        if (lineHeight != null) {
          output['line-height'] = lineHeight.group(1)!;
        }
        if (RegExp(r'\b(bold|bolder|[6-9]00)\b').hasMatch(font)) {
          output['font-weight'] = '700';
        }
      }
    }

    input.forEach((property, value) {
      if (property == 'font') return;

      // 卡片指定 Windows / macOS 字体，Android 上没有；直接丢掉，
      // 统一用应用内置的霞鹜文楷，避免中文掉到日文字形或方框。
      if (property == 'font-family') return;

      if (_kDroppedProperties.contains(property) ||
          property.startsWith('animation') ||
          property.startsWith('transition') ||
          property.startsWith('transform')) {
        return;
      }

      // grid-template-columns 先留着：下一轮的布局收尾要按列数算子项宽度。
      if (property == 'grid-template-columns') {
        output[property] = value;
        return;
      }
      if (property.startsWith('grid')) return;

      // fwfh 没有 grid：降级成一行 flex，列数留给后面的布局收尾处理。
      if (property == 'display') {
        final lower = value.toLowerCase();
        if (lower == 'grid') {
          output[property] = 'flex';
          return;
        }
        if (lower == 'inline-grid') {
          output[property] = 'inline-flex';
          return;
        }
        if (lower == 'contents' || lower == 'flow-root') {
          output[property] = 'block';
          return;
        }
      }

      // 视口单位在气泡里没有意义，量出来会比屏幕还高。
      if (_kSizedProperties.contains(property) &&
          RegExp(r'\d(?:vh|vw|vmin|vmax)\b').hasMatch(value)) {
        return;
      }

      // 渐变画不出来，但至少要留住底色，不然卡片会「透明」。
      if ((property == 'background' || property == 'background-image') &&
          value.contains('gradient(')) {
        final color = RegExp(
          r'#[0-9a-fA-F]{3,8}|rgba?\([^)]*\)|hsla?\([^)]*\)',
        ).firstMatch(value)?.group(0);
        if (color != null) output['background-color'] = color;
        return;
      }

      output[property] = _convertRem(value);
    });

    // 百分比圆角（小圆点、头像）换算成像素：fwfh 不认 `border-radius: 50%`，
    // 不换就是方角，圆点会变成小方块。
    final radius = output['border-radius'];
    if (radius != null && radius.contains('%')) {
      final width = _pxValue(output['width']);
      final height = _pxValue(output['height']);
      if (width != null && height != null) {
        final base = width < height ? width : height;
        output['border-radius'] = radius.replaceAllMapped(
          RegExp(r'([\d.]+)%'),
          (match) =>
              '${(base * double.parse(match.group(1)!) / 100).toStringAsFixed(1)}px',
        );
      }
    }

    // border-color / border-width / border-style 单写时，fwfh 只认 border 简写。
    if (!output.containsKey('border')) {
      final color = output['border-color'];
      if (color != null) {
        output['border'] =
            '${output['border-width'] ?? '1px'} ${output['border-style'] ?? 'solid'} $color';
        output.remove('border-color');
        output.remove('border-width');
        output.remove('border-style');
      }
    }

    return output;
  }

  String _convertRem(String value) {
    if (!value.contains('rem')) return value;
    return value.replaceAllMapped(
      RegExp(r'(\d+(?:\.\d+)?)rem\b'),
      (match) => '${double.parse(match.group(1)!) * 16}px',
    );
  }

  static double? _pxValue(String? value) {
    if (value == null) return null;
    final match = RegExp(r'^\s*([\d.]+)px\s*$').firstMatch(value);
    return match == null ? null : double.tryParse(match.group(1)!);
  }

  /// `grid-template-columns` 的列数。识别不了（auto-fit / minmax）就返回 0，
  /// 交给默认的「竖着排」——宁可排得朴素，也不要算错宽度把内容挤出气泡。
  static int _gridColumnCount(String? value) {
    if (value == null) return 0;
    final text = value.trim();
    if (text.isEmpty) return 0;
    if (text.contains('auto-fit') ||
        text.contains('auto-fill') ||
        text.contains('minmax')) {
      return 0;
    }
    final repeat = RegExp(r'repeat\(\s*(\d+)\s*,').firstMatch(text);
    if (repeat != null) return int.parse(repeat.group(1)!);
    return text
        .split(RegExp(r'\s+'))
        .where((token) => token.isNotEmpty && token != '/')
        .length;
  }

  // ── 属性读写（attributes 的 key 可能是 String 也可能是 AttributeName） ──

  static String? _attr(dom.Element element, String name) {
    final direct = element.attributes[name];
    if (direct != null) return direct;
    for (final key in element.attributes.keys) {
      if (key.toString().toLowerCase() == name) {
        return element.attributes[key];
      }
    }
    return null;
  }

  static void _setAttr(dom.Element element, String name, String value) {
    _removeAttr(element, name);
    element.attributes[name] = value;
  }

  static void _appendStyle(dom.Element element, String declaration) {
    final current = _attr(element, 'style');
    if (current == null || current.trim().isEmpty) {
      _setAttr(element, 'style', declaration);
      return;
    }
    if (current.contains(declaration)) return;
    final trimmed = current.trim().replaceAll(RegExp(r';+\s*$'), '');
    _setAttr(element, 'style', '$trimmed; $declaration');
  }

  static void _removeAttr(dom.Element element, String name) {
    final stale = element.attributes.keys
        .where((key) => key.toString().toLowerCase() == name)
        .toList(growable: false);
    for (final key in stale) {
      element.attributes.remove(key);
    }
  }
}

const Set<String> _kDroppedProperties = <String>{
  'position',
  'top',
  'right',
  'bottom',
  'left',
  'inset',
  'float',
  'clear',
  'z-index',
  'overflow',
  'overflow-x',
  'overflow-y',
  'box-shadow',
  'text-shadow',
  'filter',
  'backdrop-filter',
  'mix-blend-mode',
  'background-blend-mode',
  'clip-path',
  'mask',
  'cursor',
  'pointer-events',
  'user-select',
  'will-change',
  'isolation',
  'object-fit',
  'object-position',
  'outline',
  'outline-offset',
  'aspect-ratio',
  'place-items',
  'place-content',
  'justify-items',
  'text-indent',
  'content',
  'color-scheme',
  'box-sizing',
  'resize',
  'appearance',
};

const Set<String> _kSizedProperties = <String>{
  'width',
  'height',
  'min-width',
  'min-height',
  'max-width',
  'max-height',
};

/// 多块 HTML 时，后续块只继承这些文字样式。
const Set<String> _kInheritedTextProperties = <String>{
  'color',
  'font-size',
  'font-weight',
  'font-style',
  'line-height',
  'letter-spacing',
  'text-align',
  'white-space',
};

class _Declaration {
  const _Declaration(this.property, this.value, this.important);

  final String property;
  final String value;
  final bool important;
}

class _Rule {
  const _Rule(this.selectors, this.declarations, this.order);

  final List<_Selector> selectors;
  final List<_Declaration> declarations;
  final int order;
}

class _Candidate {
  const _Candidate({
    required this.value,
    required this.important,
    required this.specificity,
    required this.order,
  });

  final String value;
  final bool important;
  final int specificity;
  final int order;

  bool beats(_Candidate other) {
    if (important != other.important) return important;
    if (specificity != other.specificity) {
      return specificity > other.specificity;
    }
    return order >= other.order;
  }
}

class _Selector {
  _Selector(this.compounds, this.combinators, this.specificity);

  final List<_Compound> compounds;

  /// `combinators[i]` 是 `compounds[i]` 与 `compounds[i + 1]` 之间的连接符。
  final List<String> combinators;
  final int specificity;

  static _Selector? parse(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;

    final compounds = <_Compound>[];
    final combinators = <String>[];
    final buffer = StringBuffer();
    var pending = '';
    var depth = 0;
    var invalid = false;

    void flush() {
      if (buffer.isEmpty) return;
      final compound = _Compound.parse(buffer.toString());
      buffer.clear();
      if (compound == null) {
        invalid = true;
        return;
      }
      if (compounds.isNotEmpty) {
        combinators.add(pending.isEmpty ? ' ' : pending);
      }
      compounds.add(compound);
      pending = '';
    }

    for (var i = 0; i < text.length; i++) {
      final char = text[i];
      if (char == '(' || char == '[') depth++;
      if (char == ')' || char == ']') depth = depth > 0 ? depth - 1 : 0;

      if (depth == 0 && (char == '>' || char == '+' || char == '~')) {
        flush();
        pending = char;
        continue;
      }
      if (depth == 0 && char.trim().isEmpty) {
        flush();
        if (pending.isEmpty) pending = ' ';
        continue;
      }
      buffer.write(char);
    }
    flush();
    if (invalid || compounds.isEmpty) return null;
    if (combinators.length != compounds.length - 1) return null;

    var specificity = 0;
    for (final compound in compounds) {
      specificity += compound.specificity;
    }
    return _Selector(compounds, combinators, specificity);
  }

  bool matches(dom.Element element) =>
      _matchesAt(compounds.length - 1, element);

  bool _matchesAt(int index, dom.Element element) {
    if (!compounds[index].matches(element)) return false;
    if (index == 0) return true;

    final combinator = combinators[index - 1];
    switch (combinator) {
      case '>':
        final parent = element.parent;
        return parent is dom.Element && _matchesAt(index - 1, parent);
      case '+':
        final sibling = element.previousElementSibling;
        return sibling != null && _matchesAt(index - 1, sibling);
      case '~':
        var sibling = element.previousElementSibling;
        while (sibling != null) {
          if (_matchesAt(index - 1, sibling)) return true;
          sibling = sibling.previousElementSibling;
        }
        return false;
      default:
        var parent = element.parent;
        while (parent is dom.Element) {
          if (_matchesAt(index - 1, parent)) return true;
          parent = parent.parent;
        }
        return false;
    }
  }
}

class _Compound {
  _Compound({
    this.tag,
    this.id,
    required this.classes,
    required this.attributes,
    required this.pseudos,
    this.isRoot = false,
  });

  final String? tag;
  final String? id;
  final List<String> classes;
  final List<_AttributeSelector> attributes;
  final List<_Pseudo> pseudos;

  /// `:root` / `html` / `body` 在气泡里都不存在，统一命中根容器。
  final bool isRoot;

  int get specificity =>
      (id != null ? 10000 : 0) +
      (classes.length + attributes.length + pseudos.length) * 100 +
      (tag != null ? 1 : 0) +
      (isRoot ? 100 : 0);

  static _Compound? parse(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;

    String? tag;
    String? id;
    final classes = <String>[];
    final attributes = <_AttributeSelector>[];
    final pseudos = <_Pseudo>[];
    var isRoot = false;

    var index = 0;
    if (text[index] == '*') {
      index++;
    } else if (RegExp(r'[a-zA-Z]').hasMatch(text[index])) {
      final start = index;
      while (index < text.length && RegExp(r'[\w-]').hasMatch(text[index])) {
        index++;
      }
      tag = text.substring(start, index).toLowerCase();
    }

    while (index < text.length) {
      final char = text[index];
      if (char == '.') {
        index++;
        final start = index;
        while (index < text.length && RegExp(r'[\w-]').hasMatch(text[index])) {
          index++;
        }
        if (index == start) return null;
        classes.add(text.substring(start, index));
      } else if (char == '#') {
        index++;
        final start = index;
        while (index < text.length && RegExp(r'[\w-]').hasMatch(text[index])) {
          index++;
        }
        if (index == start) return null;
        id = text.substring(start, index);
      } else if (char == '[') {
        final end = text.indexOf(']', index);
        if (end < 0) return null;
        final attribute =
            _AttributeSelector.parse(text.substring(index + 1, end));
        if (attribute == null) return null;
        attributes.add(attribute);
        index = end + 1;
      } else if (char == ':') {
        if (index + 1 < text.length && text[index + 1] == ':') {
          // 伪元素（::before / ::after）在 fwfh 里没有对应物
          return null;
        }
        index++;
        final start = index;
        while (index < text.length && RegExp(r'[\w-]').hasMatch(text[index])) {
          index++;
        }
        final name = text.substring(start, index).toLowerCase();
        String? argument;
        if (index < text.length && text[index] == '(') {
          final end = _matchingParen(text, index);
          if (end < 0) return null;
          argument = text.substring(index + 1, end).trim();
          index = end + 1;
        }
        final pseudo = _Pseudo.parse(name, argument);
        if (pseudo == null) return null;
        if (pseudo.isRoot) {
          isRoot = true;
        } else {
          pseudos.add(pseudo);
        }
      } else {
        return null;
      }
    }

    if (tag == 'html' || tag == 'body') {
      isRoot = true;
      tag = null;
    }
    return _Compound(
      tag: tag,
      id: id,
      classes: classes,
      attributes: attributes,
      pseudos: pseudos,
      isRoot: isRoot,
    );
  }

  static int _matchingParen(String text, int open) {
    var depth = 0;
    for (var i = open; i < text.length; i++) {
      if (text[i] == '(') depth++;
      if (text[i] == ')') {
        depth--;
        if (depth == 0) return i;
      }
    }
    return -1;
  }

  bool matches(dom.Element element) {
    if (isRoot) {
      if (!element.classes.contains(kHtmlRootClass)) return false;
    } else {
      if (id != null && element.id != id) return false;
      if (tag != null && element.localName != tag) return false;
      for (final name in classes) {
        if (!element.classes.contains(name)) return false;
      }
      for (final attribute in attributes) {
        if (!attribute.matches(element)) return false;
      }
    }
    for (final pseudo in pseudos) {
      if (!pseudo.matches(element)) return false;
    }
    return true;
  }
}

class _AttributeSelector {
  const _AttributeSelector(this.name, this.operator, this.value);

  final String name;
  final String? operator;
  final String? value;

  static _AttributeSelector? parse(String raw) {
    final match =
        RegExp(r'^\s*([\w-]+)\s*(?:([~|^$*]?=)\s*(.*?)\s*)?$').firstMatch(raw);
    if (match == null) return null;
    var value = match.group(3);
    if (value != null && value.length >= 2) {
      if ((value.startsWith('"') && value.endsWith('"')) ||
          (value.startsWith("'") && value.endsWith("'"))) {
        value = value.substring(1, value.length - 1);
      }
    }
    return _AttributeSelector(
      match.group(1)!.toLowerCase(),
      match.group(2),
      value,
    );
  }

  bool matches(dom.Element element) {
    final actual = CssInliner._attr(element, name);
    if (actual == null) return false;
    if (operator == null || value == null) return true;
    switch (operator) {
      case '=':
        return actual == value;
      case '~=':
        return actual.split(RegExp(r'\s+')).contains(value);
      case '^=':
        return actual.startsWith(value!);
      case r'$=':
        return actual.endsWith(value!);
      case '*=':
        return actual.contains(value!);
      case '|=':
        return actual == value || actual.startsWith('$value-');
      default:
        return false;
    }
  }
}

class _Pseudo {
  const _Pseudo(this.name, this.argument, {this.isRoot = false});

  final String name;
  final String? argument;
  final bool isRoot;

  static _Pseudo? parse(String name, String? argument) {
    switch (name) {
      case 'root':
        return const _Pseudo('root', null, isRoot: true);
      case 'first-child':
      case 'last-child':
      case 'only-child':
        return _Pseudo(name, null);
      case 'nth-child':
        if (argument == null) return null;
        return _Pseudo(name, argument);
      case 'not':
        if (argument == null) return null;
        return _Pseudo(name, argument);
      case 'hover':
      case 'focus':
      case 'active':
      case 'visited':
      case 'link':
      case 'focus-within':
        // 静态渲染没有交互态，整条规则不成立
        return null;
      default:
        return null;
    }
  }

  bool matches(dom.Element element) {
    final siblings = element.parent?.children ?? const <dom.Element>[];
    final index = siblings.indexOf(element);
    switch (name) {
      case 'first-child':
        return index == 0;
      case 'last-child':
        return index == siblings.length - 1;
      case 'only-child':
        return siblings.length == 1;
      case 'nth-child':
        return _matchesNth(index + 1, argument ?? '');
      case 'not':
        final inner = _Compound.parse(argument!);
        return inner == null || !inner.matches(element);
      default:
        return false;
    }
  }

  /// 支持 `2`、`odd`、`even`、`2n`、`2n+1` 这几种常见写法。
  static bool _matchesNth(int position, String expression) {
    final text = expression.replaceAll(' ', '').toLowerCase();
    if (text == 'odd') return position.isOdd;
    if (text == 'even') return position.isEven;

    final plain = int.tryParse(text);
    if (plain != null) return position == plain;

    final match = RegExp(r'^([+-]?\d*)n([+-]\d+)?$').firstMatch(text);
    if (match == null) return false;
    final rawCoefficient = match.group(1) ?? '';
    final coefficient = switch (rawCoefficient) {
      '' || '+' => 1,
      '-' => -1,
      _ => int.parse(rawCoefficient),
    };
    final offset = match.group(2) == null ? 0 : int.parse(match.group(2)!);
    if (coefficient == 0) return position == offset;
    final delta = position - offset;
    return delta % coefficient == 0 && delta ~/ coefficient >= 0;
  }
}

/// 按分隔符切分，但不切括号 / 引号里面的内容。
List<String> _splitTopLevel(String source, String separator) {
  final parts = <String>[];
  final buffer = StringBuffer();
  var depth = 0;
  var quote = '';

  for (var i = 0; i < source.length; i++) {
    final char = source[i];
    if (quote.isNotEmpty) {
      buffer.write(char);
      if (char == quote) quote = '';
      continue;
    }
    if (char == '"' || char == "'") {
      quote = char;
      buffer.write(char);
      continue;
    }
    if (char == '(' || char == '[') depth++;
    if (char == ')' || char == ']') depth = depth > 0 ? depth - 1 : 0;
    if (char == separator && depth == 0) {
      parts.add(buffer.toString());
      buffer.clear();
      continue;
    }
    buffer.write(char);
  }
  parts.add(buffer.toString());
  return parts;
}

String _stripComments(String css) {
  if (!css.contains('/*')) return css;
  return css.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
}

/// 给测试用：把一段 CSS 直接内联到片段上，返回结果 HTML。
String inlineCssForTest(String css, String fragment, {bool dark = false}) =>
    CssInliner(css, dark: dark).inlineFragment(fragment);
