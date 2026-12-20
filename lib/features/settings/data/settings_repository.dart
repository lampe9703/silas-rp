import 'dart:convert';

import '../../../core/prompt/prompt_builder.dart';
import '../../../core/security/secure_key_store.dart';
import '../../../core/utils/ids.dart';
import '../../../core/utils/time_utils.dart';
import 'settings_dao.dart';
import '../domain/settings_models.dart';

class SettingsRepository {
  SettingsRepository({
    required SettingsDao settingsDao,
    required ApiConfigDao apiConfigDao,
    required PricingDao pricingDao,
    required SecureKeyStore keyStore,
  })  : _settingsDao = settingsDao,
        _apiConfigDao = apiConfigDao,
        _pricingDao = pricingDao,
        _keyStore = keyStore;

  final SettingsDao _settingsDao;
  final ApiConfigDao _apiConfigDao;
  final PricingDao _pricingDao;
  final SecureKeyStore _keyStore;

  // ───────────────────────────── 应用设置 ─────────────────────────────

  AppSettings loadSettings() {
    final raw = _settingsDao.all();
    const defaults = AppSettings();

    var navOrder = defaults.navOrder;
    final navRaw = raw[SettingKeys.navOrder];
    if (navRaw != null && navRaw.isNotEmpty) {
      try {
        final decoded = jsonDecode(navRaw);
        if (decoded is List) {
          final parsed = decoded.whereType<String>().toList();
          if (parsed.length == 4 && parsed.toSet().length == 4) {
            navOrder = parsed;
          }
        }
      } catch (_) {
        // 配置损坏时回落到默认顺序
      }
    }

    return AppSettings(
      themeMode: raw[SettingKeys.themeMode] ?? defaults.themeMode,
      themeAccent: raw[SettingKeys.themeAccent] ?? defaults.themeAccent,
      themeSpot: raw[SettingKeys.themeSpot] ?? defaults.themeSpot,
      navOrder: navOrder,
      defaultApiConfigId: raw[SettingKeys.defaultApiConfigId],
      contextLimit: int.tryParse(raw[SettingKeys.contextLimit] ?? '') ??
          defaults.contextLimit,
      temperature: double.tryParse(raw[SettingKeys.temperature] ?? '') ??
          defaults.temperature,
      topP: double.tryParse(raw[SettingKeys.topP] ?? '') ?? defaults.topP,
      streamEnabled: (raw[SettingKeys.streamEnabled] ?? 'true') == 'true',
      charsPerToken: double.tryParse(raw[SettingKeys.charsPerToken] ?? '') ??
          defaults.charsPerToken,
      outputRatio: double.tryParse(raw[SettingKeys.outputRatio] ?? '') ??
          defaults.outputRatio,
      libraryViewMode:
          raw[SettingKeys.libraryViewMode] ?? defaults.libraryViewMode,
      firstPersonPrompt: raw[SettingKeys.promptFirstPerson] ?? '',
      thirdPersonPrompt: raw[SettingKeys.promptThirdPerson] ??
          _migrateThirdPerson(raw[SettingKeys.systemPrompt]),
      adultPrompt: raw[SettingKeys.promptAdult] ??
          _migrateAdult(
            raw[SettingKeys.promptJailbreak],
            raw[SettingKeys.promptNsfw],
          ),
      imageSkillPrompt: raw[SettingKeys.promptImageSkill] ?? '',
      nsfwUnlocked: (raw[SettingKeys.nsfwUnlocked] ?? 'false') == 'true',
      nsfwEnabled: (raw[SettingKeys.nsfwEnabled] ?? 'false') == 'true',
      maxReplyLength: int.tryParse(raw[SettingKeys.maxReplyLength] ?? '') ??
          defaults.maxReplyLength,
      narrativeMode: raw[SettingKeys.narrativeMode] ?? defaults.narrativeMode,
      userName: raw[SettingKeys.userName] ?? '',
      userNote: raw[SettingKeys.userNote] ?? '',
    );
  }

