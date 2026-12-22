import 'dart:convert';

/// 解析「连发多条聊天消息」的输出协议：`{"bubbles": ["...", "..."]}`。
///
/// 参考 Starlit 的 BUBBLE_OUTPUT_HINT：模型按语义完整度直接拆好气泡，
/// 不再靠本地按句号硬切。模型没按协议输出（普通文本、JSON 损坏、数组为空）
/// 时返回 null，调用方回退成单条纯文本消息，不影响正常对话。
class BubbleParser {
  const BubbleParser._();

  /// 单条回复最多保留几条气泡
  static const int maxBubbles = 8;

  /// 完整解析：返回清洗后的气泡列表；不是合法气泡协议时返回 null。
  static List<String>? parse(String raw) {
    final text = _stripFences(raw).trim();
    if (text.isEmpty) return null;
    final candidates = <String>[text];
    // 模型偶尔在 JSON 前后加解释文字：截取第一个 { 到最后一个 } 再试一次
    final first = text.indexOf('{');
    final last = text.lastIndexOf('}');
    if (first >= 0 && last > first) {
      candidates.add(text.substring(first, last + 1));
    }
    // 也接受只输出数组的写法：["第一条", "第二条"]
    if (text.startsWith('[')) candidates.add(text);
    for (final candidate in candidates) {
      try {
        final decoded = jsonDecode(candidate);
        final list = _bubbleListOf(decoded);
        if (list != null) {
          final out = <String>[];
          for (final item in list) {
            if (item is! String) continue;
            final clean = cleanBubble(item);
            if (clean.isNotEmpty) out.add(clean);
          }
          if (out.isNotEmpty) {
            return out.length > maxBubbles
                ? out.sublist(0, maxBubbles)
                : out;
          }
        }
      } catch (_) {
        // 尝试下一个候选
      }
    }
    return null;
  }

  static List<dynamic>? _bubbleListOf(dynamic decoded) {
    if (decoded is Map && decoded['bubbles'] is List) {
      return decoded['bubbles'] as List<dynamic>;
    }
    if (decoded is List) return decoded;
    return null;
  }

  /// 流式预览：从还没写完的 JSON 里尽量提取已闭合的气泡字符串。
  /// 提取不到时返回空列表（界面继续显示输入中动画）。
  static List<String> extractPartial(String raw) {
    final text = _stripFences(raw);
    var bracket = -1;
    final key = text.indexOf('"bubbles"');
    if (key >= 0) {
      bracket = text.indexOf('[', key);
    } else if (text.trimLeft().startsWith('[')) {
      bracket = text.indexOf('[');
    }
    if (bracket < 0) return const <String>[];
    final out = <String>[];
    var i = bracket + 1;
    while (i < text.length && out.length < maxBubbles) {
      while (i < text.length && text[i] != '"') {
        i++;
      }
      if (i >= text.length) break;
      final start = i;
      i++;
      var escaped = false;
      var closed = false;
      while (i < text.length) {
        final ch = text[i];
        if (escaped) {
          escaped = false;
        } else if (ch == '\\') {
          escaped = true;
        } else if (ch == '"') {
          closed = true;
          break;
        }
        i++;
      }
      if (!closed) break;
      final literal = text.substring(start, i + 1);
      i++;
      try {
        final value = jsonDecode(literal);
        if (value is String) {
          final clean = cleanBubble(value);
          if (clean.isNotEmpty) out.add(clean);
        }
      } catch (_) {
        // 跳过坏字符串，继续找下一个
      }
    }
    return out;
  }

  /// 这段输出是否像气泡协议（流式阶段用来决定显示预览还是普通文本）。
  static bool looksLikeBubbleProtocol(String raw) {
    final t = _stripFences(raw).trimLeft();
    return t.startsWith('{') || t.startsWith('[');
  }

  /// 清洗单个气泡：去外层成对引号、去整段括号舞台指示（1~40 字）。
  static String cleanBubble(String input) {
    var t = input.trim();
    if (t.isEmpty) return '';
    for (final pair in const <(String, String)>[
      ('"', '"'),
      ('“', '”'),
      ('「', '」'),
      ('『', '』'),
    ]) {
      if (t.length > 2 && t.startsWith(pair.$1) && t.endsWith(pair.$2)) {
        t = t.substring(1, t.length - 1).trim();
      }
    }
    // 括号舞台指示（如「（笑）」「（叹气）」「(递过杯子)」）整段剔除
    t = t.replaceAll(RegExp(r'[（(][^（）()]{1,40}[）)]'), '');
    return t.trim();
  }

  static String _stripFences(String raw) {
    var t = raw.trim();
    if (t.startsWith('```')) {
      // 只剥离 ```json / ``` 这种代码围栏；```status / ```状态 是状态栏协议，
      // 不归气泡解析（流式阶段要先剥掉状态块再判断）
      final m = RegExp(r'^```([a-zA-Z]*)\s*').firstMatch(t);
      final lang = (m?.group(1) ?? '').toLowerCase();
      if (lang.isEmpty || lang == 'json') {
        t = t.replaceFirst(RegExp(r'^```[a-zA-Z]*\s*'), '');
        t = t.replaceFirst(RegExp(r'\s*```$'), '');
      }
    }
    return t.trim();
  }
}
