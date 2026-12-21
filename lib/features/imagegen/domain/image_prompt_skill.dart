import '../../characters/domain/character_card.dart';
import '../../chat/domain/chat_models.dart';

/// 内置技能：把当前聊天画面提炼成一段可直接喂给生图模型的提示词。
///
/// 不引入外部文件或网络资源：技能本身就是一份固定的系统提示词 +
/// 上下文拼装逻辑，由玩家已保存的对话模型（API 配置）执行。
class ImagePromptSkill {
  const ImagePromptSkill._();

  static const String name = '画面描述提炼';
  static const String version = '1.0';

  /// 最近多少条消息、单条最多多少字、总计最多多少字
  static const int maxMessages = 8;
  static const int maxCharsPerMessage = 600;
  static const int maxTotalChars = 3600;

  static const String systemPrompt = '''你是「画面描述提炼」技能：把角色扮演对话里的当前画面，提炼成一段可直接用于 AI 生图的中文提示词。

【输出格式】
- 只输出一段 80~160 字的中文画面描述，纯文本（一到三行即可）。
- 不要标题、序号、引号、代码块、解释、道歉或「提示词：」之类的前缀。

【必须写清】
1. 主体：画面里有谁（角色名）、外貌、发型、发色、服饰与配饰（优先采用对话与角色设定里已经出现的）。
2. 动作与神态：正在做什么、姿势、视线、表情、情绪。
3. 镜头与构图：全身/半身/特写、视角（平视/俯视/仰视/过肩）、景深。
4. 场景与光线：地点、时间、天气、光线方向与色调。
5. 画风：与对话氛围一致的插画风格（如日式轻小说插画、赛璐璐动画风、厚涂）。

【约束】
- 只描述对话里已经出现或可以直接推断的内容，不编造新剧情、新角色、新道具。
- 不出现任何真实人物、真实品牌或版权作品名。
- 如果原文有露骨性描写，用含蓄的画面化语言概括（姿态、氛围、局部特写），不要逐字复述。
- 不要在提示词里写否定句、文字水印或画框要求。
- 默认画面以单一主体为主，除非原文明确有多人同框。''';

  /// 拼出发给对话模型的消息列表：system = 技能说明，user = 角色信息 + 对话摘录。
  ///
  /// [messages] 按时间先后排列；只取最近 [maxMessages] 条，超长时从最早的丢。
  /// 实际使用的技能提示词：玩家在「设置 → 提示词 → 生图画面描述技能」改过就用改过的，
  /// 空串/全空白回落到内置默认 [systemPrompt]。
  static String resolveSystemPrompt(String override) {
    final text = override.trim();
    return text.isEmpty ? systemPrompt : text;
  }

  static List<Map<String, String>> buildMessages({
    required CharacterCard card,
    required List<ChatMessage> messages,
    String userName = '',
    String? focusMessageId,
    String systemPromptOverride = '',
  }) {
    final selected = _selectMessages(messages, focusMessageId);

    final lines = <String>[];
    var total = 0;
    for (final m in selected.reversed) {
      final text = m.content.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (text.isEmpty) continue;
      final who = m.isUser
          ? (userName.trim().isEmpty ? '用户' : userName.trim())
          : card.name;
      final line = '【$who】${_clip(text, maxCharsPerMessage)}';
      if (lines.isNotEmpty && total + line.length > maxTotalChars) break;
      lines.insert(0, line);
      total += line.length;
      if (lines.length >= maxMessages) break;
    }

    final brief = StringBuffer()
      ..writeln('角色名：${card.name}');
    final desc = card.description.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (desc.isNotEmpty) {
      brief.writeln('角色设定（节选）：${_clip(desc, 800)}');
    }
    final persona = card.personality.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (persona.isNotEmpty) {
      brief.writeln('性格：${_clip(persona, 200)}');
    }

    final transcript = lines.isEmpty ? '（暂无对话内容）' : lines.join('\n');
    return <Map<String, String>>[
      <String, String>{
        'role': 'system',
        'content': resolveSystemPrompt(systemPromptOverride),
      },
      <String, String>{
        'role': 'user',
        'content': '角色信息：\n$brief\n最近的对话（按时间先后）：\n$transcript\n\n'
            '请提炼「最后一刻」的画面，直接输出一段生图提示词。',
      },
    ];
  }

  /// 自由输入提炼：用户在工作台「提炼」页输入一段内容，直接提炼成生图提示词。
  ///
  /// [card] 非空时会把角色卡的名字、设定（节选）与性格一起带上：输入片段常常只写
  /// 动作/场景、不写角色长相，带上角色信息能让提示词自动补全外貌与服饰；
  /// 同时明确「输入内容为主、与角色无关时不要硬塞」，避免画猫画风景也套上角色。
  static List<Map<String, String>> buildRefineMessages({
    required String text,
    CharacterCard? card,
    String systemPromptOverride = '',
  }) {
    final clean = text.trim();
    final buffer = StringBuffer();
    if (card != null) {
      buffer.writeln('角色信息（用于补全这个角色的外貌、发型发色、服饰与身份；'
          '如果下面输入内容与该角色无关，不要把角色硬写进画面）：');
      buffer.writeln('角色名：${card.name}');
      final desc = card.description.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (desc.isNotEmpty) {
        buffer.writeln('角色设定（节选）：${_clip(desc, 800)}');
      }
      final persona = card.personality.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (persona.isNotEmpty) {
        buffer.writeln('性格：${_clip(persona, 200)}');
      }
      buffer.writeln();
    }
    buffer.writeln('输入内容：');
    buffer.writeln(clean);
    buffer.writeln();
    buffer.writeln('请以输入内容为主，提炼「最后一刻」的画面，直接输出一段生图提示词。');
    return <Map<String, String>>[
      <String, String>{
        'role': 'system',
        'content': resolveSystemPrompt(systemPromptOverride),
      },
      <String, String>{
        'role': 'user',
        'content': buffer.toString().trim(),
      },
    ];
  }

  /// 从长按菜单进来时只取到被长按的那条消息为止（含）。
  static List<ChatMessage> _selectMessages(
    List<ChatMessage> messages,
    String? focusMessageId,
  ) {
    if (focusMessageId == null || focusMessageId.isEmpty) return messages;
    final index = messages.indexWhere((m) => m.id == focusMessageId);
    if (index < 0) return messages;
    return messages.sublist(0, index + 1);
  }

  /// 清洗模型输出：去掉代码块围栏、「提示词：」前缀、外层引号。
  static String cleanOutput(String raw) {
    var s = raw.trim();
    s = s.replaceAll(RegExp(r'^```[a-zA-Z]*\s*'), '');
    s = s.replaceAll(RegExp(r'\s*```$'), '');
    s = s.replaceAll(
      RegExp(r'^(正面)?(提示词|画面描述|生图提示词|Prompt)\s*[:：]\s*',
          caseSensitive: false),
      '',
    );
    s = s.trim();
    final quoted = RegExp(r'^[「“"『]([\s\S]*)[」”"』]$').firstMatch(s);
    if (quoted != null) s = quoted.group(1)!.trim();
    return s;
  }

  static String _clip(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max)}…';
}