  void saveSettings(AppSettings settings) {
    _settingsDao.setAll(<String, String>{
      SettingKeys.themeMode: settings.themeMode,
      SettingKeys.themeAccent: settings.themeAccent,
      SettingKeys.themeSpot: settings.themeSpot,
      SettingKeys.navOrder: jsonEncode(settings.navOrder),
      if (settings.defaultApiConfigId != null)
        SettingKeys.defaultApiConfigId: settings.defaultApiConfigId!,
      SettingKeys.contextLimit: '${settings.contextLimit}',
      SettingKeys.temperature: '${settings.temperature}',
      SettingKeys.topP: '${settings.topP}',
      SettingKeys.streamEnabled: '${settings.streamEnabled}',
      SettingKeys.charsPerToken: '${settings.charsPerToken}',
      SettingKeys.outputRatio: '${settings.outputRatio}',
      SettingKeys.libraryViewMode: settings.libraryViewMode,
      SettingKeys.promptFirstPerson: settings.firstPersonPrompt,
      SettingKeys.promptThirdPerson: settings.thirdPersonPrompt,
      SettingKeys.promptAdult: settings.adultPrompt,
      SettingKeys.promptImageSkill: settings.imageSkillPrompt,
      SettingKeys.nsfwUnlocked: '${settings.nsfwUnlocked}',
      SettingKeys.nsfwEnabled: '${settings.nsfwEnabled}',
      SettingKeys.maxReplyLength: '${settings.maxReplyLength}',
      SettingKeys.narrativeMode: settings.narrativeMode,
      SettingKeys.userName: settings.userName,
      SettingKeys.userNote: settings.userNote,
    });
  }

  /// 老版本只有一份全局提示词，且它是**风格层**——人称契约是代码另外硬拼的。
  /// 直接搬过去会让人称契约丢掉（不替用户做决定、不跳角色这些），
  /// 所以把第三人称的契约补在它前面，和改动前的实际请求保持一致。
  static String _migrateThirdPerson(String? legacy) {
    final text = (legacy ?? '').trim();
    if (text.isEmpty) return '';
    return '${PromptBuilder.authorContract}\n\n$text';
  }

  /// 旧版把成人向拆成「越狱协议」和「内容尺度」两段，现在合成一份。
  /// 迁移时按原顺序拼起来（破限在前、尺度在后），和改动前的注入顺序一致。
  static String _migrateAdult(String? jailbreak, String? nsfw) {
    final a = (jailbreak ?? '').trim();
    final b = (nsfw ?? '').trim();
    if (a.isEmpty && b.isEmpty) return '';
    if (a.isEmpty) return b;
    if (b.isEmpty) return a;
    return '$a\n\n$b';
  }

  String? rawSetting(String key) => _settingsDao.get(key);

  void setRaw(String key, String value) => _settingsDao.set(key, value);

  void removeRaw(String key) => _settingsDao.remove(key);

  // ───────────────────────────── API 配置 ─────────────────────────────

  /// 全部 API 配置（对话模型 + 生图模型）。读之前先做一次旧生图配置迁移。
  List<ApiConfig> apiConfigs() {
    _migrateLegacyImageConfig();
    return _apiConfigDao.list();
  }

  /// 只取对话模型（聊天、默认配置、描述模型选择用）
  List<ApiConfig> chatApiConfigs() =>
      apiConfigs().where((c) => c.kind == ApiConfig.kindChat).toList();

  /// 只取生图模型（生图工作台用）
  List<ApiConfig> imageApiConfigs() =>
      apiConfigs().where((c) => c.isImage).toList();

  /// 只取语音模型（朗读用）
  List<ApiConfig> ttsApiConfigs() =>
      apiConfigs().where((c) => c.isTts).toList();

