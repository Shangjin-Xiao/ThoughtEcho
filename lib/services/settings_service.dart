import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/release_highlights.dart';
import '../models/ai_model_metadata.dart';
import '../models/ai_settings.dart';
import '../models/ai_task.dart';
import '../models/anniversary_participation.dart';
import '../models/app_settings.dart';
import '../models/multi_ai_settings.dart'; // 新增 MultiAISettings 导入
import '../models/local_ai_settings.dart'; // 新增 LocalAISettings 导入
import '../models/thoughter_entry.dart'; // 新增 ThoughterPageMode

import 'package:thoughtecho/utils/app_logger.dart';
import 'package:thoughtecho/services/api_key_manager.dart';
import 'package:thoughtecho/utils/aptabase_helper.dart';
import 'package:thoughtecho/utils/sentry_database_tracing.dart';
import 'package:thoughtecho/utils/sentry_helper.dart';
import 'package:thoughtecho/utils/sentry_network_tracing.dart';

import '../utils/ai_language_resolver.dart';
import '../utils/lww_utils.dart';

import '../services/app_preferences_service.dart';
import '../theme/theme_style.dart';
import '../theme/app_theme.dart';
import 'biometric_service.dart';
import 'excerpt_intent_service.dart';
import 'location_service.dart';
import 'smart_push_service.dart';

class SettingsService extends ChangeNotifier {
  static const ExcerptIntentService _excerptIntentService =
      ExcerptIntentService();
  static const String _recentCitiesKey = 'recent_cities_json_v1';
  static const int _maxRecentCities = 8;
  static const String _aiSettingsKey = 'ai_settings';
  static const String _multiAiSettingsKey = 'multi_ai_settings'; // 新增
  static const String _localAiSettingsKey = 'local_ai_settings'; // 新增本地AI设置
  static const String _appSettingsKey = 'app_settings';
  static const String _exploreAiAssistantModeKey = 'explore_ai_assistant_mode';
  static const String _exploreSelectedPeriodKey = 'explore_selected_period';
  static const String _noteAiAssistantModeKey = 'note_ai_assistant_mode';
  static const String _themeModeKey = 'theme_mode';
  // 旧Key，用于迁移检查，迁移完成后可以考虑移除
  static const String _databaseMigrationCompleteKey =
      'database_migration_complete';
  // 新Key，表示初始数据库设置（包括首次创建或升级）是否已在引导流程中完成
  static const String _initialDatabaseSetupCompleteKey =
      'initial_database_setup_complete';
  // 使用应用安装标记替代版本号
  static const String _appInstalledKey = 'app_installed_v2';
  static const String _appUpgradedKey = 'app_upgraded_v2';

  /// 「这台设备还欠一次 AI 功能自动开启」。首次安装时种下，真正自动开启之后清掉。
  ///
  /// 判据不能只看 `hasCompletedOnboarding()`：新用户很多是走完引导、之后才去
  /// 设置页配 AI 服务的，那时引导已经完成，自动开启就再也轮不到他。用一次性标记
  /// 记住「这台设备是新装且还没自动开过」，配好 AI 的那一刻不管在哪都能生效。
  ///
  /// 只在首次安装时种：老用户没有这个键，行为完全不变——尤其不会把他自己关掉的
  /// 周期报告 AI 洞察在下次保存 AI 设置时又打开。
  static const String _aiAutoEnablePendingKey = 'ai_auto_enable_pending_v1';
  final SharedPreferences _prefs; // 保留以支持数据迁移
  final AppPreferencesService _mmkv =
      AppPreferencesService(); // 使用 KV 首选项服务作为主要存储
  Completer<void>? _saveMultiAiLock;
  AISettings _aiSettings = AISettings(apiKey: '');
  AppSettings _appSettings = AppSettings.defaultSettings();
  ThemeMode _themeMode = ThemeMode.system;
  MultiAISettings _multiAISettings = const MultiAISettings(); // 新增多provider设置
  LocalAISettings _localAISettings =
      LocalAISettings.defaultSettings(); // 新增本地AI设置

  // 迁移标志，只执行一次数据迁移
  static const String _migrationCompleteKey = 'mmkv_migration_complete';

  static const String _lastVersionKey = 'lastVersion';
  static const String _deviceIdKey = 'device_id_v1'; // 新增：设备唯一ID缓存键
  static const String _syncSkipConfirmKey = 'sync_skip_confirm';
  static const String _syncDefaultIncludeMediaKey =
      'sync_default_include_media';
  AISettings get aiSettings => _aiSettings;
  AppSettings get appSettings => _appSettings;
  ThemeMode get themeMode => _themeMode;
  MultiAISettings get multiAISettings => _multiAISettings; // 新增getter
  LocalAISettings get localAISettings => _localAISettings; // 新增本地AI设置getter
  static const String _dontShowAgentExperimentalNoticeKey =
      'dont_show_agent_experimental_notice';

  /// 用户最后一次看过更新说明时的版本号。
  ///
  /// 存版本号而不是「看过没有」的布尔：布尔答不了「他上次用的是哪一版」，
  /// 跨版本升级（3.6.5 直接升到 4.1.0）时就没法把中间几版的内容一起补上。
  static const String _lastSeenReleaseVersionKey = 'last_seen_release_version';

  bool get syncSkipConfirm => _mmkv.getBool(_syncSkipConfirmKey) ?? false;
  bool get syncDefaultIncludeMedia =>
      _mmkv.getBool(_syncDefaultIncludeMediaKey) ?? true;
  bool get dontShowAgentExperimentalNotice =>
      _mmkv.getBool(_dontShowAgentExperimentalNoticeKey) ?? false;

  Future<void> setDontShowAgentExperimentalNotice(bool value) async {
    await _mmkv.setBool(_dontShowAgentExperimentalNoticeKey, value);
    notifyListeners();
  }

  /// Thoughter 长期记忆开关。默认开启。
  ///
  /// 关闭只停止读写，**不清空已有记忆**——关开关和删数据是两件事，清空必须由
  /// 用户在设置页显式触发。
  static const String _agentMemoryEnabledKey = 'agent_memory_enabled';
  static const String _dreamingEnabledKey = 'dreaming_enabled';
  static const String _dreamingOnIdleEnabledKey = 'dreaming_on_idle_enabled';
  static const String _dreamingAfterInsightEnabledKey =
      'dreaming_after_insight_enabled';

  /// 「Thoughter 会记住你的偏好」这条一次性说明是否显示过。
  static const String _agentMemoryNoticeShownKey = 'agent_memory_notice_shown';

  /// Thoughter 联网访问（web_search / web_fetch）独立总开关。默认开启。
  static const String _agentWebAccessEnabledKey = 'agent_web_access_enabled';

  /// Thoughter 正式版引导当前版本号；小于此版本时展示新/旧用户分流引导。
  static const int currentThoughterOnboardingVersion = 1;
  static const String _thoughterOnboardingVersionKey =
      'thoughter_onboarding_version';

  /// 用户希望 Thoughter 称呼自己的名字。用户在设置里显式填写，
  /// 作为画像块里的 identity 行注入；只存本机，不进备份与同步。
  static const String _userNicknameKey = 'user_nickname';

  bool get agentMemoryEnabled => _mmkv.getBool(_agentMemoryEnabledKey) ?? true;

  int _agentMemoryGeneration = 0;
  Future<void>? _agentMemoryPolicyLock;

  /// 后台提取开始时记录这一代；关闭、重新开启或清空后，旧结果不得写回。
  int get agentMemoryGeneration => _agentMemoryGeneration;

  void invalidateAgentMemoryCaptures() => _agentMemoryGeneration++;

  /// 将后台记忆写入、开关持久化和清空串行化，守卫覆盖完整 SQLite commit。
  Future<T> withAgentMemoryPolicy<T>(Future<T> Function() action) async {
    final previous = _agentMemoryPolicyLock;
    final completion = Completer<void>();
    _agentMemoryPolicyLock = completion.future;
    try {
      if (previous != null) await previous;
      return await action();
    } finally {
      // 失败仍传给调用方，但不能让后续的隐私操作一起失败。
      completion.complete();
      if (identical(_agentMemoryPolicyLock, completion.future)) {
        _agentMemoryPolicyLock = null;
      }
    }
  }

  /// 写入失败时抛出：这个开关的默认值是 true，静默失败会让用户以为已经关掉，
  /// 下次启动却发现记忆还在读写——隐私开关不能糊弄过去。
  Future<void> setAgentMemoryEnabled(bool value) {
    invalidateAgentMemoryCaptures();
    return withAgentMemoryPolicy(() => _saveAgentMemoryEnabled(value));
  }

