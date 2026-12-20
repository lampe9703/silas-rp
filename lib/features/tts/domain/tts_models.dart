/// 语音合成（TTS）的轻量参数：由一条用途为「语音模型」的 API 配置换算而来。
///
/// 配置本体、Key 与用途都统一存在 api_configs（见 [ApiConfig]）；
/// 这里只保留语音客户端真正需要的那三个字段。
class TtsConfig {
  const TtsConfig({
    this.baseUrl = '',
    this.model = '',
    this.voice = '',
  });

  /// 常见音色（OpenAI /audio/speech 的 voice 取值），仅作输入提示与默认值；
  /// 实际可用音色以服务端文档为准。
  static const String defaultVoice = 'alloy';
  static const String defaultModel = 'tts-1';

  static const List<String> voicePresets = <String>[
    'alloy',
    'ash',
    'ballad',
    'coral',
    'echo',
    'fable',
    'onyx',
    'nova',
    'sage',
    'shimmer',
    'verse',
  ];

  final String baseUrl;
  final String model;

  /// 音色名；空串表示用默认音色 [defaultVoice]
  final String voice;

  /// 实际发给服务端的音色
  String get effectiveVoice =>
      voice.trim().isEmpty ? defaultVoice : voice.trim();

  bool get isConfigured =>
      baseUrl.trim().isNotEmpty && model.trim().isNotEmpty;

  TtsConfig copyWith({String? baseUrl, String? model, String? voice}) =>
      TtsConfig(
        baseUrl: baseUrl ?? this.baseUrl,
        model: model ?? this.model,
        voice: voice ?? this.voice,
      );
}