  /// v18 一次性迁移：把 v17 时代存在 app_settings raw 键里的独立生图配置
  /// 搬进 api_configs（kind = image）。Key 仍用原来的 keyRef，已存的 Key 直接可用。
  void _migrateLegacyImageConfig() {
    const kBase = 'image_api_base_url';
    const kModel = 'image_api_model';
    const kSize = 'image_api_size';
    final baseUrl = (_settingsDao.get(kBase) ?? '').trim();
    final model = (_settingsDao.get(kModel) ?? '').trim();
    final size = (_settingsDao.get(kSize) ?? '').trim();
    if (baseUrl.isEmpty && model.isEmpty) return;
    final hasImage = _apiConfigDao.list().any((c) => c.isImage);
    if (!hasImage && baseUrl.isNotEmpty && model.isNotEmpty) {
      final now = nowMs();
      _apiConfigDao.save(ApiConfig(
        id: newId(),
        name: '生图模型',
        baseUrl: baseUrl,
        model: model,
        keyRef: 'image_api_key',
        kind: ApiConfig.kindImage,
        imageSize: size.isEmpty ? '1024x1024' : size,
        createdAt: now,
        updatedAt: now,
      ));
    }
    _settingsDao.remove(kBase);
    _settingsDao.remove(kModel);
    _settingsDao.remove(kSize);
  }

  ApiConfig? apiConfig(String id) => _apiConfigDao.byId(id);

  ApiConfig? defaultApiConfig() => _apiConfigDao.defaultConfig();

  /// 保存配置。[plainApiKey] 非空时写入安全存储，数据库只留 keyRef。
  Future<ApiConfig> saveApiConfig(ApiConfig config,
      {String? plainApiKey}) async {
    var keyRef = config.keyRef;
    if (keyRef.isEmpty) {
      keyRef = 'api_key_${config.id}';
    }
    if (plainApiKey != null && plainApiKey.isNotEmpty) {
      await _keyStore.write(keyRef, plainApiKey);
    }
    final now = nowMs();
    // 只有对话模型能当「默认对话模型」：生图 / 语音模型即使带上了默认标记也强制清掉
    final saved = config.kind != ApiConfig.kindChat
        ? config.copyWith(keyRef: keyRef, updatedAt: now, isDefault: false)
        : config.copyWith(keyRef: keyRef, updatedAt: now);
    // 先让位再写入：新配置勾了「设为默认」时，旧默认必须先取消，
    // 否则 upsert 会撞上「同时只能有一个默认」的唯一索引直接报错。
    if (saved.isDefault) {
      _apiConfigDao.clearDefaultExcept(saved.id);
    }
    _apiConfigDao.save(saved);
    if (saved.isDefault) {
      _apiConfigDao.setDefault(saved.id);
    }
    return saved;
  }

  Future<String> apiKey(ApiConfig config) async {
    if (config.keyRef.isEmpty) return '';
    final value = await _keyStore.read(config.keyRef);
    return value ?? '';
  }

  Future<void> deleteApiConfig(ApiConfig config) async {
    _apiConfigDao.delete(config.id);
    if (config.keyRef.isNotEmpty) {
      await _keyStore.delete(config.keyRef);
    }
  }

  void setDefaultApiConfig(String id) => _apiConfigDao.setDefault(id);

  ApiConfig newApiConfigTemplate() {
    final now = nowMs();
    final id = newId();
    return ApiConfig(
      id: id,
      name: '',
      baseUrl: 'https://api.openai.com/v1',
      model: 'gpt-4o-mini',
      keyRef: 'api_key_$id',
      createdAt: now,
      updatedAt: now,
    );
  }

  // ───────────────────────────── 单价 ─────────────────────────────

  List<ModelPricing> pricings() => _pricingDao.list();

  ModelPricing? resolvePricing(String model) => _pricingDao.resolve(model);

  void savePricing({
    required String pattern,
    required int inputPer1M,
    required int outputPer1M,
    String currency = 'USD',
  }) =>
      _pricingDao.save(
        pattern: pattern,
        inputPer1M: inputPer1M,
        outputPer1M: outputPer1M,
        currency: currency,
      );

  void deletePricing(String id) => _pricingDao.delete(id);

  Future<void> clearAllSecrets() => _keyStore.deleteAll();
}