  Future<void> _saveAgentMemoryEnabled(bool value) async {
    final success = await _mmkv.setBool(_agentMemoryEnabledKey, value);
    if (!success) {
      AppLogger.e(
        'Thoughter 记忆开关保存失败：MMKV setBool 返回 false（value=$value）',
        source: 'SettingsService',
      );
      throw StateError('保存 Thoughter 记忆开关失败');
    }
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'agent_memory',
      'enabled': value,
    });
    notifyListeners();
  }

  /// Thoughter 联网访问总开关。默认开启。
  bool get agentWebAccessEnabled =>
      _mmkv.getBool(_agentWebAccessEnabledKey) ?? true;

  /// 写入失败时抛出：联网访问属于隐私开关，不能静默吞掉失败。
  Future<void> setAgentWebAccessEnabled(bool value) async {
    final success = await _mmkv.setBool(_agentWebAccessEnabledKey, value);
    if (!success) {
      AppLogger.e(
        'Thoughter 联网访问开关保存失败：MMKV setBool 返回 false（value=$value）',
        source: 'SettingsService',
      );
      throw StateError('保存 Thoughter 联网访问开关失败');
    }
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'agent_web_access',
      'enabled': value,
    });
    notifyListeners();
  }

  /// 用户已完成的 Thoughter 引导版本号（0 表示尚未完成正式版引导）。
  int get thoughterOnboardingVersion =>
      _mmkv.getInt(_thoughterOnboardingVersionKey) ?? 0;

  bool get hasCompletedThoughterOnboarding =>
      thoughterOnboardingVersion >= currentThoughterOnboardingVersion;

  Future<void> setThoughterOnboardingVersion(int version) async {
    final success = await _mmkv.setInt(_thoughterOnboardingVersionKey, version);
    if (!success) {
      AppLogger.e(
        'Thoughter 引导版本保存失败：MMKV setInt 返回 false（version=$version）',
        source: 'SettingsService',
      );
      throw StateError('保存 Thoughter 引导版本失败');
    }
    notifyListeners();
  }

  /// Dreaming 总开关。默认开启，但只有长期记忆开启时才会生效。
  bool get dreamingEnabled => _mmkv.getBool(_dreamingEnabledKey) ?? true;

  Future<void> setDreamingEnabled(bool value) async {
    final success = await _mmkv.setBool(_dreamingEnabledKey, value);
    if (!success) {
      AppLogger.e(
        'Dreaming 开关保存失败：MMKV setBool 返回 false（value=$value）',
        source: 'SettingsService',
      );
      throw StateError('保存 Dreaming 开关失败');
    }
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'dreaming',
      'enabled': value,
    });
    notifyListeners();
  }

  /// 应用启动空闲时是否允许 Dreaming 自动整理画像。
  bool get dreamingOnIdleEnabled =>
      _mmkv.getBool(_dreamingOnIdleEnabledKey) ?? true;

  Future<void> setDreamingOnIdleEnabled(bool value) async {
    final success = await _mmkv.setBool(_dreamingOnIdleEnabledKey, value);
    if (!success) {
      AppLogger.e(
        'Dreaming 空闲整理开关保存失败：MMKV setBool 返回 false（value=$value）',
        source: 'SettingsService',
      );
      throw StateError('保存 Dreaming 空闲整理开关失败');
    }
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'dreaming_on_idle',
      'enabled': value,
    });
    notifyListeners();
  }

  /// 周期洞察保存后是否允许 Dreaming 自动继续整理画像。
  bool get dreamingAfterInsightEnabled =>
      _mmkv.getBool(_dreamingAfterInsightEnabledKey) ?? true;

  Future<void> setDreamingAfterInsightEnabled(bool value) async {
    final success = await _mmkv.setBool(_dreamingAfterInsightEnabledKey, value);
    if (!success) {
      AppLogger.e(
        'Dreaming 洞察后整理开关保存失败：MMKV setBool 返回 false（value=$value）',
        source: 'SettingsService',
      );
      throw StateError('保存 Dreaming 洞察后整理开关失败');
    }
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'dreaming_after_insight',
      'enabled': value,
    });
    notifyListeners();
  }

  String get userNickname => _mmkv.getString(_userNicknameKey) ?? '';

  Set<String> Function()? _identityAliasesProvider;

  /// 注册由长期记忆（AgentMemoryService）提供的活跃 identity 别名提供者。
  ///
  /// 依赖装配阶段可传 `notify: false`，仅绑定回调而不触发多余的全局设置重建。
  void setIdentityAliasesProvider(
    Set<String> Function()? provider, {
    bool notify = true,
  }) {
    _identityAliasesProvider = provider;
    if (notify) {
      notifyListeners();
    }
  }

  /// 长期记忆的别名集合变化后由 AgentMemoryService 调用，触发依赖 userAliases 的重建。
  void refreshIdentityAliases() {
    notifyListeners();
  }

  /// 获取代表用户自身的全部署名别名集合（包含用户称呼、默认作者与长期记忆画像中的活跃身份别名）。
  Set<String> get userAliases {
    final aliases = <String>{};
    final nick = userNickname.trim();
    if (nick.isNotEmpty) aliases.add(nick);
    final author = defaultAuthor?.trim();
    if (author != null && author.isNotEmpty) aliases.add(author);
    if (agentMemoryEnabled) {
      final memoryAliases = _identityAliasesProvider?.call();
      if (memoryAliases != null && memoryAliases.isNotEmpty) {
        aliases.addAll(memoryAliases);
      }
    }
    return aliases;
  }

  /// 写入失败时抛出：静默失败会让用户以为称呼已生效，对话里却一直没有。
  Future<void> setUserNickname(String value) async {
    final success = await _mmkv.setString(_userNicknameKey, value.trim());
    if (!success) {
      AppLogger.e(
        '用户称呼保存失败：MMKV setString 返回 false',
        source: 'SettingsService',
      );
      throw StateError('保存用户称呼失败');
    }
    notifyListeners();
  }

  /// 上次成功完成后台归纳（Dreaming）的时间，毫秒时间戳。
  ///
  /// 只在**成功写入记忆后**推进：失败不推进，下个周期自然重试；这样"最小间隔"
  /// 限的是成功次数，而不是把一次网络抖动也算成一轮。
  static const String _lastDreamingAtKey = 'agent_memory_last_dreaming_at';

  DateTime? get lastDreamingAt {
    final raw = _mmkv.getInt(_lastDreamingAtKey);
    if (raw == null || raw <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(raw);
  }

  /// 写入失败只记日志、不抛：它是一个节流用的时间戳，写丢了最坏结果是下次
  /// 洞察时多跑一轮归纳，不值得把调用方的流程打断。传入 null 表示重置/清除。
  Future<void> setLastDreamingAt(DateTime? value) async {
    final bool success;
    if (value == null) {
      success = await _mmkv.remove(_lastDreamingAtKey);
    } else {
      success = await _mmkv.setInt(
        _lastDreamingAtKey,
        value.millisecondsSinceEpoch,
      );
    }
    if (!success) {
      AppLogger.w(
        'Dreaming 时间戳保存失败：MMKV 操作返回 false',
        source: 'SettingsService',
      );
      return;
    }
    notifyListeners();
  }

  bool get agentMemoryNoticeShown =>
      _mmkv.getBool(_agentMemoryNoticeShownKey) ?? false;

  /// 写入失败时抛出，让调用方能记一笔——否则用户每次进 Thoughter 都会被同一条
  /// 提示拦住，而没有任何线索。
  Future<void> setAgentMemoryNoticeShown(bool value) async {
    final success = await _mmkv.setBool(_agentMemoryNoticeShownKey, value);
    if (!success) {
      throw StateError('保存 Thoughter 记忆提示已读标记失败');
    }
    notifyListeners();
  }

  /// 获取最近选择的城市历史列表
  List<CityInfo> get recentCities {
    final raw = _mmkv.getString(_recentCitiesKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final List<dynamic> list = json.decode(raw);
      return list
          .map((item) => CityInfo.fromJson(Map<String, dynamic>.from(item)))
          .toList();
    } catch (e) {
      logDebug('解析最近选择城市失败: $e');
      return const [];
    }
  }

  /// 添加最近选择的城市（置顶且去重，最多保留8条）
  Future<void> addRecentCity(CityInfo city) async {
    final current = List<CityInfo>.from(recentCities);
    current.removeWhere(
      (c) => c.name == city.name && c.country == city.country,
    );
    current.insert(0, city);
    if (current.length > _maxRecentCities) {
      current.removeRange(_maxRecentCities, current.length);
    }
    final jsonString = json.encode(current.map((c) => c.toJson()).toList());
    await _mmkv.setString(_recentCitiesKey, jsonString);
    notifyListeners();
  }

  /// 删除单条最近选择城市
  Future<void> removeRecentCity(CityInfo city) async {
    final current = List<CityInfo>.from(recentCities);
    current.removeWhere(
      (c) => c.name == city.name && c.country == city.country,
    );
    final jsonString = json.encode(current.map((c) => c.toJson()).toList());
    await _mmkv.setString(_recentCitiesKey, jsonString);
    notifyListeners();
  }

  /// 清空最近选择城市历史
  Future<void> clearRecentCities() async {
    await _mmkv.remove(_recentCitiesKey);
    notifyListeners();
  }

  /// 用户最后一次看过更新说明时的版本号，读不到时给一个兜底基线。
  ///
  /// 这个字段是 4.0.0 才加的，所以**存量用户第一次升上来一定读不到值**，
  /// 必须从别处推。唯一可用的线索是 [AppSettings.sentryDisclosureShown]：
  /// 它为 true 说明用户见过 3.7.0 才有的崩溃诊断披露，即至少用过 3.7.0；
  /// 为 false 则按比任何登记条目都旧处理，把内容全部补给他。
  ///
  /// 推导只发生一次——[ReleaseNotesPage.checkAndShow] 看完就会落盘真实版本号。
  /// 边界情况是装了 3.7.0 之后从没打开过首页的用户会多看一句诊断说明，
  /// 相比漏掉隐私告知，这个方向的误差是可接受的那一边。
  String get lastSeenReleaseVersion {
    final stored = _mmkv.getString(_lastSeenReleaseVersionKey);
    if (stored != null && stored.isNotEmpty) return stored;
    return _appSettings.sentryDisclosureShown
        ? ReleaseHighlights.sentryDisclosureVersion
        : ReleaseHighlights.earliestVersion;
  }

  /// 写失败不抛：最坏结果是下次冷启动再展示一遍更新说明，不值得打断启动流程，
  /// 但要留下日志，否则「每次启动都弹」会查不到原因。
  ///
  /// **异常也要按写失败处理**：`MMKVService.setString` 重试三次后是 `rethrow`，
  /// 而这个方法挂在首页启动路径上（[ReleaseNotesPage.checkAndShow]），
  /// 让它抛出去等于用一次记账失败换掉整个启动检查。
  Future<void> setLastSeenReleaseVersion(String version) async {
    // 每次冷启动都会调一次（见 ReleaseNotesPage.checkAndShow），值没变就别写、
    // 更别通知——否则每次启动都要白白重建一遍所有监听者。
    if (_mmkv.getString(_lastSeenReleaseVersionKey) == version) return;

    if (!await _writeLastSeenReleaseVersion(version)) return;
    notifyListeners();
  }

  /// 落盘已读版本，失败与异常都只记日志。返回是否写成功。
  ///
  /// 首次安装分支（[_loadSettings]）也走它：那里原来写的是 `setBool`（内部吞异常），
  /// 换成会 rethrow 的 `setString` 之后，不接住就等于让一次写失败掀掉整个设置加载。
  Future<bool> _writeLastSeenReleaseVersion(String version) async {
    try {
      final success = await _mmkv.setString(
        _lastSeenReleaseVersionKey,
        version,
      );
      if (!success) {
        AppLogger.w(
          '更新说明已读版本保存失败：MMKV setString 返回 false（version=$version）',
          source: 'SettingsService',
        );
      }
      return success;
    } catch (e, stackTrace) {
      AppLogger.w(
        '更新说明已读版本保存异常（version=$version）',
        error: e,
        stackTrace: stackTrace,
        source: 'SettingsService',
      );
      return false;
    }
  }

  ThoughterPageMode get exploreAiAssistantMode =>
      AIAssistantPageModeStorage.fromStorage(
        _mmkv.getString(_exploreAiAssistantModeKey),
      ) ??
      ThoughterPageMode.chat;

  ThoughterPageMode get noteAiAssistantMode =>
      AIAssistantPageModeStorage.fromStorage(
        _mmkv.getString(_noteAiAssistantModeKey),
      ) ??
      ThoughterPageMode.noteChat;

  // 周期报告洞察是否使用AI（流式）
  bool get reportInsightsUseAI => _appSettings.reportInsightsUseAI;
  Future<void> setReportInsightsUseAI(bool enabled) async {
    _appSettings = _appSettings.copyWith(reportInsightsUseAI: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'report_insights_ai',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 今日思考是否使用AI（默认开启）
  bool get todayThoughtsUseAI => _appSettings.todayThoughtsUseAI;
  Future<void> setTodayThoughtsUseAI(bool enabled) async {
    _appSettings = _appSettings.copyWith(todayThoughtsUseAI: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'today_thoughts_ai',
      'enabled': enabled,
    });
    notifyListeners();
  }

  Future<void> setExploreAiAssistantMode(ThoughterPageMode mode) async {
    await _mmkv.setString(_exploreAiAssistantModeKey, mode.storageValue);
    notifyListeners();
  }

  Future<void> setNoteAiAssistantMode(ThoughterPageMode mode) async {
    await _mmkv.setString(_noteAiAssistantModeKey, mode.storageValue);
    notifyListeners();
  }

  /// 探索页选中的周期类型（'week', 'month', 'year'），记住用户上次的选择。
  String get exploreSelectedPeriod {
    final period = _mmkv.getString(_exploreSelectedPeriodKey);
    if (period == 'month' || period == 'year' || period == 'week') {
      return period!;
    }
    return 'week';
  }

  Future<void> setExploreSelectedPeriod(String period) async {
    if (period != 'week' && period != 'month' && period != 'year') return;
    await _mmkv.setString(_exploreSelectedPeriodKey, period);
    notifyListeners();
  }

  // 是否启用 Sentry 诊断与性能上报
  bool get sentryEnabled => _appSettings.sentryEnabled;
  Future<void> setSentryEnabled(bool enabled) async {
    _appSettings = _appSettings.copyWith(sentryEnabled: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    SentryDatabaseTracing.configure(enabled: enabled);
    SentryNetworkTracing.configure(enabled: enabled);
    SentryHelper.startIfEnabled(enabled);
    // 只上报开关状态布尔值，不涉及任何诊断内容。
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'sentry',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 是否启用匿名功能改进统计（Aptabase）
  bool get telemetryEnabled => _appSettings.telemetryEnabled;
  // 注意：这里故意不上报开关事件——上报通道本身就是这个开关，
  // 关掉时事件发不出去，开时报一条「开启了统计」也没有产品意义。
  Future<void> setTelemetryEnabled(bool enabled) async {
    _appSettings = _appSettings.copyWith(telemetryEnabled: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    await AptabaseHelper.configure(enabled: enabled);
    notifyListeners();
  }

  // Sentry 错误日志上报提示弹窗是否已显示过
  bool get sentryDisclosureShown => _appSettings.sentryDisclosureShown;
  Future<void> setSentryDisclosureShown(bool shown) async {
    _appSettings = _appSettings.copyWith(sentryDisclosureShown: shown);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  int get trashRetentionDays => _appSettings.trashRetentionDays;
  String? get trashRetentionLastModified =>
      _appSettings.trashRetentionLastModified;

  Future<void> setTrashRetentionDays(int days, {DateTime? modifiedAt}) async {
    final normalizedDays = AppSettings.normalizeTrashRetentionDays(days);
    final modified = (modifiedAt ?? DateTime.now()).toUtc().toIso8601String();
    _appSettings = _appSettings.copyWith(
      trashRetentionDays: normalizedDays,
      trashRetentionLastModified: modified,
    );
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    // 上报归一化后的档位（7/30/90），时间戳不上传。
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'select_setting',
      'setting': 'trash_retention_days',
      'value': normalizedDays,
    });
    notifyListeners();
  }

  Future<bool> applyIncomingTrashSettings(
    Map<String, dynamic>? incoming,
  ) async {
    if (incoming == null) {
      return false;
    }

    if (!incoming.containsKey('retention_days')) {
      return false;
    }

    final dynamic rawDays = incoming['retention_days'];
    int? parsedDays;
    if (rawDays is int) {
      parsedDays = rawDays;
    } else if (rawDays is num) {
      if (rawDays != rawDays.toInt()) {
        logWarning('忽略非整数的回收站保留期: $rawDays', source: 'SettingsService');
        return false;
      }
      parsedDays = rawDays.toInt();
    } else if (rawDays is String) {
      parsedDays = int.tryParse(rawDays);
    }

    if (parsedDays == null) {
      return false;
    }

    if (!AppSettings.allowedTrashRetentionDays.contains(parsedDays)) {
      logWarning('忽略非法的回收站保留期: $parsedDays', source: 'SettingsService');
      return false;
    }

    final incomingDays = AppSettings.normalizeTrashRetentionDays(parsedDays);
    final incomingLastModified = incoming['last_modified']?.toString();
    String? normalizedIncomingTimestamp;
    if (incomingLastModified != null && incomingLastModified.isNotEmpty) {
      if (!LWWUtils.isValidTimestamp(incomingLastModified)) {
        logWarning(
          '忽略无效的回收站保留期时间戳: $incomingLastModified',
          source: 'SettingsService',
        );
        return false;
      }
      normalizedIncomingTimestamp = LWWUtils.normalizeTimestamp(
        incomingLastModified,
      );
    } else {
      // 输入无时间戳：只有本地也无时间戳时才接受（直接赋值），否则跳过
      final localLastModified = _appSettings.trashRetentionLastModified;
      final hasLocalTimestamp =
          localLastModified != null && localLastModified.isNotEmpty;
      if (hasLocalTimestamp) {
        // 本地有时间戳，远端无时间戳 → 跳过导入
        return false;
      }
      // 本地也无时间戳 → 直接接受输入值，不设置时间戳
      _appSettings = _appSettings.copyWith(trashRetentionDays: incomingDays);
      await _mmkv.setString(
        _appSettingsKey,
        json.encode(_appSettings.toJson()),
      );
      notifyListeners();
      return true;
    }

    final decision = LWWDecisionMaker.makeDecision(
      localTimestamp: _appSettings.trashRetentionLastModified,
      remoteTimestamp: normalizedIncomingTimestamp,
    );

    if (!decision.shouldUseRemote) {
      return false;
    }

    _appSettings = _appSettings.copyWith(
      trashRetentionDays: incomingDays,
      trashRetentionLastModified: normalizedIncomingTimestamp,
    );
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
    return true;
  }

  // 折叠时优先显示加粗内容
  bool get prioritizeBoldContentInCollapse =>
      _appSettings.prioritizeBoldContentInCollapse;
  Future<void> setPrioritizeBoldContentInCollapse(bool enabled) async {
    _appSettings = _appSettings.copyWith(
      prioritizeBoldContentInCollapse: enabled,
    );
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'prioritize_bold_content',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 是否显示心形按钮
  bool get showFavoriteButton => _appSettings.showFavoriteButton;
  Future<void> setShowFavoriteButton(bool enabled) async {
    _appSettings = _appSettings.copyWith(showFavoriteButton: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'show_favorite_button',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 首页卡片开关（至少保留一张开启）
  Future<void> _homeCardSettingsWriteChain = Future<void>.value();

  Future<T> _enqueueHomeCardSettingsUpdate<T>(Future<T> Function() action) {
    final next = _homeCardSettingsWriteChain.then((_) => action());
    _homeCardSettingsWriteChain = next.then(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return next;
  }

  bool get homeMemoryCardEnabled => _appSettings.homeMemoryCardEnabled;
  bool get homeDailyQuoteCardEnabled => _appSettings.homeDailyQuoteCardEnabled;

  Future<bool> setHomeMemoryCardEnabled(bool enabled) {
    return _enqueueHomeCardSettingsUpdate(() async {
      if (!enabled && !_appSettings.homeDailyQuoteCardEnabled) {
        return false;
      }
      final nextSettings = _appSettings.copyWith(
        homeMemoryCardEnabled: enabled,
      );
      final saved = await _mmkv.setString(
        _appSettingsKey,
        json.encode(nextSettings.toJson()),
      );
      if (!saved) {
        throw StateError('Failed to persist homeMemoryCardEnabled');
      }
      _appSettings = nextSettings;
      AptabaseHelper.trackEvent('feature_used', {
        'action': 'toggle_setting',
        'setting': 'home_memory_card',
        'enabled': enabled,
      });
      notifyListeners();
      return true;
    });
  }

  Future<bool> setHomeDailyQuoteCardEnabled(bool enabled) {
    return _enqueueHomeCardSettingsUpdate(() async {
      if (!enabled && !_appSettings.homeMemoryCardEnabled) {
        return false;
      }
      final nextSettings = _appSettings.copyWith(
        homeDailyQuoteCardEnabled: enabled,
      );
      final saved = await _mmkv.setString(
        _appSettingsKey,
        json.encode(nextSettings.toJson()),
      );
      if (!saved) {
        throw StateError('Failed to persist homeDailyQuoteCardEnabled');
      }
      _appSettings = nextSettings;
      AptabaseHelper.trackEvent('feature_used', {
        'action': 'toggle_setting',
        'setting': 'home_daily_quote_card',
        'enabled': enabled,
      });
      notifyListeners();
      return true;
    });
  }

  Future<void> _notifyDailyQuoteSourceChanged() async {
    try {
      await _mmkv.remove('smart_push_last_daily_quote');
      await _mmkv.remove('smart_push_last_daily_quote_date');
    } catch (_) {}
    final pushInstance = SmartPushService.currentInstance;
    if (pushInstance != null) {
      unawaited(pushInstance.handleDailyQuoteSourceSettingsChanged());
    }
  }

  // 是否仅使用本地笔记作为一言
  bool get useLocalQuotesOnly => _appSettings.useLocalQuotesOnly;
  Future<void> setUseLocalQuotesOnly(bool enabled) async {
    final changed = _appSettings.useLocalQuotesOnly != enabled;
    _appSettings = _appSettings.copyWith(useLocalQuotesOnly: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    if (changed) {
      await _notifyDailyQuoteSourceChanged();
    }
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'local_quotes_only',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 每日一言 provider
  String get dailyQuoteProvider => _appSettings.dailyQuoteProvider;
  Future<void> setDailyQuoteProvider(String provider) async {
    final changed = _appSettings.dailyQuoteProvider != provider;
    _appSettings = _appSettings.copyWith(dailyQuoteProvider: provider);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    if (changed) {
      await _notifyDailyQuoteSourceChanged();
    }
    // provider 来自预设下拉选项（固定枚举），不是用户自由输入，可上报。
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'select_setting',
      'setting': 'daily_quote_provider',
      'value': provider,
    });
    notifyListeners();
  }

  // API Ninjas 分类选择
  List<String> get apiNinjasCategories => _appSettings.apiNinjasCategories;
  Future<void> setApiNinjasCategories(List<String> categories) async {
    final prevSorted = List<String>.from(_appSettings.apiNinjasCategories)
      ..sort();
    final nextSorted = List<String>.from(categories)..sort();
    final changed = prevSorted.join(',') != nextSorted.join(',');
    _appSettings = _appSettings.copyWith(apiNinjasCategories: categories);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    if (changed) {
      await _notifyDailyQuoteSourceChanged();
    }
    notifyListeners();
  }

  // 是否显示笔记编辑时间
  bool get showNoteEditTime => _appSettings.showNoteEditTime;
  Future<void> setShowNoteEditTime(bool enabled) async {
    _appSettings = _appSettings.copyWith(showNoteEditTime: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'show_note_edit_time',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 无网/离线时的一言回退数据源
  String get offlineQuoteSource => _appSettings.offlineQuoteSource;
  Future<void> setOfflineQuoteSource(String source) async {
    final changed = _appSettings.offlineQuoteSource != source;
    _appSettings = _appSettings.copyWith(offlineQuoteSource: source);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    if (changed) {
      await _notifyDailyQuoteSourceChanged();
    }
    // 取值来自卡片内固定单选项（tagOnly/allNotes），不是用户自由输入。
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'select_setting',
      'setting': 'offline_quote_source',
      'value': source,
    });
    notifyListeners();
  }

  // 是否显示精确时间（时:分）
  bool get showExactTime => _appSettings.showExactTime;
  Future<void> setShowExactTime(bool enabled) async {
    _appSettings = _appSettings.copyWith(showExactTime: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'show_exact_time',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 开发者模式：首次打开后首次滑动卡顿监测开关
  bool get enableFirstOpenScrollPerfMonitor =>
      _appSettings.enableFirstOpenScrollPerfMonitor;
  Future<void> setEnableFirstOpenScrollPerfMonitor(bool enabled) async {
    _appSettings = _appSettings.copyWith(
      enableFirstOpenScrollPerfMonitor: enabled,
    );
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  // 开发者实验：记录页卡片禁用阴影
  bool get noteListDisableCardShadows =>
      _appSettings.noteListDisableCardShadows;
  Future<void> setNoteListDisableCardShadows(bool enabled) async {
    _appSettings = _appSettings.copyWith(noteListDisableCardShadows: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  // 开发者实验：记录页折叠遮罩禁用背景模糊
  bool get noteListDisableBackdropBlur =>
      _appSettings.noteListDisableBackdropBlur;
  Future<void> setNoteListDisableBackdropBlur(bool enabled) async {
    _appSettings = _appSettings.copyWith(noteListDisableBackdropBlur: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  // 开发者实验：AddNoteDialog 自动聚焦开关
  bool get addNoteDialogAutoFocus => _appSettings.addNoteDialogAutoFocus;
  Future<void> setAddNoteDialogAutoFocus(bool enabled) async {
    _appSettings = _appSettings.copyWith(addNoteDialogAutoFocus: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  // 开发者实验：AddNoteDialog 延迟获取位置/天气元数据开关
  bool get addNoteDialogDeferAutoMetadata =>
      _appSettings.addNoteDialogDeferAutoMetadata;
  Future<void> setAddNoteDialogDeferAutoMetadata(bool enabled) async {
    _appSettings = _appSettings.copyWith(
      addNoteDialogDeferAutoMetadata: enabled,
    );
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  // 开发者实验：记录页添加/更新卡片动画类型 ('scale' 或 'slide')
  String get noteInsertAnimationType => _appSettings.noteInsertAnimationType;
  Future<void> setNoteInsertAnimationType(String type) async {
    _appSettings = _appSettings.copyWith(noteInsertAnimationType: type);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  /// 记录页折叠卡片里媒体的显示方式，取值见 [NoteCardMediaStyle]。
  ///
  /// 三种版式的折叠 Document 不同（inline 保留嵌入、另两种摘掉），缓存失效由
  /// `QuoteContent` 把版式并进 Document / Controller 的缓存键来保证——服务层
  /// 不反向依赖 widget 层去清缓存。
  String get noteCardMediaStyle => _appSettings.noteCardMediaStyle;
  Future<void> setNoteCardMediaStyle(String style) async {
    _appSettings = _appSettings.copyWith(
      noteCardMediaStyle: NoteCardMediaStyle.normalize(style),
    );
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  // 语言设置：获取当前语言代码（null 表示跟随系统）
  String? get localeCode => _appSettings.localeCode;

  /// 设置语言代码，null 表示跟随系统
  Future<void> setLocale(String? localeCode) async {
    final prevLocale = _appSettings.localeCode;
    if (localeCode == null) {
      _appSettings = _appSettings.copyWith(clearLocale: true);
    } else {
      _appSettings = _appSettings.copyWith(localeCode: localeCode);
    }
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    if (prevLocale != _appSettings.localeCode) {
      await _notifyDailyQuoteSourceChanged();
    }
    // 语言代码来自应用支持的固定列表（null 记为 system），不是自由输入。
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'select_setting',
      'setting': 'locale',
      'value': localeCode ?? 'system',
    });
    notifyListeners();
  }

  // AI 回复语言设置（null 表示自动匹配）
  String? get aiResponseLanguage => _appSettings.aiResponseLanguage;

  /// 设置 AI 回复语言；传入 null / 空白 / 'auto' 均切回自动匹配。
  Future<void> setAiResponseLanguage(String? language) async {
    final sanitized = AILanguageResolver.sanitizeResponseLanguage(language);
    if (_appSettings.aiResponseLanguage == sanitized) {
      return;
    }
    final nextSettings = sanitized == null
        ? _appSettings.copyWith(clearAiResponseLanguage: true)
        : _appSettings.copyWith(aiResponseLanguage: sanitized);
    final saved = await _mmkv.setString(
      _appSettingsKey,
      json.encode(nextSettings.toJson()),
    );
    if (!saved) {
      throw StateError('保存 AI 回复语言失败');
    }
    _appSettings = nextSettings;
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'select_setting',
      'setting': 'ai_response_language',
      'value': AILanguageResolver.telemetryBucket(sanitized),
    });
    notifyListeners();
  }

  // 隐藏笔记功能设置
  bool get enableHiddenNotes => _appSettings.enableHiddenNotes;
  Future<void> setEnableHiddenNotes(bool enabled) async {
    _appSettings = _appSettings.copyWith(enableHiddenNotes: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'hidden_notes',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 访问隐藏笔记是否需要生物识别验证
  bool get requireBiometricForHidden => _appSettings.requireBiometricForHidden;
  Future<void> setRequireBiometricForHidden(bool enabled) async {
    _appSettings = _appSettings.copyWith(requireBiometricForHidden: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'biometric_hidden',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 添加笔记时自动勾选位置
  bool get autoAttachLocation => _appSettings.autoAttachLocation;
  Future<void> setAutoAttachLocation(bool enabled) async {
    _appSettings = _appSettings.copyWith(autoAttachLocation: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'auto_attach_location',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 添加笔记时自动勾选天气
  bool get autoAttachWeather => _appSettings.autoAttachWeather;
  Future<void> setAutoAttachWeather(bool enabled) async {
    _appSettings = _appSettings.copyWith(autoAttachWeather: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'auto_attach_weather',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 是否启用从外部文本摘录到应用
  bool get excerptIntentEnabled => _appSettings.excerptIntentEnabled;
  Future<void> setExcerptIntentEnabled(bool enabled) async {
    _appSettings = _appSettings.copyWith(excerptIntentEnabled: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    await _syncExcerptIntentEntryPoint();
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'excerpt_intent',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 默认作者（自动填充）
  String? get defaultAuthor {
    try {
      return _appSettings.defaultAuthor;
    } catch (_) {
      return null;
    }
  }

  Future<void> setDefaultAuthor(String? author) async {
    final hasValue = author != null && author.isNotEmpty;
    if (!hasValue) {
      _appSettings = _appSettings.copyWith(clearDefaultAuthor: true);
    } else {
      _appSettings = _appSettings.copyWith(defaultAuthor: author);
    }
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    // 作者是用户自由输入，只上报「是否填写」，绝不上传内容本身。
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'default_author',
      'enabled': hasValue,
    });
    notifyListeners();
  }

  // 默认出处（自动填充）
  String? get defaultSource {
    try {
      return _appSettings.defaultSource;
    } catch (_) {
      return null;
    }
  }

  Future<void> setDefaultSource(String? source) async {
    final hasValue = source != null && source.isNotEmpty;
    if (!hasValue) {
      _appSettings = _appSettings.copyWith(clearDefaultSource: true);
    } else {
      _appSettings = _appSettings.copyWith(defaultSource: source);
    }
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    // 出处是用户自由输入，只上报「是否填写」，绝不上传内容本身。
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'default_source',
      'enabled': hasValue,
    });
    notifyListeners();
  }

  // 默认标签 ID 列表（自动填充）
  List<String> get defaultTagIds => _appSettings.defaultTagIds;
  Future<void> setDefaultTagIds(List<String> tagIds) async {
    _appSettings = _appSettings.copyWith(defaultTagIds: tagIds);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    // 标签 ID 关联用户数据，只上报「是否设置」，不上传 ID 本身。
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'default_tags',
      'enabled': tagIds.isNotEmpty,
    });
    notifyListeners();
  }

  // 参与过的周年庆典记录
  List<AnniversaryParticipation> get anniversaryParticipation =>
      _appSettings.anniversaryParticipation;

  // 参与过的庆典届数（升序）
  List<int> get anniversaryShownYears => _appSettings.anniversaryShownYears;

  /// 记下第 [year] 届庆典已参与。已经有记录的届数不覆盖，保留首次时间。
  Future<void> markAnniversaryShown(
    int year, {
    DateTime? seenAt,
    String? appVersion,
  }) async {
    if (year <= 0 || _appSettings.anniversaryShownYears.contains(year)) {
      return;
    }
    final records = [
      ..._appSettings.anniversaryParticipation,
      AnniversaryParticipation(
        year: year,
        seenAt: (seenAt ?? DateTime.now()).toUtc(),
        appVersion: appVersion,
      ),
    ]..sort((a, b) => a.year.compareTo(b.year));
    _appSettings = _appSettings.copyWith(anniversaryParticipation: records);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  // 庆典动画是否启用（开发者模式控制）
  bool get anniversaryAnimationEnabled =>
      _appSettings.anniversaryAnimationEnabled;
  Future<void> setAnniversaryAnimationEnabled(bool enabled) async {
    _appSettings = _appSettings.copyWith(anniversaryAnimationEnabled: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  // 开发者模式模拟的周年届数，0 表示按真实日期判断
  int get anniversarySimulatedYear => _appSettings.anniversarySimulatedYear;
  Future<void> setAnniversarySimulatedYear(int year) async {
    _appSettings = _appSettings.copyWith(
      anniversarySimulatedYear: year < 0 ? 0 : year,
    );
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  /// 开发者模式的「模拟周年庆典」开关：把第 [year] 届拉到当下。
  ///
  /// 只动模拟届数，绝不碰参与记录 —— 那是用户自己攒下的勋章。启动弹窗靠
  /// [AnniversaryDisplayUtils.shouldAutoShowAnimation] 在模拟时跳过「每届只播一次」
  /// 来保证每次都出现，模拟期间也不会往记录里写东西。
  Future<void> setAnniversarySimulationEnabled(
    bool enabled, {
    required int year,
  }) async {
    _appSettings = _appSettings.copyWith(
      anniversarySimulatedYear: enabled ? (year < 1 ? 1 : year) : 0,
    );
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  /// 清空庆典参与记录（开发者模式使用）。
  ///
  /// 连带清掉老用户标记，模拟「新用户第一次看到庆典」。
  Future<void> resetAnniversaryParticipation() async {
    _appSettings = _appSettings.copyWith(anniversaryParticipation: const []);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    notifyListeners();
  }

  // 跳过非全屏编辑器，直接进入全屏编辑器
  bool get skipNonFullscreenEditor => _appSettings.skipNonFullscreenEditor;
  Future<void> setSkipNonFullscreenEditor(bool enabled) async {
    _appSettings = _appSettings.copyWith(skipNonFullscreenEditor: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'skip_non_fullscreen_editor',
      'enabled': enabled,
    });
    notifyListeners();
  }

  // 默认导出格式配置
  String get exportFormat => _appSettings.exportFormat;
  Future<void> setExportFormat(String format) async {
    final validatedFormat =
        const ['card', 'pdf'].contains(format) ? format : 'card';
    _appSettings = _appSettings.copyWith(exportFormat: validatedFormat);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'select_setting',
      'setting': 'export_format',
      'value': validatedFormat,
    });
    notifyListeners();
  }

  SettingsService(this._prefs);

  /// 创建SettingsService实例的静态工厂方法
  static Future<SettingsService> create() async {
    // 获取SharedPreferences实例
    final prefs = await SharedPreferences.getInstance();
    // 创建SettingsService实例
    final service = SettingsService(prefs);
    // 初始化 MMKVService
    await service._mmkv.init();
    // 加载设置
    await service._loadSettings();
    // 返回初始化完成的实例
    return service;
  }

  Future<void> setSyncSkipConfirm(bool value) async {
    await _mmkv.setBool(_syncSkipConfirmKey, value);
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'sync_skip_confirm',
      'enabled': value,
    });
    notifyListeners();
  }

  Future<void> setSyncDefaultIncludeMedia(bool value) async {
    await _mmkv.setBool(_syncDefaultIncludeMediaKey, value);
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'sync_include_media',
      'enabled': value,
    });
    notifyListeners();
  }

  Future<void> _loadSettings() async {
    // 检查是否需要迁移数据
    await _migrateDataIfNeeded();

    // 检查应用是否是首次安装或升级
    final bool wasInstalledBefore = _mmkv.getBool(_appInstalledKey) ?? false;

    // 如果是首次安装，标记为已安装
    if (!wasInstalledBefore) {
      logDebug('检测到首次安装，将重置引导页面状态');
      await _mmkv.setBool(_appInstalledKey, true);
      // 新装用户没有「更新」可言：把已读版本直接记成当前登记表的最新版，
      // 免得他刚走完引导页就被一页「更新内容」拦住。写失败只记日志——
      // 代价是这个新用户下次启动会被当成老用户看一次更新说明，
      // 不值得让整个设置加载失败。
      await _writeLastSeenReleaseVersion(ReleaseHighlights.latestVersion);

      // 全新安装的默认主题风格是信笺，种在这里而不是主题层：
      // AppTheme.initialize() 跑在 SettingsService.create() 之后，那时
      // app_installed_v2 和 app_settings 都已写好，主题层再反推「是不是全新安装」
      // 只会推成老用户——#513 的默认值一直没生效就是这个原因。
      await _seedFreshInstallThemeStyle();

      // 新装用户配好 AI 服务后自动开启相关 AI 功能，见 _aiAutoEnablePendingKey。
      await _mmkv.setBool(_aiAutoEnablePendingKey, true);

      // 首次安装时，载入应用默认设置
      _loadAppSettings();
      _appSettings = _appSettings.copyWith(
        hasCompletedOnboarding: false,
        sentryDisclosureShown: true, // 新安装用户不弹窗
      );
      await _mmkv.setString(
        _appSettingsKey,
        json.encode(_appSettings.toJson()),
      );
    } else {
      // 检查是否有升级标记
      final hasUpgradeTag = _mmkv.getBool(_appUpgradedKey) ?? false;

      // 如果设置了升级标记，刷新引导状态
      if (hasUpgradeTag) {
        logDebug('检测到应用升级标记，将重置引导页面状态');

        // 重置升级标记
        await _mmkv.setBool(_appUpgradedKey, false);

        // 重置引导状态，但保留其他设置
        _loadAppSettings();
        _appSettings = _appSettings.copyWith(hasCompletedOnboarding: false);
        await _mmkv.setString(
          _appSettingsKey,
          json.encode(_appSettings.toJson()),
        );
      }
    }
    // 继续加载其他设置
    await _loadAISettings();
    await _loadMultiAISettings(); // 新增
    await _loadLocalAISettings(); // 新增本地AI设置加载
    _loadAppSettings();
    _loadThemeMode();

    await _secureLegacyApiKey();
    await _syncExcerptIntentEntryPoint();

    notifyListeners();
  }

  /// 首次安装时把默认主题风格（[ThemeStyle.freshInstallStyle]，信笺）种进存储。
  ///
  /// **只在键还空着时写。** 主题层因为某些路径先跑了一步就可能已经有取值，
  /// 覆盖掉就是替用户改外观。
  ///
  /// 备份与覆盖恢复已包含 `theme_style` 及各风格配色（见 [getAllSettingsForBackup]
  /// 与 [restoreAllSettingsFromBackup]），换机覆盖恢复后会写入存储并调用
  /// [AppTheme.reloadFromStorage] 即时刷新内存态外观。
  ///
  /// 写失败只记日志：拿不到品牌默认外观是可以接受的降级，让整个设置加载失败不是。
  Future<void> _seedFreshInstallThemeStyle() async {
    try {
      if (_mmkv.containsKey(ThemeStyle.storageKey)) return;
      final success = await _mmkv.setString(
        ThemeStyle.storageKey,
        ThemeStyle.freshInstallStyle.name,
      );
      if (!success) {
        logError(
          '写入全新安装默认主题风格 ${ThemeStyle.freshInstallStyle.name} 返回 false',
          source: 'SettingsService',
        );
      }
    } catch (e, stack) {
      logError(
        '写入全新安装默认主题风格失败',
        error: e,
        stackTrace: stack,
        source: 'SettingsService',
      );
    }
  }

  Future<void> _syncExcerptIntentEntryPoint() async {
    if (kIsWeb) {
      return;
    }

    await _excerptIntentService.syncEntryPointEnabled(
      _appSettings.excerptIntentEnabled,
    );
  }

  // 加载AI设置（简化版，主要用于向后兼容）
  Future<void> _loadAISettings() async {
    final String? aiSettingsJson =
        _mmkv.getString(_aiSettingsKey) ?? _prefs.getString(_aiSettingsKey);

    if (aiSettingsJson != null) {
      final Map<String, dynamic> settingsMap = json.decode(aiSettingsJson);
      _aiSettings = AISettings.fromJson(settingsMap);
    } else {
      _aiSettings = AISettings.defaultSettings();
      await _mmkv.setString(_aiSettingsKey, json.encode(_aiSettings.toJson()));
    }
  }

  /// 修复：加载应用设置，增加数据验证和迁移安全性
  void _loadAppSettings() {
    try {
      final String? appSettingsJson =
          _mmkv.getString(_appSettingsKey) ?? _prefs.getString(_appSettingsKey);

      if (appSettingsJson != null) {
        try {
          final jsonData = json.decode(appSettingsJson);
          _appSettings = AppSettings.fromJson(jsonData);

          // 验证设置的完整性
          if (!_validateAppSettings(_appSettings)) {
            logDebug('应用设置验证失败，重置为默认设置');
            _appSettings = AppSettings.defaultSettings();
            unawaited(_saveAppSettings());
          } else {
            // 确保一言类型不为空，如果为空则设置为默认全选
            if (_appSettings.hitokotoType.isEmpty) {
              _appSettings = AppSettings.defaultSettings();
              unawaited(_saveAppSettings());
              logDebug('检测到一言类型为空，已重置为默认全选值');
            }
          }
        } catch (e) {
          logDebug('解析应用设置JSON失败: $e，使用默认设置');
          _appSettings = AppSettings.defaultSettings();
          unawaited(_saveAppSettings());
        }
      } else {
        _appSettings = AppSettings.defaultSettings();
        unawaited(_saveAppSettings());
        logDebug('首次启动，已初始化默认一言类型设置: ${_appSettings.hitokotoType}');
      }
    } catch (e) {
      logDebug('加载应用设置失败: $e，使用默认设置');
      _appSettings = AppSettings.defaultSettings();
    }
  }

  /// 修复：验证应用设置的完整性
  bool _validateAppSettings(AppSettings settings) {
    try {
      // 验证必要字段
      if (settings.hitokotoType.isEmpty) return false;
      if (settings.dailyQuoteProvider.isEmpty) return false;

      // 验证默认起始页面值
      if (settings.defaultStartPage < 0 || settings.defaultStartPage > 2) {
        return false;
      }

      // 验证其他关键设置
      return true;
    } catch (e) {
      logDebug('验证应用设置时出错: $e');
      return false;
    }
  }

  /// 修复：安全保存应用设置
  ///
  /// MMKV 写入是异步的且返回是否成功，必须 await 并检查返回值，
  /// 否则 try/catch 是死代码、写入失败会被静默吞掉。
  Future<void> _saveAppSettings() async {
    try {
      final success = await _mmkv.setString(
        _appSettingsKey,
        json.encode(_appSettings.toJson()),
      );
      if (!success) {
        AppLogger.e(
          '保存应用设置失败：MMKV setString 返回 false（key=$_appSettingsKey）',
          source: 'SettingsService',
        );
      }
    } catch (e, s) {
      AppLogger.e(
        '保存应用设置异常',
        error: e,
        stackTrace: s,
        source: 'SettingsService',
      );
    }
  }

  // 加载主题模式
  void _loadThemeMode() {
    // 加载主题模式 - 优先从MMKV读取
    String? themeModeString = _mmkv.getString(_themeModeKey);

    // 如果MMKV中没有，则从SharedPreferences加载
    if (themeModeString == null || themeModeString.isEmpty) {
      dynamic themeModeValue = _prefs.get(_themeModeKey);
      themeModeString = themeModeValue?.toString();
    }

    if (themeModeString != null && themeModeString.isNotEmpty) {
      try {
        _themeMode = ThemeMode.values.byName(themeModeString);
      } catch (e) {
        _themeMode = ThemeMode.system; // 默认回退到系统主题
      }
    } else {
      _themeMode = ThemeMode.system; // 默认 ThemeMode.system
    }
  }

  // 将数据从SharedPreferences迁移到MMKV (只在首次升级后执行一次)
  Future<void> _migrateDataIfNeeded() async {
    // 若 SafeMMKV Phase 1 引擎已完成迁移，或历史迁移标记已完成，则不再执行旧版逆向迁移，
    // 防止 SharedPreferences 中残留的远古旧值反向覆盖刚从 MMKV 迁移出的最新设置。
    if (_mmkv.getBool('kv_engine_migrated_v1') == true ||
        _mmkv.getBool(_migrationCompleteKey) == true) {
      if (_mmkv.getBool(_migrationCompleteKey) != true) {
        await _mmkv.setBool(_migrationCompleteKey, true);
      }
      logDebug('数据迁移已完成，不再重复执行');
      return;
    }

    logDebug('开始从SharedPreferences迁移数据到MMKV...');

    try {
      // 迁移AI设置
      final aiSettings = _prefs.getString(_aiSettingsKey);
      if (aiSettings != null) {
        await _mmkv.setString(_aiSettingsKey, aiSettings);
        logDebug('AI设置已迁移到MMKV');
      }

      // 迁移应用设置
      final appSettings = _prefs.getString(_appSettingsKey);
      if (appSettings != null) {
        await _mmkv.setString(_appSettingsKey, appSettings);
        logDebug('应用设置已迁移到MMKV');
      }

      // 迁移主题设置
      final themeMode = _prefs.getString(_themeModeKey);
      if (themeMode != null) {
        await _mmkv.setString(_themeModeKey, themeMode);
        logDebug('主题设置已迁移到MMKV');
      }

      // 检查旧的数据库迁移Key，如果存在且为true，则设置新的Key，但保留旧Key以保持兼容性
      if (_mmkv.containsKey(_databaseMigrationCompleteKey)) {
        final oldMigrationComplete =
            _mmkv.getBool(_databaseMigrationCompleteKey) ?? false;
        if (oldMigrationComplete) {
          await _mmkv.setBool(_initialDatabaseSetupCompleteKey, true);
          logDebug('已将旧的数据库迁移完成标记同步到新的初始设置完成标记');
        }
        // 注意：保留旧Key以保持兼容性，不移除
      }

      // 标记迁移完成
      await _mmkv.setBool(_migrationCompleteKey, true);
      logDebug('所有设置数据已成功迁移到MMKV');
    } catch (e) {
      logDebug('迁移数据失败: $e');
      // 失败不阻塞应用运行，下次启动会重试
    }
  }

  Future<void> updateAISettings(AISettings settings) async {
    // Security: Ensure we don't persist API key in plaintext in legacy AISettings
    if (settings.apiKey.isNotEmpty) {
      _aiSettings = settings.copyWith(apiKey: '');
    } else {
      _aiSettings = settings;
    }
    final Map<String, dynamic> settingsMap = _aiSettings.toJson();
    settingsMap.remove('apiKey');
    await _mmkv.setString(_aiSettingsKey, json.encode(settingsMap));
    notifyListeners();
  }

  Future<void> updateAppSettings(AppSettings settings) async {
    final prevCategories = List<String>.from(_appSettings.apiNinjasCategories)
      ..sort();
    final nextCategories = List<String>.from(settings.apiNinjasCategories)
      ..sort();
    final quoteSourceChanged =
        _appSettings.useLocalQuotesOnly != settings.useLocalQuotesOnly ||
            _appSettings.offlineQuoteSource != settings.offlineQuoteSource ||
            _appSettings.dailyQuoteProvider != settings.dailyQuoteProvider ||
            _appSettings.hitokotoType != settings.hitokotoType ||
            prevCategories.join(',') != nextCategories.join(',') ||
            _appSettings.localeCode != settings.localeCode;
    _appSettings = settings;
    await _mmkv.setString(_appSettingsKey, json.encode(settings.toJson()));
    if (quoteSourceChanged) {
      await _notifyDailyQuoteSourceChanged();
    }
    notifyListeners();
  }

  Future<void> updateHitokotoType(String type) async {
    final changed = _appSettings.hitokotoType != type;
    _appSettings = _appSettings.copyWith(hitokotoType: type);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    if (changed) {
      await _notifyDailyQuoteSourceChanged();
    }
    notifyListeners();
  }

  Future<void> updateThemeMode(ThemeMode mode) async {
    _themeMode = mode;
    await _mmkv.setString(_themeModeKey, mode.name);
    notifyListeners();
  }

  // 设置应用升级标记，用于触发显示引导页
  Future<void> setAppUpgraded() async {
    await _mmkv.setBool(_appUpgradedKey, true);
  }

  /// 设置初始数据库设置（创建/升级）已完成
  Future<void> setInitialDatabaseSetupComplete(bool isComplete) async {
    await _mmkv.setBool(_initialDatabaseSetupCompleteKey, isComplete);
    logDebug('初始数据库设置完成状态设置为: $isComplete');
    // notifyListeners(); // 根据需要决定是否通知监听器
  }

  /// 检查初始数据库设置（创建/升级）是否已完成
  bool isInitialDatabaseSetupComplete() {
    // 默认返回 false，确保只有显式设置后才为 true
    return _mmkv.getBool(_initialDatabaseSetupCompleteKey) ?? false;
  }

  // 设置数据库迁移是否完成
  Future<void> setDatabaseMigrationComplete(bool isComplete) async {
    await _mmkv.setBool(_databaseMigrationCompleteKey, isComplete);
  }

  // 检查数据库迁移是否已完成
  bool isDatabaseMigrationComplete() {
    return _mmkv.getBool(_databaseMigrationCompleteKey) ?? false;
  }

  // 通过检查应用设置中的引导完成标志判断用户是否完成了引导
  bool hasCompletedOnboarding() {
    return _appSettings.hasCompletedOnboarding;
  }

  // 设置用户是否完成了引导流程
  Future<void> setHasCompletedOnboarding(bool completed) async {
    while (_saveMultiAiLock != null) {
      await _saveMultiAiLock!.future;
    }
    final completer = Completer<void>();
    _saveMultiAiLock = completer;

    try {
      final candidateSettings = _appSettings.copyWith(
        hasCompletedOnboarding: completed,
      );
      final success = await _mmkv.setString(
        _appSettingsKey,
        json.encode(candidateSettings.toJson()),
      );
      if (!success) {
        AppLogger.e(
          '保存引导完成状态失败：MMKV setString 返回 false（key=$_appSettingsKey）',
          source: 'SettingsService',
        );
        throw StateError('保存引导完成状态失败');
      }
      _appSettings = candidateSettings;
      notifyListeners();
    } catch (e, s) {
      AppLogger.e(
        '保存引导完成状态异常',
        error: e,
        stackTrace: s,
        source: 'SettingsService',
      );
      rethrow;
    } finally {
      _saveMultiAiLock = null;
      completer.complete();
    }
  }

  // 获取AI卡片生成功能是否启用
  bool get aiCardGenerationEnabled {
    return _appSettings.aiCardGenerationEnabled;
  }

  // 设置AI卡片生成功能是否启用
  Future<void> setAICardGenerationEnabled(bool enabled) async {
    _appSettings = _appSettings.copyWith(aiCardGenerationEnabled: enabled);
    await _mmkv.setString(_appSettingsKey, json.encode(_appSettings.toJson()));
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'toggle_setting',
      'setting': 'ai_card_generation',
      'enabled': enabled,
    });
    notifyListeners();
  }

  /// 获取上次记录的版本号
  String? getAppVersion() {
    return _mmkv.getString(_lastVersionKey);
  }

  /// 设置当前版本号
  Future<void> setAppVersion(String version) async {
    await _mmkv.setString(_lastVersionKey, version);
  }

  // 加载多provider AI设置
  Future<void> _loadMultiAISettings() async {
    final String? multiAiSettingsJson = _mmkv.getString(_multiAiSettingsKey) ??
        _prefs.getString(_multiAiSettingsKey);

    if (multiAiSettingsJson != null) {
      try {
        final Map<String, dynamic> settingsMap = json.decode(
          multiAiSettingsJson,
        );
        _multiAISettings = MultiAISettings.fromJson(settingsMap);
      } catch (e) {
        logDebug('加载多provider设置失败: $e');
        _multiAISettings = MultiAISettings.defaultSettings();
        await saveMultiAISettings(_multiAISettings);
      }
    } else {
      _multiAISettings = MultiAISettings.defaultSettings();
      await saveMultiAISettings(_multiAISettings);
    }
  }

  /// 保存多provider AI设置
  Future<void> saveMultiAISettings(MultiAISettings settings) async {
    while (_saveMultiAiLock != null) {
      await _saveMultiAiLock!.future;
    }
    final completer = Completer<void>();
    _saveMultiAiLock = completer;

    bool appSettingsWritten = false;
    final appKeyExisted = candidateAppSettingsKeyExists();
    String? previousAppJson;

    Future<void> rollbackAppSettings() async {
      if (!appSettingsWritten) return;
      appSettingsWritten = false;
      try {
        if (appKeyExisted && previousAppJson != null) {
          final rollbackOk = await _mmkv.setString(
            _appSettingsKey,
            previousAppJson,
          );
          if (!rollbackOk) {
            AppLogger.e(
              '回滚应用设置失败：MMKV setString 返回 false',
              source: 'SettingsService',
            );
          }
        } else if (!appKeyExisted) {
          final rollbackOk = await _mmkv.remove(_appSettingsKey);
          if (!rollbackOk) {
            AppLogger.e(
              '回滚应用设置失败：MMKV remove 返回 false',
              source: 'SettingsService',
            );
          }
        }
      } catch (rollbackError, rollbackStack) {
        AppLogger.e(
          '回滚应用设置异常',
          error: rollbackError,
          stackTrace: rollbackStack,
          source: 'SettingsService',
        );
      }
    }

    try {
      if (appKeyExisted) {
        try {
          previousAppJson = _mmkv.getString(_appSettingsKey);
        } catch (e, s) {
          AppLogger.e(
            '读取原有应用设置失败，放弃写操作',
            error: e,
            stackTrace: s,
            source: 'SettingsService',
          );
          throw StateError('读取原有应用设置失败');
        }
      }

      // 在互斥锁内部基于最新的 _appSettings 构建 candidateAppSettings，防止并发下的覆盖
      final hasActiveAi = settings.providers.any(
        (p) => p.isEnabled && p.apiUrl.trim().isNotEmpty,
      );
      final candidateAppSettings = (_aiAutoEnablePending && hasActiveAi)
          ? _appSettings.copyWith(
              reportInsightsUseAI: true,
              todayThoughtsUseAI: true,
              aiCardGenerationEnabled: true,
            )
          : null;

      if (candidateAppSettings != null &&
          appKeyExisted &&
          previousAppJson == null) {
        AppLogger.e('应用设置键存在但读取值为 null，中止保存以防数据丢失', source: 'SettingsService');
        throw StateError('读取原有应用设置失败');
      }

      final multiJson = json.encode(settings.toJson());
      final appJson = candidateAppSettings != null
          ? json.encode(candidateAppSettings.toJson())
          : null;

      if (appJson != null) {
        final successApp = await _mmkv.setString(_appSettingsKey, appJson);
        if (!successApp) {
          AppLogger.e(
            '保存应用设置失败：MMKV setString 返回 false（key=$_appSettingsKey）',
            source: 'SettingsService',
          );
          throw StateError('保存应用设置失败');
        }
        appSettingsWritten = true;
      }

      final successMulti = await _mmkv.setString(
        _multiAiSettingsKey,
        multiJson,
      );
      if (!successMulti) {
        AppLogger.e(
          '保存多provider AI设置失败：MMKV setString 返回 false（key=$_multiAiSettingsKey）',
          source: 'SettingsService',
        );
        await rollbackAppSettings();
        throw StateError('保存多provider AI设置失败');
      }

      _multiAISettings = settings;
      if (candidateAppSettings != null) {
        _appSettings = candidateAppSettings;
        // 自动开启是一次性的：清掉标记，之后用户自己关掉哪个就是哪个。
        // 清不掉只会多自动开一次，不值得让整个保存失败，所以只记日志。
        await _clearAiAutoEnablePending();
      }
      notifyListeners();
    } catch (e, s) {
      await rollbackAppSettings();
      AppLogger.e(
        '保存多provider AI设置异常',
        error: e,
        stackTrace: s,
        source: 'SettingsService',
      );
      rethrow;
    } finally {
      _saveMultiAiLock = null;
      completer.complete();
    }
  }

  /// 这台设备是否还欠一次 AI 功能自动开启，见 [_aiAutoEnablePendingKey]。
  /// false 表示已经自动开过一次，null（键不存在）才走下面的旧判据。
  ///
  /// 读不到标记时回退到旧判据（引导没走完就算新用户）：这个版本之前装的用户
  /// 没有这个键，不该因为升级就丢掉引导期间的自动开启。
  bool get _aiAutoEnablePending {
    try {
      return _mmkv.getBool(_aiAutoEnablePendingKey) ??
          !hasCompletedOnboarding();
    } catch (e) {
      logDebug('读取 AI 自动开启标记失败: $e');
      return !hasCompletedOnboarding();
    }
  }

  /// 标记「这次自动开启已经做过了」。
  ///
  /// 写 false 而不是删键：删掉之后 [_aiAutoEnablePending] 会退回旧判据
  /// （引导没走完就算新用户），于是引导期间每存一次 AI 设置都会把用户刚关掉的
  /// 开关再打开一遍。false 是明确的「做过了」，和「老用户，从来没有过这个键」
  /// （null）是两回事。
  Future<void> _clearAiAutoEnablePending() async {
    try {
      final ok = await _mmkv.setBool(_aiAutoEnablePendingKey, false);
      if (!ok) {
        AppLogger.e(
          '清除 AI 自动开启标记失败：MMKV setBool 返回 false',
          source: 'SettingsService',
        );
      }
    } catch (e, s) {
      AppLogger.e(
        '清除 AI 自动开启标记异常',
        error: e,
        stackTrace: s,
        source: 'SettingsService',
      );
    }
  }

  @visibleForTesting
  bool candidateAppSettingsKeyExists() => _mmkv.containsKey(_appSettingsKey);

  /// 更新多provider AI设置
  Future<void> updateMultiAISettings(MultiAISettings settings) async {
    await saveMultiAISettings(settings);
  }

  /// 加载本地AI设置
  Future<void> _loadLocalAISettings() async {
    final String? localAiSettingsJson = _mmkv.getString(_localAiSettingsKey);

    if (localAiSettingsJson != null) {
      try {
        final Map<String, dynamic> settingsMap = json.decode(
          localAiSettingsJson,
        );
        _localAISettings = LocalAISettings.fromJson(settingsMap);
      } catch (e) {
        logDebug('加载本地AI设置失败: $e');
        _localAISettings = LocalAISettings.defaultSettings();
        await saveLocalAISettings(_localAISettings);
      }
    } else {
      _localAISettings = LocalAISettings.defaultSettings();
      await saveLocalAISettings(_localAISettings);
    }
  }

  /// 保存本地AI设置
  Future<void> saveLocalAISettings(LocalAISettings settings) async {
    _localAISettings = settings;
    await _mmkv.setString(_localAiSettingsKey, json.encode(settings.toJson()));
    notifyListeners();
  }

  /// 更新本地AI设置
  Future<void> updateLocalAISettings(LocalAISettings settings) async {
    await saveLocalAISettings(settings);
  }

  /// 获取所有设置数据用于备份
  Map<String, dynamic> getAllSettingsForBackup() {
    final backup = <String, dynamic>{
      'ai_settings': _aiSettings.toJson(),
      'multi_ai_settings': _multiAISettings.toJson(),
      'local_ai_settings': _localAISettings.toJson(),
      'app_settings': _appSettings.toJson(),
      'theme_mode': _themeMode.index,
      'device_id': getOrCreateDeviceId(),
      'theme_style': _mmkv.getString(ThemeStyle.storageKey),
      'theme_accent_material': _mmkv.getString('theme_accent_material'),
      'theme_accent_paper': _mmkv.getString('theme_accent_paper'),
      'theme_accent_plain': _mmkv.getString('theme_accent_plain'),
      'custom_color': _mmkv.getInt('custom_color'),
      'use_custom_color': _mmkv.getBool('use_custom_color'),
      'use_dynamic_color': _mmkv.getBool('use_dynamic_color'),
    };
    final deliveryHistoryRaw = _mmkv.getString(
      'smart_push_delivery_history_v1',
    );
    Map<String, dynamic>? parsedDeliveryHistory;
    if (deliveryHistoryRaw != null && deliveryHistoryRaw.isNotEmpty) {
      try {
        final decodedHistory = json.decode(deliveryHistoryRaw);
        if (decodedHistory is Map) {
          parsedDeliveryHistory = Map<String, dynamic>.from(decodedHistory);
          backup['smart_push_delivery_history_v1'] = parsedDeliveryHistory;
        } else {
          backup['smart_push_delivery_history_v1'] = deliveryHistoryRaw;
        }
      } catch (_) {
        backup['smart_push_delivery_history_v1'] = deliveryHistoryRaw;
      }
    }

    final smartPushRaw = _mmkv.getString('smart_push_settings_v2');
    if (smartPushRaw != null && smartPushRaw.isNotEmpty) {
      try {
        final decodedPush = json.decode(smartPushRaw);
        if (decodedPush is Map) {
          final mergedPush = Map<String, dynamic>.from(decodedPush);
          if (parsedDeliveryHistory != null) {
            final baseTimeRaw = mergedPush['lastPushTime'];
            final histTimeRaw = parsedDeliveryHistory['lastPushTime'];
            final baseTime =
                baseTimeRaw is String ? DateTime.tryParse(baseTimeRaw) : null;
            final histTime =
                histTimeRaw is String ? DateTime.tryParse(histTimeRaw) : null;
            final historyIsNewer = histTime != null &&
                (baseTime == null || histTime.isAfter(baseTime));
            if (historyIsNewer) {
              mergedPush['lastPushTime'] = histTimeRaw;
            }
            final baseIds = mergedPush['recentlyPushedNoteIds'] is List
                ? (mergedPush['recentlyPushedNoteIds'] as List)
                    .map((e) => e.toString())
                    .where((id) => id.isNotEmpty)
                    .toList()
                : const <String>[];
            final histIds =
                parsedDeliveryHistory['recentlyPushedNoteIds'] is List
                    ? (parsedDeliveryHistory['recentlyPushedNoteIds'] as List)
                        .map((e) => e.toString())
                        .where((id) => id.isNotEmpty)
                        .toList()
                    : const <String>[];
            if (baseIds.isNotEmpty || histIds.isNotEmpty) {
              final mergedIds = <String>[];
              void appendUnique(Iterable<String> ids) {
                for (final id in ids) {
                  if (id.isEmpty) continue;
                  mergedIds.remove(id);
                  mergedIds.add(id);
                }
              }

              if (historyIsNewer) {
                appendUnique(baseIds);
                appendUnique(histIds);
              } else {
                appendUnique(histIds);
                appendUnique(baseIds);
              }
              while (mergedIds.length > 50) {
                mergedIds.removeAt(0);
              }
              mergedPush['recentlyPushedNoteIds'] = mergedIds;
            }
          }
          backup['smart_push_settings_v2'] = mergedPush;
        } else {
          backup['smart_push_settings_v2'] = decodedPush;
        }
      } catch (_) {
        backup['smart_push_settings_v2'] = smartPushRaw;
      }
    }
    return backup;
  }

  /// 从备份数据恢复所有设置
  Future<void> restoreAllSettingsFromBackup(
    Map<String, dynamic> backupData,
  ) async {
    try {
      final apiKeyManager = APIKeyManager();
      final restoredProviderKeys = <String, String>{};

      // 优先恢复多provider AI设置
      if (backupData.containsKey('multi_ai_settings') &&
          backupData['multi_ai_settings'] is Map) {
        final multiAiSettingsJson = Map<String, dynamic>.from(
          backupData['multi_ai_settings'] as Map,
        );

        // 强校验顶层 multi_ai_settings 中的 currentProviderId（以及 legacy currentProvider.id）
        final rawCurrentProviderId = multiAiSettingsJson['currentProviderId'];
        if (rawCurrentProviderId is! String ||
            rawCurrentProviderId.trim().isEmpty) {
          multiAiSettingsJson.remove('currentProviderId');
        } else {
          multiAiSettingsJson['currentProviderId'] =
              rawCurrentProviderId.trim();
        }

        if (multiAiSettingsJson.containsKey('currentProvider')) {
          final rawCurrentProvider = multiAiSettingsJson['currentProvider'];
          if (rawCurrentProvider is Map) {
            final legacyMap = Map<String, dynamic>.from(rawCurrentProvider);
            final rawLegacyId = legacyMap['id'];
            if (rawLegacyId is! String || rawLegacyId.trim().isEmpty) {
              legacyMap.remove('id');
            } else {
              legacyMap['id'] = rawLegacyId.trim();
            }
            multiAiSettingsJson['currentProvider'] = legacyMap;
          } else {
            multiAiSettingsJson.remove('currentProvider');
          }
        }

        final rawProviders = multiAiSettingsJson['providers'] ??
            multiAiSettingsJson['availableProviders'];
        final restoredProviderIdSet = <String>{};
        if (rawProviders is List) {
          final normalizedProviders = <Map<String, dynamic>>[];
          for (final item in rawProviders) {
            if (item is Map) {
              final itemMap = Map<String, dynamic>.from(item);
              final id = itemMap['id'];
              if (id is! String || id.trim().isEmpty) {
                continue;
              }
              final normalizedId = id.trim();
              itemMap['id'] = normalizedId;
              restoredProviderIdSet.add(normalizedId);

              // 解析 provider 的 apiKey：
              // 若 itemMap["apiKey"] 存在但非 String，必须尝试回退到 itemMap["api_key"]；
              // 如果两者均非 String，则不保存。
              String? rawKey;
              if (itemMap['apiKey'] is String &&
                  (itemMap['apiKey'] as String).trim().isNotEmpty) {
                rawKey = (itemMap['apiKey'] as String).trim();
              } else if (itemMap['api_key'] is String &&
                  (itemMap['api_key'] as String).trim().isNotEmpty) {
                rawKey = (itemMap['api_key'] as String).trim();
              }

              if (rawKey != null) {
                restoredProviderKeys[normalizedId] = rawKey;
              }

              // 传递给 MultiAISettings.fromJson 前，对每个 provider 的 apiKey 与扩展能力字段进行类型清洗
              if (itemMap.containsKey('apiKey') &&
                  itemMap['apiKey'] is! String) {
                itemMap.remove('apiKey');
              }
              if (itemMap.containsKey('api_key') &&
                  itemMap['api_key'] is! String) {
                itemMap.remove('api_key');
              }
              if (itemMap.containsKey('enableThinking') &&
                  itemMap['enableThinking'] != null &&
                  itemMap['enableThinking'] is! bool) {
                itemMap.remove('enableThinking');
              }
              if (itemMap.containsKey('thinkingLevel')) {
                final rawLevel = itemMap['thinkingLevel'];
                if (rawLevel is! String ||
                    AIThinkingLevel.tryParse(rawLevel) == null) {
                  itemMap.remove('thinkingLevel');
                }
              }
              if (itemMap.containsKey('supportsThinkingOverride') &&
                  itemMap['supportsThinkingOverride'] != null &&
                  itemMap['supportsThinkingOverride'] is! bool) {
                itemMap.remove('supportsThinkingOverride');
              }
              if (itemMap.containsKey('supportsVisionOverride') &&
                  itemMap['supportsVisionOverride'] != null &&
                  itemMap['supportsVisionOverride'] is! bool) {
                itemMap.remove('supportsVisionOverride');
              }
              if (itemMap.containsKey('requiresApiKey') &&
                  itemMap['requiresApiKey'] != null &&
                  itemMap['requiresApiKey'] is! bool) {
                itemMap.remove('requiresApiKey');
              }

              normalizedProviders.add(itemMap);
            }
          }
          if (multiAiSettingsJson.containsKey('providers')) {
            multiAiSettingsJson['providers'] = normalizedProviders;
          }
          if (multiAiSettingsJson.containsKey('availableProviders')) {
            multiAiSettingsJson['availableProviders'] = normalizedProviders;
          }
        }

        // 同步清洗校验 taskProviderIds：仅保留合法任务键名，且目标 providerId 为非空字符串并存在于恢复后的 providers 列表中
        final rawTaskProviderIds = multiAiSettingsJson['taskProviderIds'];
        if (rawTaskProviderIds is Map) {
          final sanitizedTaskIds = <String, String>{};
          for (final entry in rawTaskProviderIds.entries) {
            final rawKey = entry.key;
            final rawValue = entry.value;
            if (rawKey is! String || rawValue is! String) {
              continue;
            }
            final task = AITask.tryParse(rawKey);
            final normalizedProviderId = rawValue.trim();
            if (task != null &&
                normalizedProviderId.isNotEmpty &&
                restoredProviderIdSet.contains(normalizedProviderId)) {
              sanitizedTaskIds[task.storageKey] = normalizedProviderId;
            }
          }
          multiAiSettingsJson['taskProviderIds'] = sanitizedTaskIds;
        } else {
          multiAiSettingsJson.remove('taskProviderIds');
        }

        // 同步清洗校验 lightProviderId 与 routingMode
        final rawLightProviderId = multiAiSettingsJson['lightProviderId'];
        if (rawLightProviderId is String &&
            rawLightProviderId.trim().isNotEmpty &&
            restoredProviderIdSet.contains(rawLightProviderId.trim())) {
          multiAiSettingsJson['lightProviderId'] = rawLightProviderId.trim();
        } else {
          multiAiSettingsJson.remove('lightProviderId');
        }
        final rawRoutingMode = multiAiSettingsJson['routingMode'];
        if (rawRoutingMode is! String ||
            AIRoutingMode.tryParse(rawRoutingMode) == null) {
          multiAiSettingsJson.remove('routingMode');
        }
        if (multiAiSettingsJson['customRoutingInitialized'] is! bool) {
          multiAiSettingsJson.remove('customRoutingInitialized');
        }

        final multiAiSettings = MultiAISettings.fromJson(multiAiSettingsJson);

        // A backup controls provider IDs and URLs, but does not authorize sending
        // this device's saved credentials to a different origin. Invalidate keys
        // before publishing any restored settings or installing imported keys.
        for (final provider in multiAiSettings.providers) {
          final origin = _httpOrigin(provider.apiUrl);
          final previousProviders = _multiAISettings.providers.where(
            (previous) => previous.id == provider.id,
          );
          if (origin == null ||
              previousProviders.isEmpty ||
              previousProviders.any(
                (previous) => _httpOrigin(previous.apiUrl) != origin,
              )) {
            await apiKeyManager.removeProviderApiKey(provider.id);
          }
        }
        for (final entry in restoredProviderKeys.entries) {
          await apiKeyManager.saveProviderApiKey(entry.key, entry.value);
        }
        await saveMultiAISettings(multiAiSettings);
      }

      // 恢复单provider遗留AI设置（仅当对应provider未被multi_ai覆盖时）
      if (backupData.containsKey('ai_settings') &&
          backupData['ai_settings'] is Map) {
        final aiSettingsJson = Map<String, dynamic>.from(
          backupData['ai_settings'] as Map,
        );
        if (aiSettingsJson['apiKey'] is! String) {
          aiSettingsJson.remove('apiKey');
        }
        if (aiSettingsJson['api_key'] is! String) {
          aiSettingsJson.remove('api_key');
        }
        final rawApiKey = aiSettingsJson['apiKey'] ?? aiSettingsJson['api_key'];
        if (rawApiKey is String && rawApiKey.trim().isNotEmpty) {
          const defaultProviderId = 'openai';
          if (!restoredProviderKeys.containsKey(defaultProviderId)) {
            await apiKeyManager.saveProviderApiKey(
              defaultProviderId,
              rawApiKey.trim(),
            );
          }
        }
        final aiSettings = AISettings.fromJson(aiSettingsJson);
        await updateAISettings(aiSettings);
      }

      // 恢复本地AI设置
      if (backupData.containsKey('local_ai_settings') &&
          backupData['local_ai_settings'] is Map) {
        final localAiSettingsJson = Map<String, dynamic>.from(
          backupData['local_ai_settings'] as Map,
        );
        final localAiSettings = LocalAISettings.fromJson(localAiSettingsJson);
        await saveLocalAISettings(localAiSettings);
      }

      // 恢复应用设置
      if (backupData.containsKey('app_settings') &&
          backupData['app_settings'] is Map) {
        final appSettingsJson = Map<String, dynamic>.from(
          backupData['app_settings'] as Map,
        );
        var appSettings = AppSettings.fromJson(appSettingsJson);

        // 将 requireBiometricForHidden 视为设备级本地安全策略：
        // - 本机已启用且生物识别可用时，禁止备份将其静默降级为 false（仅允许在偏好页经验证后关闭）；
        // - 本机硬件不支持或未设置生物识别时，强制置为 false，防止跨设备恢复后锁死。
        if (_appSettings.requireBiometricForHidden ||
            appSettings.requireBiometricForHidden) {
          final biometricAvailable =
              await BiometricService().isBiometricAvailable();
          if (!biometricAvailable) {
            appSettings = appSettings.copyWith(
              requireBiometricForHidden: false,
            );
          } else if (_appSettings.requireBiometricForHidden) {
            appSettings = appSettings.copyWith(requireBiometricForHidden: true);
          }
        }
        await updateAppSettings(appSettings);
      }

      // 恢复主题模式（防御性解析，防止类型不匹配与索引越界）
      if (backupData.containsKey('theme_mode')) {
        final rawThemeMode = backupData['theme_mode'];
        int? themeModeIndex;
        if (rawThemeMode is int) {
          themeModeIndex = rawThemeMode;
        } else if (rawThemeMode is num) {
          themeModeIndex = (rawThemeMode.isFinite && rawThemeMode % 1 == 0)
              ? rawThemeMode.toInt()
              : null;
        } else if (rawThemeMode is String) {
          themeModeIndex = int.tryParse(rawThemeMode);
        }

        if (themeModeIndex != null &&
            themeModeIndex >= 0 &&
            themeModeIndex < ThemeMode.values.length) {
          final themeMode = ThemeMode.values[themeModeIndex];
          await updateThemeMode(themeMode);
        } else if (rawThemeMode != null) {
          logWarning('忽略无效的主题模式: $rawThemeMode', source: 'SettingsService');
        }
      }

      // 恢复主题风格与墨色配置（防御性解析）
      if (backupData.containsKey('theme_style')) {
        final rawStyle = backupData['theme_style'];
        if (rawStyle == null) {
          await _mmkv.remove(ThemeStyle.storageKey);
        } else if (rawStyle is String && rawStyle.trim().isNotEmpty) {
          await _mmkv.setString(
            ThemeStyle.storageKey,
            ThemeStyle.fromName(rawStyle.trim()).name,
          );
        }
      }
      for (final accentKey in const [
        'theme_accent_material',
        'theme_accent_paper',
        'theme_accent_plain',
      ]) {
        if (backupData.containsKey(accentKey)) {
          final rawAccent = backupData[accentKey];
          if (rawAccent == null) {
            await _mmkv.remove(accentKey);
          } else if (rawAccent is String && rawAccent.trim().isNotEmpty) {
            await _mmkv.setString(accentKey, rawAccent.trim());
          }
        }
      }
      if (backupData.containsKey('custom_color')) {
        final rawColor = backupData['custom_color'];
        if (rawColor == null) {
          await _mmkv.remove('custom_color');
        } else if (rawColor is int) {
          await _mmkv.setInt('custom_color', rawColor);
        } else if (rawColor is num && rawColor.isFinite && rawColor % 1 == 0) {
          await _mmkv.setInt('custom_color', rawColor.toInt());
        }
      }
      if (backupData.containsKey('use_custom_color')) {
        final rawUseCustom = backupData['use_custom_color'];
        if (rawUseCustom == null) {
          await _mmkv.remove('use_custom_color');
        } else if (rawUseCustom is bool) {
          await _mmkv.setBool('use_custom_color', rawUseCustom);
        }
      }
      if (backupData.containsKey('use_dynamic_color')) {
        final rawUseDynamic = backupData['use_dynamic_color'];
        if (rawUseDynamic == null) {
          await _mmkv.remove('use_dynamic_color');
        } else if (rawUseDynamic is bool) {
          await _mmkv.setBool('use_dynamic_color', rawUseDynamic);
        }
      }

      // 恢复智能推送设置与独立投递历史
      Map<String, dynamic>? decodeJsonObject(Object? rawValue) {
        if (rawValue is Map) {
          return Map<String, dynamic>.from(rawValue);
        }
        if (rawValue is String && rawValue.trim().isNotEmpty) {
          try {
            final decoded = json.decode(rawValue);
            if (decoded is Map) {
              return Map<String, dynamic>.from(decoded);
            }
          } catch (_) {}
        }
        return null;
      }

      Map<String, dynamic>? restoredSmartPushMap;
      if (backupData.containsKey('smart_push_settings_v2')) {
        restoredSmartPushMap = decodeJsonObject(
          backupData['smart_push_settings_v2'],
        );
        if (restoredSmartPushMap != null) {
          await _mmkv.setString(
            'smart_push_settings_v2',
            json.encode(restoredSmartPushMap),
          );
        }
      }

      if (backupData.containsKey('smart_push_delivery_history_v1')) {
        final rawHistory = backupData['smart_push_delivery_history_v1'];
        if (rawHistory == null) {
          await _mmkv.remove('smart_push_delivery_history_v1');
        } else {
          final historyMap = decodeJsonObject(rawHistory);
          if (historyMap != null) {
            await _mmkv.setString(
              'smart_push_delivery_history_v1',
              json.encode(historyMap),
            );
          }
        }
      } else if (restoredSmartPushMap != null) {
        final rawTime = restoredSmartPushMap['lastPushTime'];
        final validTime =
            rawTime is String && DateTime.tryParse(rawTime) != null
                ? rawTime
                : null;
        final validIds = restoredSmartPushMap['recentlyPushedNoteIds'] is List
            ? (restoredSmartPushMap['recentlyPushedNoteIds'] as List)
                .map((e) => e.toString())
                .where((id) => id.isNotEmpty)
                .toList()
            : const <String>[];
        if (validTime == null && validIds.isEmpty) {
          await _mmkv.remove('smart_push_delivery_history_v1');
        } else {
          await _mmkv.setString(
            'smart_push_delivery_history_v1',
            json.encode(<String, dynamic>{
              'lastPushTime': validTime,
              'recentlyPushedNoteIds': validIds,
            }),
          );
        }
      }

      // 恢复/记录 device_id（不覆盖本地已有，仅在本地不存在时写入，保持源ID可用于审计）
      if (backupData.containsKey('device_id')) {
        final remoteId = backupData['device_id'];
        if ((_mmkv.getString(_deviceIdKey) ?? '').isEmpty &&
            remoteId is String &&
            remoteId.trim().isNotEmpty) {
          await _mmkv.setString(_deviceIdKey, remoteId.trim());
        }
      }

      try {
        await AppTheme.reloadCurrentInstance();
      } catch (_) {}

      try {
        await SmartPushService.reloadCurrentInstance();
      } catch (_) {}

      notifyListeners();
      logDebug('设置数据恢复完成');
    } catch (e) {
      AppLogger.e('设置数据恢复失败', error: e, source: 'SettingsService');
      rethrow;
    }
  }

  /// Compare destinations using canonical scheme, host and effective port.
  /// Invalid or unknown destinations must never authorize credential reuse.
  static String? _httpOrigin(String apiUrl) {
    final uri = Uri.tryParse(apiUrl.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return null;
    }
    return uri.origin;
  }

  /// 获取或生成设备唯一ID（持久化）
  String getOrCreateDeviceId() {
    final existing = _mmkv.getString(_deviceIdKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final newId =
        '${DateTime.now().millisecondsSinceEpoch}_${UniqueKey().hashCode.toRadixString(16)}';
    // 同步方法内无法 await，使用 unawaited + 内部自处理错误，避免写入失败被静默吞掉
    unawaited(_persistDeviceId(newId));
    return newId;
  }

  /// 持久化设备ID，写入失败时明确记录（设备ID丢失会导致同步身份漂移）
  Future<void> _persistDeviceId(String deviceId) async {
    try {
      final success = await _mmkv.setString(_deviceIdKey, deviceId);
      if (!success) {
        AppLogger.e(
          '设备ID持久化失败：MMKV setString 返回 false，下次启动可能生成新的设备ID',
          source: 'SettingsService',
        );
      }
    } catch (e, s) {
      AppLogger.e(
        '设备ID持久化异常',
        error: e,
        stackTrace: s,
        source: 'SettingsService',
      );
    }
  }

  /// 获取自定义字符串设置
  Future<String?> getCustomString(String key) async {
    await _mmkv.init();
    return _mmkv.getString(key);
  }

  /// 设置自定义字符串设置
  Future<void> setCustomString(String key, String value) async {
    await _mmkv.init();
    await _mmkv.setString(key, value);
  }

  /// 删除自定义设置键
  Future<bool> removeCustomKey(String key) async {
    await _mmkv.init();
    final removed = await _mmkv.remove(key);
    if (!removed) {
      logWarning('删除自定义设置键失败: $key', source: 'SettingsService');
    }
    return removed;
  }

  /// 迁移遗留的明文API密钥到安全存储，并彻底清理 SharedPreferences 与 MMKV 中的明文密钥
  Future<void> _secureLegacyApiKey() async {
    final apiKeyManager = APIKeyManager();

    // 1. 处理遗留单 Provider AI 设置 (_aiSettings)
    if (_aiSettings.apiKey.isNotEmpty) {
      String? providerId = _multiAISettings.currentProviderId;
      if (providerId == null) {
        final providers = _multiAISettings.providers;
        if (providers.any((p) => p.id == 'openai')) {
          providerId = 'openai';
        } else {
          final nonDefault = providers.where((p) => p.id != 'default');
          providerId = nonDefault.isNotEmpty ? nonDefault.first.id : 'openai';
        }
      }

      try {
        final hasSecureKey = await apiKeyManager.hasValidProviderApiKey(
          providerId,
        );
        if (!hasSecureKey) {
          await apiKeyManager.saveProviderApiKey(
            providerId,
            _aiSettings.apiKey,
          );
          logDebug(
            'Migrated legacy plaintext API key to SecureStorage for provider: $providerId',
          );
        }
      } catch (e) {
        logWarning(
          'Error securing legacy API key: $e',
          source: 'SettingsService',
        );
      }

      _aiSettings = _aiSettings.copyWith(apiKey: '');
    }

    // 清理 _aiSettingsKey 中的明文 apiKey
    await _scrubKeyFromStorage(_aiSettingsKey, 'apiKey');

    // 2. 处理遗留多 Provider AI 设置 (_multiAiSettingsKey) 中可能残存的明文 API Key
    await _migrateAndScrubMultiAiKeys(apiKeyManager);
  }

  /// 检查 MMKV 和 SharedPreferences 中的 _multiAiSettingsKey，
  /// 将所有 provider 的明文 apiKey 迁移至 APIKeyManager，并从持久化存储中清除 apiKey 字段。
  Future<void> _migrateAndScrubMultiAiKeys(APIKeyManager apiKeyManager) async {
    final rawMmkv = _mmkv.getString(_multiAiSettingsKey);
    final rawPrefs = _prefs.getString(_multiAiSettingsKey);

    for (final rawJson in [rawMmkv, rawPrefs]) {
      if (rawJson == null || rawJson.isEmpty) continue;
      try {
        final decoded = json.decode(rawJson);
        if (decoded is Map<String, dynamic>) {
          final rawProviders =
              decoded['providers'] ?? decoded['availableProviders'];
          if (rawProviders is List) {
            for (final item in rawProviders) {
              if (item is Map<String, dynamic>) {
                final id = item['id'] as String?;
                final rawKey = (item['apiKey'] ?? item['api_key']) as String?;
                if (id != null &&
                    id.isNotEmpty &&
                    rawKey != null &&
                    rawKey.trim().isNotEmpty) {
                  final hasKey = await apiKeyManager.hasValidProviderApiKey(id);
                  if (!hasKey) {
                    await apiKeyManager.saveProviderApiKey(id, rawKey.trim());
                    logDebug(
                      'Migrated legacy multi-AI API key for provider: $id',
                    );
                  }
                }
              }
            }
          }
        }
      } catch (e) {
        logWarning(
          'Error parsing legacy multi-AI settings for key migration: $e',
          source: 'SettingsService',
        );
      }
    }

    // 从 MMKV 的 multi_ai_settings 中擦除所有 apiKey / api_key 字段
    if (rawMmkv != null &&
        (rawMmkv.contains('"apiKey"') || rawMmkv.contains('"api_key"'))) {
      try {
        final Map<String, dynamic> map = json.decode(rawMmkv);
        final rawProviders = map['providers'] ?? map['availableProviders'];
        if (rawProviders is List) {
          for (final p in rawProviders) {
            if (p is Map<String, dynamic>) {
              p.remove('apiKey');
              p.remove('api_key');
            }
          }
          final success = await _mmkv.setString(
            _multiAiSettingsKey,
            json.encode(map),
          );
          if (success) {
            logDebug(
              'Scrubbed plaintext API keys from MMKV _multiAiSettingsKey.',
            );
          } else {
            logWarning(
              'Failed to write scrubbed multi-AI settings to MMKV: setString returned false',
              source: 'SettingsService',
            );
          }
        }
      } catch (e) {
        logWarning(
          'Failed to scrub multi-AI keys from MMKV: $e',
          source: 'SettingsService',
        );
      }
    }

    // 从 SharedPreferences 中清理 multi_ai_settings 明文 Key
    if (rawPrefs != null &&
        (rawPrefs.contains('"apiKey"') || rawPrefs.contains('"api_key"'))) {
      try {
        final Map<String, dynamic> map = json.decode(rawPrefs);
        final rawProviders = map['providers'] ?? map['availableProviders'];
        if (rawProviders is List) {
          for (final p in rawProviders) {
            if (p is Map<String, dynamic>) {
              p.remove('apiKey');
              p.remove('api_key');
            }
          }
          final success = await _prefs.setString(
            _multiAiSettingsKey,
            json.encode(map),
          );
          if (success) {
            logDebug(
              'Scrubbed plaintext API keys from SharedPreferences _multiAiSettingsKey.',
            );
          } else {
            logWarning(
              'Failed to write scrubbed multi-AI settings to SharedPreferences: setString returned false',
              source: 'SettingsService',
            );
          }
        }
      } catch (e) {
        logWarning(
          'Failed to scrub multi-AI keys from SharedPreferences: $e',
          source: 'SettingsService',
        );
      }
    }
  }

  /// 擦除指定 storageKey 中 Map 的 targetField 字段（同时支持 MMKV 与 SharedPreferences）
  Future<void> _scrubKeyFromStorage(
    String storageKey,
    String targetField,
  ) async {
    final fieldsToScrub =
        targetField == 'apiKey' ? ['apiKey', 'api_key'] : [targetField];

    // MMKV
    try {
      final rawMmkv = _mmkv.getString(storageKey);
      if (rawMmkv != null &&
          fieldsToScrub.any((f) => rawMmkv.contains('"$f"'))) {
        final Map<String, dynamic> map = json.decode(rawMmkv);
        bool changed = false;
        for (final field in fieldsToScrub) {
          if (map.containsKey(field)) {
            map.remove(field);
            changed = true;
          }
        }
        if (changed) {
          final success = await _mmkv.setString(storageKey, json.encode(map));
          if (success) {
            logDebug('Scrubbed $fieldsToScrub from MMKV key $storageKey');
          } else {
            logWarning(
              'Failed to scrub $fieldsToScrub from MMKV ($storageKey): setString returned false',
              source: 'SettingsService',
            );
          }
        }
      }
    } catch (e) {
      logWarning(
        'Failed to scrub $targetField from MMKV ($storageKey): $e',
        source: 'SettingsService',
      );
    }

    // SharedPreferences
    try {
      final rawPrefs = _prefs.getString(storageKey);
      if (rawPrefs != null &&
          fieldsToScrub.any((f) => rawPrefs.contains('"$f"'))) {
        final Map<String, dynamic> map = json.decode(rawPrefs);
        bool changed = false;
        for (final field in fieldsToScrub) {
          if (map.containsKey(field)) {
            map.remove(field);
            changed = true;
          }
        }
        if (changed) {
          final success = await _prefs.setString(storageKey, json.encode(map));
          if (success) {
            logDebug(
              'Scrubbed $fieldsToScrub from SharedPreferences key $storageKey',
            );
          } else {
            logWarning(
              'Failed to scrub $fieldsToScrub from SharedPreferences ($storageKey): setString returned false',
              source: 'SettingsService',
            );
          }
        }
      }
    } catch (e) {
      logWarning(
        'Failed to scrub $targetField from SharedPreferences ($storageKey): $e',
        source: 'SettingsService',
      );
    }
  }
}
