/// 主角姓名替换。
///
/// 角色卡（尤其是从 SillyTavern 搬来的）习惯用 `{{user}}` 指代玩家；
/// 也有作者直接写 `user:` 当说话人标签。气泡里把这两种都换成玩家设的名字，
/// 读起来才不会突然冒出一个英文占位符。
library;

final RegExp _placeholder = RegExp(r'\{\{\s*user\s*\}\}', caseSensitive: false);

/// 独立的 `user` 单词：不碰 username / users / superuser。
final RegExp _bareUser = RegExp(
  r'(?<![A-Za-z0-9_])user(?![A-Za-z0-9_])',
  caseSensitive: false,
);

/// 只替换 `{{user}}`，用于发给模型的提示词（正文里的英文 user 不该被动）。
String replaceUserPlaceholder(String text, String name) {
  final value = name.trim();
  if (value.isEmpty) return text;
  return text.replaceAll(_placeholder, value);
}

/// 把 `{{user}}` 和独立的 `user` 都换成主角姓名。
String applyUserName(String text, String name) {
  final value = name.trim();
  if (value.isEmpty) return text;
  final replaced = text.replaceAll(_placeholder, value);
  return replaced.replaceAll(_bareUser, value);
}

/// Markdown 版本：代码围栏（```…```）里的内容不动，避免改坏示例代码。
String applyUserNameToMarkdown(String text, String name) {
  if (name.trim().isEmpty || !text.contains('user')) {
    return applyUserName(text, name);
  }
  final parts = text.split('```');
  for (var i = 0; i < parts.length; i += 2) {
    parts[i] = applyUserName(parts[i], name);
  }
  return parts.join('```');
}

/// HTML 版本：只替换标签之间的文本，属性（href / class / data-*）一律不碰。
String applyUserNameToHtml(String html, String name) {
  if (name.trim().isEmpty) return html;
  return html.replaceAllMapped(
    RegExp(r'>([^<]+)<'),
    (match) => '>${applyUserName(match.group(1)!, name)}<',
  );
}
