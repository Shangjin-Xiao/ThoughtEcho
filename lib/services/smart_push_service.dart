import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:android_alarm_manager_plus/android_alarm_manager_plus.dart';
import 'package:workmanager/workmanager.dart'; // Add this import
import 'package:timezone/timezone.dart' as tz;
import 'package:timezone/data/latest.dart' as tz_data;
import 'package:permission_handler/permission_handler.dart';
import 'package:device_info_plus/device_info_plus.dart';

import '../gen_l10n/app_localizations.dart';
import '../models/app_settings.dart';
import '../models/smart_push_settings.dart';
import '../models/quote_model.dart';
import '../pages/home_page.dart';
import '../utils/app_navigator_key.dart';
import 'api_service.dart';
import 'clipboard_service.dart';
import 'database_service.dart';
import 'app_preferences_service.dart';
import 'location_service.dart';
import 'weather_service.dart';
import '../utils/app_logger.dart';
import '../utils/localization_resolver.dart';
import '../utils/platform_helper.dart';
import '../utils/string_utils.dart';
import 'background_push_handler.dart';
import 'memory_interaction_ledger.dart';
import 'memory_recommendation_engine.dart';
import 'smart_push_analytics.dart';
import 'smart_push_computation.dart';
import '../models/home_card_slot.dart';
import 'pico_ble_service.dart'; // 引入以支持自动推送到硬件
import '../core/config/distribution_config.dart';

part 'smart_push/smart_push_scheduling.dart';
part 'smart_push/smart_push_platform.dart';
part 'smart_push/smart_push_notification.dart';
part 'smart_push/smart_push_execution.dart';
part 'smart_push/smart_push_content.dart';
part 'smart_push/smart_push_permissions.dart';

/// 智能推送服务
///
/// 负责根据用户设置筛选笔记并触发推送通知
/// 支持混合模式：
/// - Android: 使用 WorkManager/AlarmManager 实现精确定时
/// - iOS: 使用本地通知调度
/// - 所有平台: 支持前台即时推送
///
/// SOTA 功能 (v2):
/// - 响应性热图：基于用户 App 打开时间自动优化推送时段
/// - 疲劳预防：虚拟预算系统 + 冷却机制
/// - Thompson Sampling：内容选择的探索-利用平衡
/// - 效果追踪：Time-to-Open, 交互反馈学习
class SmartPushService extends ChangeNotifier {
  final DatabaseService _databaseService;
  final AppPreferencesService _mmkv;
  final LocationService _locationService;
  final FlutterLocalNotificationsPlugin _notificationsPlugin;
  WeatherService? _weatherService;

  /// SOTA 智能推送分析器
  late final SmartPushAnalytics _analytics;

  /// 跨端（智能推送 + 首页回忆卡组）统一互动冷却与偏好账本
  late final MemoryInteractionLedger _interactionLedger;

  static const String _settingsKey = 'smart_push_settings_v2';
  static const String _legacySettingsKey = 'smart_push_settings';
  static const String _autoStartGrantedKey = 'smart_push_auto_start_granted';
  static const int _androidAlarmId = 888;
  static const int _dailyQuoteAlarmId = 988;
  static const int kAndroidPreScheduleDays = 3;
  static const int _preScheduledNotificationBaseId = 100000000;
  static const int _dailyQuoteSlotCode = 99;
  static const String _preScheduledEntriesKey =
      'smart_push_prescheduled_entries_v1';
  static const String _settingsEpochKey = 'smart_push_settings_epoch_v1';
  static const String _scheduleEpochKey = 'smart_push_schedule_epoch_v1';
  static const String _notificationCommitSeqKey =
      'smart_push_notification_commit_seq_v1';
  static const String _scheduleCrossIsolateLockName = 'smart_push_schedule_v1';
  static final Object _scheduleCommitLockZoneKey = Object();
  static const String _deliveryHistoryKey = 'smart_push_delivery_history_v1';
  static const String _deviceTimeZoneKey = 'smart_push_device_timezone_v1';
  static const String _immediateNotificationSeqKey =
      'smart_push_immediate_notif_seq_v1';
  static const String _preScheduleRenewalUniqueName =
      'smart_push_preschedule_renew';
  static const Duration _preScheduleRenewalFrequency = Duration(hours: 24);
  static const Duration _deliveredEntryRetention = Duration(days: 7);
  static const Duration _resumeRefreshMinInterval = Duration(hours: 6);
  static const int _preScheduleOnlineQuoteTimeoutSeconds = 5;
  static const int _maxOnlineQuoteDedupAttempts = 2;
  static const String _notificationChannelId = 'smart_push_channel';
  static const String _notificationChannelName = '智能推送';
  static const String kFavoriteNotificationActionId =
      'smart_push_favorite_note';
  static const String kFavoriteSyncPortName =
      'thoughtecho_smart_push_favorite_sync_v1';
  static final RegExp _notificationNoteIdPattern = RegExp(
    r'^[0-9a-fA-F-]{32,36}$',
  );
  static const String _scheduledTimesKey = 'smart_push_scheduled_times_today';
  static const String _lastDailyQuoteKey = 'smart_push_last_daily_quote';
  static const String _lastDailyQuoteDateKey =
      'smart_push_last_daily_quote_date';
  static const String _pendingHomeDailyQuoteKey =
      'smart_push_pending_home_daily_quote';
  static const String _dailyQuotePushedDateKey =
      'smart_push_daily_quote_pushed_date';
  static const String _appSettingsKey = 'app_settings';

  /// 是否允许推送时向树莓派 Pico 墨水屏做 BLE 广播。
  ///
  /// 默认关闭：绝大多数用户没有这块硬件，而一旦调用 flutter_blue_plus，
  /// iOS 就会初始化 CBCentralManager 并弹系统蓝牙授权框 —— 对没有硬件的
  /// 用户纯属打扰。需要用的人调 [setPicoBleEnabled] 打开即可。
  static const String _picoBleEnabledKey = 'smart_push_pico_ble_enabled';

  /// 今日智能推送是否已执行过（任意内容类型）
  static const String _todayPushedDateKey = 'smart_push_today_pushed_date';

  /// 今日智能推送已发送过的用户笔记 ID 列表
  static const String _todayPushedNoteIdsKey =
      'smart_push_today_pushed_note_ids';

  /// 今日是否已推送过每日一言（智能推送流程内）
  static const String _todayDailyQuotePushedKey =
      'smart_push_today_daily_quote_pushed';

  static SmartPushService? _currentInstance;
  static SmartPushService? get currentInstance => _currentInstance;

  /// 重载当前前台实例的设置并重新调度推送
  static Future<void> reloadCurrentInstance() async {
    await _currentInstance?.reloadFromStorage();
  }

  SmartPushSettings _settings = SmartPushSettings.defaultSettings();
  SmartPushSettings get settings => _settings;

  /// 获取分析器实例
  SmartPushAnalytics get analytics => _analytics;

  /// 获取跨端互动账本实例（供首页回忆卡组与智能推送共享冷却和偏好信号）
  MemoryInteractionLedger get interactionLedger => _interactionLedger;

  /// 待在记录页（Tab 1）滚动定位的笔记 ID（一次性消费）
  ///
  /// 由 [requestNoteLocation] 写入，并通过 [notifyListeners] 通知 [HomePage] 原地定位。
  String? _pendingTargetNoteId;
  String? get pendingTargetNoteId => _pendingTargetNoteId;

  /// 请求把记录页定位到某条笔记（App 已在前台）。
  ///
  /// 不只是通知点击才需要定位：探索页的笔记预览点开也走这里。
  /// [HomePage] 已经在监听这个字段并交给 HomeTargetNavigation
  /// （切 tab → 等标签就绪 → 带重试地滚动定位），不必再铺第二条通路。
  void requestNoteLocation(String noteId) {
    if (noteId.isEmpty) return;
    _pendingTargetNoteId = noteId;
    notifyListeners();
  }

  /// 消费并清除待定位的笔记 ID，返回 ID 值（调用方应立即处理）
  String? consumePendingTargetNoteId() {
    final id = _pendingTargetNoteId;
    if (id != null) {
      _pendingTargetNoteId = null;
      // 不调用 notifyListeners，避免 HomeState 因 null 再次响应
    }
    return id;
  }

  /// 智能推送通知点击后待在首页（Tab 0）往日回忆卡片展示的笔记 ID（一次性消费）
  String? _pendingHomeMemoryNoteId;
  String? get pendingHomeMemoryNoteId => _pendingHomeMemoryNoteId;

  /// 请求在首页（Tab 0）往日回忆卡片展示指定笔记。
  void requestHomeMemoryDisplay(String noteId) {
    if (noteId.isEmpty) return;
    _pendingHomeMemoryNoteId = noteId;
    notifyListenersFromParts();
  }

  /// 消费并清除待在首页展示的往日回忆笔记 ID。
  String? consumePendingHomeMemoryNoteId() {
    final id = _pendingHomeMemoryNoteId;
    if (id != null) {
      _pendingHomeMemoryNoteId = null;
    }
    return id;
  }

  /// 每日一言通知点击后请求首页（Tab 0）聚焦每日一言卡片（一次性消费）
  bool _pendingHomeDailyQuoteFocus = false;
  bool get pendingHomeDailyQuoteFocus => _pendingHomeDailyQuoteFocus;

  /// 消费并清除首页每日一言卡片聚焦请求。
  bool consumePendingHomeDailyQuoteFocus() {
    final pending = _pendingHomeDailyQuoteFocus;
    _pendingHomeDailyQuoteFocus = false;
    return pending;
  }

  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;

  /// 推送时是否向 Pico 墨水屏做 BLE 广播（默认关闭，见 [_picoBleEnabledKey]）
  bool get picoBleEnabled => _mmkv.getBool(_picoBleEnabledKey) ?? false;

  /// 开关 Pico 墨水屏 BLE 广播
  Future<void> setPicoBleEnabled(bool enabled) async {
    await _mmkv.setBool(_picoBleEnabledKey, enabled);
    notifyListeners();
  }

  final Random _random = Random();
  final bool? _isAndroidOverride;
  final bool? _isIOSOverride;
  final String? _timeZoneOverride;
  final ({String name, Duration offset}) Function()?
      _localTimeZoneProbeOverride;
  final Future<bool> Function()? _canScheduleExactAlarmsOverride;
  final Future<PushPermissionStatus> Function()? _permissionStatusOverride;
  final Future<void> Function()? _openSystemAppSettingsOverride;
  final Future<void> Function()? _registerPreScheduleRenewalOverride;
  final Future<void> Function()? _cancelPreScheduleRenewalOverride;
  final String? _scheduleLockFilePathOverride;
  final DateTime Function() _nowProvider;

  DateTime? _lastScheduleRefreshAt;
  bool? _lastScheduledExactAlarmGranted;
  bool _isRefreshingOnResume = false;
  bool _isDisposed = false;
  bool _databaseListenerAttached = false;
  int? _lastObservedDbMutationEpoch;
  bool _legacyAndroidTasksCleared = false;
  int _scheduleGeneration = 0;
  int _settingsMutationGeneration = 0;
  String? _latestAuthoritativeSettingsJson;
  final Set<int> _inFlightImmediateSmartNotificationIds = <int>{};
  Future<void> _pendingScheduleOp = Future<void>.value();
  Future<void> _pendingAccountingOp = Future<void>.value();
  Future<void> _pendingEpochBump = Future<void>.value();

  bool get _isAndroid => _isAndroidOverride ?? PlatformHelper.isAndroid;
  bool get _isIOS => _isIOSOverride ?? PlatformHelper.isIOS;
  DateTime _now() => _nowProvider();

  @visibleForTesting
  Future<void> waitForPendingScheduleForTest() => _pendingScheduleOp;

  bool _isScheduleGenerationCurrent(int generation) =>
      !_isDisposed && generation == _scheduleGeneration;

  bool _isSettingsMutationGenerationCurrent(int settingsGeneration) =>
      !_isDisposed && settingsGeneration == _settingsMutationGeneration;

  int _readStoredSettingsEpoch() {
    final raw = _mmkv.getString(_settingsEpochKey);
    if (raw == null || raw.isEmpty) return 0;
    return int.tryParse(raw) ?? 0;
  }

  int _readStoredScheduleEpoch() {
    final raw = _mmkv.getString(_scheduleEpochKey);
    if (raw == null || raw.isEmpty) return 0;
    return int.tryParse(raw) ?? 0;
  }

  int _readStoredNotificationCommitSeq() {
    final raw = _mmkv.getString(_notificationCommitSeqKey);
    if (raw == null || raw.isEmpty) return 0;
    return int.tryParse(raw) ?? 0;
  }

  Future<int> _nextNotificationCommitSeq() async {
    await _reloadSharedStorageIfSupported();
    final nextSeq = _readStoredNotificationCommitSeq() + 1;
    await _mmkv.setString(_notificationCommitSeqKey, nextSeq.toString());
    return nextSeq;
  }

  Future<T> _withScheduleCommitLock<T>(Future<T> Function() action) {
    if (Zone.current[_scheduleCommitLockZoneKey] == true) {
      return action();
    }
    return PlatformHelper.withCrossIsolateLock<T>(
      _scheduleCrossIsolateLockName,
      () => runZoned(
        action,
        zoneValues: <Object?, Object?>{_scheduleCommitLockZoneKey: true},
      ),
      customLockFilePath: _scheduleLockFilePathOverride,
    );
  }

  Future<int> _bumpScheduleEpoch() {
    final completer = Completer<int>();
    final nextOp = _pendingEpochBump.then((_) async {
      try {
        await _mmkv.reload();
      } catch (_) {}
      final nextSchedule = _readStoredScheduleEpoch() + 1;
      await _mmkv.setString(_scheduleEpochKey, nextSchedule.toString());
      completer.complete(nextSchedule);
    });
    _pendingEpochBump = nextOp.catchError((Object e, StackTrace stack) {
      if (!completer.isCompleted) {
        completer.completeError(e, stack);
      }
    });
    return completer.future;
  }

  Future<int> _bumpSettingsEpoch() {
    final completer = Completer<int>();
    final nextOp = _pendingEpochBump.then((_) async {
      try {
        await _mmkv.reload();
      } catch (_) {}
      final nextSettings = _readStoredSettingsEpoch() + 1;
      final nextSchedule = _readStoredScheduleEpoch() + 1;
      await _mmkv.setString(_settingsEpochKey, nextSettings.toString());
      await _mmkv.setString(_scheduleEpochKey, nextSchedule.toString());
      completer.complete(nextSettings);
    });
    _pendingEpochBump = nextOp.catchError((Object e, StackTrace stack) {
      if (!completer.isCompleted) {
        completer.completeError(e, stack);
      }
    });
    return completer.future;
  }

  Future<void> _reloadSharedStorageIfSupported() async {
    try {
      await _mmkv.reload();
    } catch (_) {}
  }

  bool _areStoredSettingsAllDisabled() {
    try {
      final raw =
          _mmkv.getString(_settingsKey) ?? _mmkv.getString(_legacySettingsKey);
      if (raw == null || raw.isEmpty) return false;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return false;
      final parsed = SmartPushSettings.fromJson(decoded);
      return !parsed.enabled && !parsed.dailyQuotePushEnabled;
    } catch (_) {
      return false;
    }
  }

  bool _hasActiveReminderInStoredSettings() {
    try {
      final raw =
          _mmkv.getString(_settingsKey) ?? _mmkv.getString(_legacySettingsKey);
      if (raw == null || raw.isEmpty) return false;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return false;
      final parsed = SmartPushSettings.fromJson(decoded);
      return _hasActiveReminderScheduleConfig(parsed);
    } catch (_) {
      return false;
    }
  }

  Future<void> _enqueueScheduleOperation(
    Future<void> Function(int generation) action, {
    Future<Object?>? prerequisite,
  }) {
    final generation = ++_scheduleGeneration;
    final next = _pendingScheduleOp.then((_) async {
      if (prerequisite != null) {
        try {
          await prerequisite;
        } catch (_) {}
      }
      await _pendingAccountingOp;
      if (!_isScheduleGenerationCurrent(generation)) return;
      await action(generation);
    });
    _pendingScheduleOp = next.catchError((Object e, StackTrace stack) {
      AppLogger.w('推送调度队列执行异常', error: e, stackTrace: stack);
    });
    return next;
  }

  /// 将单条增量调度（如 iOS 每日一言点击后续订下一日通知）串行排入 [_pendingScheduleOp]，
  /// 但不递增 [_scheduleGeneration]，避免取消正在并发规划常规提醒槽位的全量刷新（如 `handleAppResumed`）。
  Future<void> _enqueueNonInvalidatingScheduleOperation(
    Future<void> Function(
      int observedGeneration,
      int observedSettingsGeneration,
    ) action,
  ) {
    final observedGeneration = _scheduleGeneration;
    final observedSettingsGeneration = _settingsMutationGeneration;
    final next = _pendingScheduleOp.then((_) async {
      await _pendingAccountingOp;
      if (!_isScheduleGenerationCurrent(observedGeneration) ||
          !_isSettingsMutationGenerationCurrent(observedSettingsGeneration)) {
        return;
      }
      await action(observedGeneration, observedSettingsGeneration);
    });
    _pendingScheduleOp = next.catchError((Object e, StackTrace stack) {
      AppLogger.w('推送增量调度队列执行异常', error: e, stackTrace: stack);
    });
    return next;
  }

  String _currentDailyQuoteSourceFingerprint([AppSettings? appSettings]) {
    final settings = appSettings ?? _loadStoredAppSettings();
    final categories = List<String>.from(settings.apiNinjasCategories)..sort();
    return '${settings.useLocalQuotesOnly}|'
        '${settings.offlineQuoteSource}|'
        '${settings.dailyQuoteProvider}|'
        '${settings.hitokotoType}|'
        '${categories.join(",")}|'
        '${settings.localeCode ?? ""}';
  }

  SmartPushService({
    required DatabaseService databaseService,
    required LocationService locationService,
    AppPreferencesService? mmkvService,
    FlutterLocalNotificationsPlugin? notificationsPlugin,
    WeatherService? weatherService,
    SmartPushAnalytics? analytics,
    @visibleForTesting bool? isAndroidOverride,
    @visibleForTesting bool? isIOSOverride,
    @visibleForTesting String? timeZoneOverride,
    @visibleForTesting
    ({String name, Duration offset}) Function()? localTimeZoneProbeOverride,
    @visibleForTesting Future<bool> Function()? canScheduleExactAlarmsOverride,
    @visibleForTesting
    Future<PushPermissionStatus> Function()? permissionStatusOverride,
    @visibleForTesting Future<void> Function()? openSystemAppSettingsOverride,
    @visibleForTesting
    Future<void> Function()? registerPreScheduleRenewalOverride,
    @visibleForTesting
    Future<void> Function()? cancelPreScheduleRenewalOverride,
    @visibleForTesting String? scheduleLockFilePathOverride,
    @visibleForTesting DateTime Function()? nowProvider,
  })  : _databaseService = databaseService,
        _locationService = locationService,
        _mmkv = mmkvService ?? AppPreferencesService(),
        _notificationsPlugin =
            notificationsPlugin ?? FlutterLocalNotificationsPlugin(),
        _weatherService = weatherService,
        _isAndroidOverride = isAndroidOverride,
        _isIOSOverride = isIOSOverride,
        _timeZoneOverride = timeZoneOverride,
        _localTimeZoneProbeOverride = localTimeZoneProbeOverride,
        _canScheduleExactAlarmsOverride = canScheduleExactAlarmsOverride,
        _permissionStatusOverride = permissionStatusOverride,
        _openSystemAppSettingsOverride = openSystemAppSettingsOverride,
        _registerPreScheduleRenewalOverride =
            registerPreScheduleRenewalOverride,
        _cancelPreScheduleRenewalOverride = cancelPreScheduleRenewalOverride,
        _scheduleLockFilePathOverride = scheduleLockFilePathOverride,
        _nowProvider = nowProvider ?? DateTime.now {
    _analytics = analytics ?? SmartPushAnalytics(mmkvService: _mmkv);
    _interactionLedger = MemoryInteractionLedger(
      storage: _mmkv,
      nowProvider: _nowProvider,
    );
    _attachDatabaseListener();
    _currentInstance = this;
  }

  void _attachDatabaseListener() {
    try {
      _lastObservedDbMutationEpoch = DatabaseService.tryGetDataMutationEpoch(
        _databaseService,
      );
      _databaseService.addListener(_handleDatabaseChanged);
      _databaseListenerAttached = true;
    } catch (_) {
      _databaseListenerAttached = false;
    }
  }

  void _detachDatabaseListener() {
    if (!_databaseListenerAttached) return;
    try {
      _databaseService.removeListener(_handleDatabaseChanged);
    } catch (_) {}
    _databaseListenerAttached = false;
  }

  void _handleDatabaseChanged() {
    if (_isDisposed) return;
    final currentDbMutationEpoch = DatabaseService.tryGetDataMutationEpoch(
      _databaseService,
    );
    if (currentDbMutationEpoch != null) {
      if (_lastObservedDbMutationEpoch == currentDbMutationEpoch) {
        return;
      }
      _lastObservedDbMutationEpoch = currentDbMutationEpoch;
    }
    if (!_settings.enabled && !_settings.dailyQuotePushEnabled) return;
    if (!_isAndroid && !_isIOS) return;

    final hasTrackedPreScheduled = _loadTrackedPreScheduledEntries().isNotEmpty;
    if (!hasTrackedPreScheduled &&
        _isAndroid &&
        !DistributionConfig.isPlayStore &&
        (_lastScheduledExactAlarmGranted ?? true)) {
      return;
    }
    if (!hasTrackedPreScheduled &&
        !_isInitialized &&
        _scheduleGeneration == 0) {
      if (_isAndroid &&
          (DistributionConfig.isPlayStore ||
              _lastScheduledExactAlarmGranted == false)) {
        unawaited(_bumpScheduleEpoch().catchError((_) => 0));
      }
      return;
    }

    // 立即递增跨 Isolate 共享调度纪元，使后台并发续期的旧预计算计划失效，防止隐藏笔记正文被重新写入系统队列
    final epochBumpFuture = _bumpScheduleEpoch();

    unawaited(
      _scheduleNextPushWithPrerequisite(
        preserveDeliveredNotifications: true,
        prerequisite: epochBumpFuture,
      ).catchError((_) {}),
    );
  }

  /// 当每日一言提供商、分类、本地源开关或离线源范围发生变更时清理当日缓存并触发待发通知重排。
  Future<void> handleDailyQuoteSourceSettingsChanged() {
    final shouldReschedule = !_isDisposed &&
        (_settings.enabled || _settings.dailyQuotePushEnabled) &&
        (_isAndroid || _isIOS) &&
        (_isInitialized || _scheduleGeneration > 0);
    final invalidateAndBumpFuture = () async {
      try {
        await _mmkv.remove(_lastDailyQuoteKey);
        await _mmkv.remove(_lastDailyQuoteDateKey);
      } catch (_) {}
      if (shouldReschedule && !_isDisposed) {
        await _bumpScheduleEpoch();
      }
    }();
    if (!shouldReschedule) {
      return invalidateAndBumpFuture;
    }
    return _scheduleNextPushWithPrerequisite(
      preserveDeliveredNotifications: true,
      prerequisite: invalidateAndBumpFuture,
    ).catchError((_) {});
  }

  ReceivePort? _favoriteSyncPort;

  void _registerFavoriteSyncPort() {
    if (_isDisposed) return;
    _unregisterFavoriteSyncPort();
    try {
      final port = ReceivePort();
      IsolateNameServer.removePortNameMapping(kFavoriteSyncPortName);
      final registered = IsolateNameServer.registerPortWithName(
        port.sendPort,
        kFavoriteSyncPortName,
      );
      if (!registered) {
        port.close();
        return;
      }
      _favoriteSyncPort = port;
      port.listen((dynamic message) {
        if (_isDisposed || message is! Map) return;
        final quoteId = message['quoteId'];
        final favoriteCount = message['favoriteCount'];
        if (quoteId is String &&
            quoteId.isNotEmpty &&
            favoriteCount is int &&
            favoriteCount >= 0) {
          unawaited(
            _databaseService
                .syncExternalFavoriteCount(quoteId, favoriteCount)
                .catchError((Object e) {
              AppLogger.w('同步通知珍藏数到前台缓存失败: $e');
            }),
          );
        }
      });
    } catch (e) {
      AppLogger.w('注册通知珍藏跨 Isolate 同步端口失败: $e');
    }
  }

  void _unregisterFavoriteSyncPort() {
    final port = _favoriteSyncPort;
    _favoriteSyncPort = null;
    if (port != null) {
      try {
        IsolateNameServer.removePortNameMapping(kFavoriteSyncPortName);
      } catch (_) {}
      port.close();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _scheduleGeneration++;
    _settingsMutationGeneration++;
    _unregisterFavoriteSyncPort();
    _detachDatabaseListener();
    if (_currentInstance == this) {
      _currentInstance = null;
    }
    super.dispose();
  }

  bool _notificationPluginReady = false;

  @protected
  void notifyListenersFromParts() {
    notifyListeners();
  }

  // ================================================================
  // 每日一言内容去重（基于内容哈希，允许一天多条不同内容）
  // 放在主类中以便所有 extension part 文件共享访问
  // ================================================================

  /// 检查某条每日一言内容是否已在今天推送过
  bool _hasDailyQuoteContentPushed(String content) {
    final today = _now().toIso8601String().substring(0, 10);
    return _getDailyQuotePushedHashesForDate(today)
        .contains(_contentHash(content));
  }

  Set<String> _getDailyQuotePushedHashesForDate(String dateKey) {
    final pushedData = _mmkv.getString(_dailyQuotePushedDateKey);
    if (pushedData == null || !pushedData.startsWith('$dateKey|')) {
      return const <String>{};
    }
    final hashesStr = pushedData.substring(dateKey.length + 1);
    if (hashesStr.isEmpty) return const <String>{};
    return hashesStr.split(',').where((h) => h.isNotEmpty).toSet();
  }

  /// 标记某条每日一言内容已推送
  void _markDailyQuoteContentPushed(String content) {
    final today = _now().toIso8601String().substring(0, 10);
    final contentHash = _contentHash(content);

    final pushedData = _mmkv.getString(_dailyQuotePushedDateKey);
    String newData;

    if (pushedData != null && pushedData.startsWith('$today|')) {
      newData = '$pushedData,$contentHash';
    } else {
      newData = '$today|$contentHash';
    }

    _mmkv.setString(_dailyQuotePushedDateKey, newData);
  }

  /// 生成内容的简短哈希（用前 50 字符的 hashCode）
  String _contentHash(String content) {
    final key = content.length > 50 ? content.substring(0, 50) : content;
    return key.hashCode.toRadixString(36);
  }

  /// 获取最近 [window] 天内已推送过的每日一言内容哈希集合（兼容跨日去重）
  Set<String> _getRecentDeliveredDailyQuoteHashes({
    Duration window = _deliveredEntryRetention,
    DateTime? now,
  }) {
    final referenceNow = now ?? _now();
    final todayKey = referenceNow.toIso8601String().substring(0, 10);
    final hashes = <String>{
      ..._getDailyQuotePushedHashesForDate(todayKey),
    };
    final nowMs = referenceNow.millisecondsSinceEpoch;
    final cutoffMs = nowMs - window.inMilliseconds;
    for (final entry in _loadTrackedPreScheduledEntries()) {
      if (entry.epochMs <= 0 ||
          entry.epochMs > nowMs ||
          entry.epochMs < cutoffMs) {
        continue;
      }
      final quoteText =
          (entry.dailyQuoteData?['hitokoto'] as String?)?.trim() ?? '';
      if (quoteText.isNotEmpty) {
        hashes.add(_contentHash(quoteText));
      }
    }
    return hashes;
  }

  /// 判断每日一言数据是否来自在线提供商（排除本地笔记、离线占位、空状态及默认回退语录）
  static bool _isOnlineDailyQuotePayload(Map<String, dynamic> data) {
    final type = (data['type'] as String?)?.trim() ?? '';
    final provider = (data['provider'] as String?)?.trim() ?? '';
    return type != 'local' &&
        type != 'offline' &&
        type != 'local-empty' &&
        provider != 'offline' &&
        provider != 'default';
  }

  // ================================================================
  // 今日推送状态追踪（用于优化推送算法）
  // ================================================================

  /// 标记今日已推送
  void _markPushedToday() {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    _mmkv.setString(_todayPushedDateKey, today);
  }

  Set<String> _getTodayPushedNoteIds({DateTime? now}) {
    final today = (now ?? _now()).toIso8601String().substring(0, 10);
    final rawData = _mmkv.getString(_todayPushedNoteIdsKey);
    if (rawData == null || !rawData.startsWith('$today|')) return {};

    final idsStr = rawData.substring(today.length + 1);
    final ids = StringUtils.parseCommaSeparatedString(idsStr).toSet();
    return ids;
  }

  void _markNotePushedToday(String noteId) {
    if (noteId.isEmpty) return;

    final today = DateTime.now().toIso8601String().substring(0, 10);
    final ids = _getTodayPushedNoteIds()..add(noteId);
    _mmkv.setString(_todayPushedNoteIdsKey, '$today|${ids.join(',')}');
  }

  /// 检查今日在智能推送流程中是否已推送每日一言
  bool _hasDailyQuotePushedTodayInSmartPush() {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    return _mmkv.getString(_todayDailyQuotePushedKey) == today;
  }

  /// 标记今日智能推送流程中已推送每日一言
  void _markDailyQuotePushedTodayInSmartPush() {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    _mmkv.setString(_todayDailyQuotePushedKey, today);
  }

  /// 统一每日一言数据格式，确保首页与推送使用同一结构。
  static Map<String, dynamic>? normalizeDailyQuoteData(
    Map<String, dynamic>? rawData,
  ) {
    if (rawData == null) return null;

    final content =
        (rawData['hitokoto'] ?? rawData['content'])?.toString().trim() ?? '';
    if (content.isEmpty) return null;

    final fromWho =
        (rawData['from_who'] ?? rawData['author'] ?? '').toString().trim();
    final from = (rawData['from'] ?? rawData['source'] ?? '').toString().trim();
    final type = (rawData['type'] ?? '').toString().trim();
    final provider = (rawData['provider'] ?? '').toString().trim();
    final offlineQuoteSource =
        (rawData['offline_quote_source'] ?? '').toString().trim();
    final quoteSourceFingerprint =
        (rawData['quote_source_fingerprint'] ?? '').toString().trim();

    return {
      'hitokoto': content,
      'from_who': fromWho,
      'from': from,
      if (type.isNotEmpty) 'type': type,
      if (provider.isNotEmpty) 'provider': provider,
      if (rawData['local_quote_id'] is String)
        'local_quote_id': rawData['local_quote_id'],
      if (offlineQuoteSource.isNotEmpty)
        'offline_quote_source': offlineQuoteSource,
      if (quoteSourceFingerprint.isNotEmpty)
        'quote_source_fingerprint': quoteSourceFingerprint,
    };
  }

  static bool isWithinPushWindow(
    DateTime now,
    PushTimeSlot slot, {
    int toleranceMinutes = 10,
  }) {
    final slotTime = DateTime(
      now.year,
      now.month,
      now.day,
      slot.hour,
      slot.minute,
    );
    final diff = now.difference(slotTime).inMinutes;
    return diff >= 0 && diff <= toleranceMinutes;
  }

  static bool isWithinAnyPushWindow(
    DateTime now,
    Iterable<PushTimeSlot> slots, {
    int toleranceMinutes = 10,
  }) {
    return slots.any(
      (slot) =>
          isWithinPushWindow(now, slot, toleranceMinutes: toleranceMinutes),
    );
  }

  static bool isValidNotificationNoteId(String? noteId) {
    return noteId != null && _notificationNoteIdPattern.hasMatch(noteId);
  }

  static ({
    String? noteId,
    String? contentType,
    String? routeTarget,
    int? notificationId,
    int? scheduledEpochMs,
  }) parseNotificationPayload(String? payload, {int? fallbackNotificationId}) {
    String? noteId;
    String? contentType;
    String? routeTarget;
    int? notificationId = fallbackNotificationId;
    int? scheduledEpochMs;

    if (payload != null && payload.isNotEmpty) {
      if (payload.contains('contentType:')) {
        final parts = payload.split('|');
        for (final part in parts) {
          if (part.startsWith('contentType:')) {
            contentType = part.substring('contentType:'.length);
          } else if (part.startsWith('noteId:')) {
            final id = part.substring('noteId:'.length);
            if (isValidNotificationNoteId(id)) {
              noteId = id;
            }
          } else if (part.startsWith('routeTarget:')) {
            routeTarget = part.substring('routeTarget:'.length);
          } else if (part.startsWith('notificationId:')) {
            final parsedId = int.tryParse(
              part.substring('notificationId:'.length),
            );
            if (parsedId != null) {
              notificationId = parsedId;
            }
          } else if (part.startsWith('scheduledEpochMs:')) {
            final parsedEpochMs = int.tryParse(
              part.substring('scheduledEpochMs:'.length),
            );
            if (parsedEpochMs != null && parsedEpochMs > 0) {
              scheduledEpochMs = parsedEpochMs;
            }
          }
        }
      } else if (payload == 'dailyQuote') {
        contentType = 'dailyQuote';
      } else if (isValidNotificationNoteId(payload)) {
        noteId = payload;
      }
    }

    return (
      noteId: noteId,
      contentType: contentType,
      routeTarget: routeTarget,
      notificationId: notificationId,
      scheduledEpochMs: scheduledEpochMs,
    );
  }

  static String? buildNotificationPayload({
    String? noteId,
    required String contentType,
    String? routeTarget,
    int? notificationId,
    int? scheduledEpochMs,
  }) {
    if (contentType.isEmpty) return null;
    final parts = <String>['contentType:$contentType'];
    if (noteId != null && noteId.isNotEmpty) {
      parts.add('noteId:$noteId');
    }
    if (routeTarget != null && routeTarget.isNotEmpty) {
      parts.add('routeTarget:$routeTarget');
    }
    if (notificationId != null) {
      parts.add('notificationId:$notificationId');
    }
    if (scheduledEpochMs != null && scheduledEpochMs > 0) {
      parts.add('scheduledEpochMs:$scheduledEpochMs');
    }
    return parts.join('|');
  }

  @visibleForTesting
  Future<void> handleNotificationTapForTest(NotificationResponse response) =>
      _handleNotificationTapAsync(response);

  @visibleForTesting
  static String? notificationSummaryForTest(Quote note) => null;

  @visibleForTesting
  static String buildNotificationBodyForTest(Quote note) {
    // 必须按用户可见字符截断：substring 走的是 UTF-16 code unit，
    // 正好切在代理对中间就会留下半个 emoji，通道编码时被替换成 U+FFFD，
    // 通知里显示成一个"�"。StringUtils 已有按字素簇截断的实现，直接复用。
    final content = StringUtils.truncateForPreview(note.content, 100);
    final author = note.sourceAuthor?.trim() ?? '';
    final work = note.sourceWork?.trim() ?? '';
    final fallbackSource = note.source?.trim() ?? '';

    if (author.isNotEmpty && work.isNotEmpty) {
      return '"$content"\n—— $author 《$work》';
    }

    if (author.isNotEmpty) {
      return '"$content"\n—— $author';
    }

    if (work.isNotEmpty) {
      return '"$content"\n—— 《$work》';
    }

    if (fallbackSource.isNotEmpty) {
      return '"$content"\n—— 《$fallbackSource》';
    }

    return content;
  }

  static void replaceAppStackForNotification<T extends Object?>({
    required NavigatorState navigator,
    required Route<T> route,
  }) {
    navigator.pushAndRemoveUntil(route, (existingRoute) => false);
  }

  static DateTime nextScheduledDate({
    required DateTime now,
    required int hour,
    required int minute,
    required SmartPushSettings settings,
    bool respectsFrequency = true,
  }) {
    var scheduledDate = DateTime(now.year, now.month, now.day, hour, minute);
    final nowWallClock = DateTime(
      now.year,
      now.month,
      now.day,
      now.hour,
      now.minute,
      now.second,
      now.millisecond,
      now.microsecond,
    );

    if (scheduledDate.isBefore(nowWallClock)) {
      scheduledDate = DateTime(
        scheduledDate.year,
        scheduledDate.month,
        scheduledDate.day + 1,
        hour,
        minute,
      );
    }

    if (!respectsFrequency) {
      return scheduledDate;
    }

    final nextAllowedDate = settings.nextPushDateFrom(scheduledDate);
    return DateTime(
      nextAllowedDate.year,
      nextAllowedDate.month,
      nextAllowedDate.day,
      hour,
      minute,
    );
  }

  /// Generates a deterministic 32-bit notification ID per calendar date and slot
  /// so repeated scheduling updates/replaces pending entries without duplicates.
  static int deterministicPreScheduledNotificationId(
    DateTime scheduledDate, {
    int slotIndex = 0,
    bool isDailyQuote = false,
  }) {
    final dateCode = (scheduledDate.year % 100) * 10000 +
        scheduledDate.month * 100 +
        scheduledDate.day;
    final slotCode = isDailyQuote
        ? _dailyQuoteSlotCode
        : slotIndex.clamp(0, _dailyQuoteSlotCode - 1);
    return _preScheduledNotificationBaseId + dateCode * 100 + slotCode;
  }

  /// 设置天气服务（延迟注入）
  void setWeatherService(WeatherService service) {
    _weatherService = service;
    notifyListeners();
  }

  /// 获取自启动权限是否已手动授予（仅用于持久化状态，因为 Android 无法检测该权限）
  Future<bool> getAutoStartGranted() async {
    return _mmkv.getBool(_autoStartGrantedKey) ?? false;
  }

  /// 设置自启动权限已手动授予
  Future<void> setAutoStartGranted(bool granted) async {
    await _mmkv.setBool(_autoStartGrantedKey, granted);
    notifyListeners();
  }

  /// 初始化服务
  Future<void> initialize({bool recordAppOpenOnLaunch = false}) async {
    try {
      await _initializeTimezone();
      await _loadSettings();
      _registerFavoriteSyncPort();
      await _initializeNotifications();

      // 处理冷启动场景：检查 App 是否由通知点击启动
      await _handleLaunchNotification();

      if (recordAppOpenOnLaunch) {
        try {
          await _analytics.recordAppOpen(
            openedAt: tz.TZDateTime.from(_now(), tz.local),
          );
          AppLogger.d('SOTA: 已在首轮预调度前记录冷启动 App 打开时间');
        } catch (e) {
          AppLogger.w('SOTA: 冷启动记录 App 打开时间失败', error: e);
        }
      }

      AppLogger.i(
        'SmartPushService settings: enabled=${_settings.enabled}, dailyQuoteEnabled=${_settings.dailyQuotePushEnabled}',
      );

      // 检查精确闹钟权限状态（Android 12+，不主动弹窗，由设置页引导用户配置）
      if (_isAndroid) {
        final canScheduleExact = await _canScheduleExactAlarms();
        if (!canScheduleExact) {
          AppLogger.i('精确闹钟权限不可用，将使用系统预调度本地通知');
        }
      }

      // 每次启动时重新规划推送计划（保留通知栏中已送达的未读通知）
      if (_settings.enabled || _settings.dailyQuotePushEnabled) {
        await scheduleNextPush(preserveDeliveredNotifications: true);
      } else {
        // 如果都禁用了，确保取消所有计划
        await _cancelAllSchedules();
      }

      _isInitialized = true;
      notifyListeners();
      AppLogger.i('SmartPushService 初始化完成');
    } catch (e, stack) {
      AppLogger.e('SmartPushService 初始化失败', error: e, stackTrace: stack);
    }
  }

  /// 应用回到前台时按需刷新预调度队列（带节流与权限变更检测，避免重复调度）
  Future<void> handleAppResumed() async {
    if (!_isInitialized || _isRefreshingOnResume) return;
    if (!_settings.enabled && !_settings.dailyQuotePushEnabled) return;
    if (!_isAndroid && !_isIOS) return;

    _isRefreshingOnResume = true;
    try {
      final now = _now();
      var shouldRefresh = false;

      if (_isAndroid) {
        final currentExactGranted = await _canScheduleExactAlarms();
        if (_lastScheduledExactAlarmGranted != null &&
            _lastScheduledExactAlarmGranted != currentExactGranted) {
          shouldRefresh = true;
        }
      }

      if (!shouldRefresh) {
        final lastRefresh = _lastScheduleRefreshAt;
        if (lastRefresh == null) {
          shouldRefresh = true;
        } else {
          final crossedCalendarDay = lastRefresh.year != now.year ||
              lastRefresh.month != now.month ||
              lastRefresh.day != now.day;
          final elapsed = now.difference(lastRefresh);
          if (crossedCalendarDay || elapsed >= _resumeRefreshMinInterval) {
            shouldRefresh = true;
          }
        }
      }

      if (shouldRefresh) {
        await scheduleNextPush(preserveDeliveredNotifications: true);
      }
    } catch (e, stack) {
      AppLogger.w('应用恢复前台刷新推送计划失败', error: e, stackTrace: stack);
    } finally {
      _isRefreshingOnResume = false;
    }
  }

  /// 仅供后台 Isolate 使用：加载设置
  ///
  /// 后台 Isolate 与前台主 Isolate 不共享状态，因此必须重新初始化时区、设置、通知等。
  /// 时区初始化是必须的，否则 `_nextInstanceOfTime` 中使用的 `tz.local` 会抛出
  /// `LateInitializationError`。
  Future<void> loadSettingsForBackground() async {
    await _initializeTimezone();
    await _loadSettings();
    await _initializeNotifications();
  }

  /// 加载设置（支持版本迁移）
  ({DateTime? lastPushTime, List<String> recentlyPushedNoteIds})
      _readStoredDeliveryHistory() {
    try {
      final raw = _mmkv.getString(_deliveryHistoryKey);
      if (raw == null || raw.isEmpty) {
        return (lastPushTime: null, recentlyPushedNoteIds: const <String>[]);
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return (lastPushTime: null, recentlyPushedNoteIds: const <String>[]);
      }
      final rawTime = decoded['lastPushTime'];
      final parsedTime = rawTime is String ? DateTime.tryParse(rawTime) : null;
      final rawIds = decoded['recentlyPushedNoteIds'];
      final parsedIds = rawIds is List
          ? rawIds
              .map((e) => e.toString())
              .where((id) => id.isNotEmpty)
              .toList()
          : const <String>[];
      return (lastPushTime: parsedTime, recentlyPushedNoteIds: parsedIds);
    } catch (_) {
      return (lastPushTime: null, recentlyPushedNoteIds: const <String>[]);
    }
  }

  SmartPushSettings _mergeStoredDeliveryHistoryInto(SmartPushSettings base) {
    final stored = _readStoredDeliveryHistory();
    DateTime? mergedLastPushTime = base.lastPushTime;
    if (stored.lastPushTime != null &&
        (mergedLastPushTime == null ||
            stored.lastPushTime!.isAfter(mergedLastPushTime))) {
      mergedLastPushTime = stored.lastPushTime;
    }

    final mergedIds = <String>[];
    void appendUnique(Iterable<String> ids) {
      for (final id in ids) {
        if (id.isEmpty) continue;
        mergedIds.remove(id);
        mergedIds.add(id);
      }
    }

    final storedIsNewer = stored.lastPushTime != null &&
        (base.lastPushTime == null ||
            stored.lastPushTime!.isAfter(base.lastPushTime!));
    if (storedIsNewer) {
      appendUnique(base.recentlyPushedNoteIds);
      appendUnique(stored.recentlyPushedNoteIds);
    } else {
      appendUnique(stored.recentlyPushedNoteIds);
      appendUnique(base.recentlyPushedNoteIds);
    }
    while (mergedIds.length > SmartPushSettings.maxRecentPushedCount) {
      mergedIds.removeAt(0);
    }

    if (mergedLastPushTime == base.lastPushTime &&
        listEquals(mergedIds, base.recentlyPushedNoteIds)) {
      return base;
    }
    return base.copyWith(
      lastPushTime: mergedLastPushTime,
      recentlyPushedNoteIds: mergedIds,
    );
  }

  Future<void> _persistDeliveryHistory({
    DateTime? lastPushTime,
    Iterable<String>? pushedNoteIds,
    int? expectedGeneration,
    int? expectedSettingsGeneration,
    int? expectedEpoch,
  }) async {
    try {
      if (expectedGeneration != null &&
          !_isScheduleGenerationCurrent(expectedGeneration)) {
        return;
      }
      if (expectedSettingsGeneration != null &&
          !_isSettingsMutationGenerationCurrent(expectedSettingsGeneration)) {
        return;
      }
      await _reloadSharedStorageIfSupported();
      if (expectedGeneration != null &&
          !_isScheduleGenerationCurrent(expectedGeneration)) {
        return;
      }
      if (expectedSettingsGeneration != null &&
          !_isSettingsMutationGenerationCurrent(expectedSettingsGeneration)) {
        return;
      }
      if (expectedEpoch != null &&
          _readStoredSettingsEpoch() != expectedEpoch) {
        return;
      }

      final stored = _readStoredDeliveryHistory();
      DateTime? mergedLastPushTime = stored.lastPushTime;
      for (final candidate in <DateTime?>[
        _settings.lastPushTime,
        lastPushTime,
      ]) {
        if (candidate != null &&
            (mergedLastPushTime == null ||
                candidate.isAfter(mergedLastPushTime))) {
          mergedLastPushTime = candidate;
        }
      }

      final mergedIds = <String>[];
      void appendUnique(Iterable<String> ids) {
        for (final id in ids) {
          if (id.isEmpty) continue;
          mergedIds.remove(id);
          mergedIds.add(id);
        }
      }

      appendUnique(stored.recentlyPushedNoteIds);
      appendUnique(_settings.recentlyPushedNoteIds);
      if (pushedNoteIds != null) {
        appendUnique(pushedNoteIds);
      }
      while (mergedIds.length > SmartPushSettings.maxRecentPushedCount) {
        mergedIds.removeAt(0);
      }

      final payload = jsonEncode(<String, dynamic>{
        'lastPushTime': mergedLastPushTime?.toIso8601String(),
        'recentlyPushedNoteIds': mergedIds,
      });
      await _mmkv.setString(_deliveryHistoryKey, payload);

      if (!_isDisposed) {
        _settings = _settings.copyWith(
          lastPushTime: mergedLastPushTime,
          recentlyPushedNoteIds: mergedIds,
        );
      }
      AppLogger.i('智能推送投递历史已独立保存（不改动用户配置）');
    } catch (e, stack) {
      AppLogger.e('保存智能推送投递历史失败', error: e, stackTrace: stack);
    }
  }

  Future<void> _loadSettings() async {
    try {
      var jsonStr = _mmkv.getString(_settingsKey);

      // 如果没有新版本，尝试迁移旧版本
      if (jsonStr == null || jsonStr.isEmpty) {
        jsonStr = _mmkv.getString(_legacySettingsKey);
        if (jsonStr != null && jsonStr.isNotEmpty) {
          AppLogger.i('迁移旧版智能推送设置');
          // 迁移后保存到新 key
          await _mmkv.setString(_settingsKey, jsonStr);
        }
      }

      var loaded = SmartPushSettings.defaultSettings();
      if (jsonStr != null && jsonStr.isNotEmpty) {
        final json = jsonDecode(jsonStr) as Map<String, dynamic>;
        loaded = SmartPushSettings.fromJson(json);
      }
      _settings = _mergeStoredDeliveryHistoryInto(loaded);
    } catch (e) {
      AppLogger.w('加载智能推送设置失败，使用默认设置', error: e);
      _settings = _mergeStoredDeliveryHistoryInto(
        SmartPushSettings.defaultSettings(),
      );
    }
  }

  /// 保存设置并更新推送计划
  Future<void> saveSettings(SmartPushSettings newSettings) async {
    final mutationGen = ++_settingsMutationGeneration;
    _scheduleGeneration++;
    try {
      final mergedInitial = _mergeStoredDeliveryHistoryInto(newSettings);
      _settings = mergedInitial;
      final jsonStr = jsonEncode(mergedInitial.toJson());
      _latestAuthoritativeSettingsJson = jsonStr;
      await _mmkv.setString(_settingsKey, jsonStr);
      if (!_isSettingsMutationGenerationCurrent(mutationGen)) {
        final authoritative = _latestAuthoritativeSettingsJson;
        if (authoritative != null) {
          await _mmkv.setString(_settingsKey, authoritative);
        }
        return;
      }
      if (mergedInitial.lastPushTime != null ||
          mergedInitial.recentlyPushedNoteIds.isNotEmpty) {
        await _persistDeliveryHistory(
          lastPushTime: mergedInitial.lastPushTime,
          pushedNoteIds: mergedInitial.recentlyPushedNoteIds,
          expectedSettingsGeneration: mutationGen,
        );
        if (!_isSettingsMutationGenerationCurrent(mutationGen)) return;
      }
      await _bumpSettingsEpoch();
      if (!_isSettingsMutationGenerationCurrent(mutationGen)) return;
      _settings = _mergeStoredDeliveryHistoryInto(newSettings);
      notifyListeners();
      AppLogger.i('智能推送设置已保存');

      // 更新计划任务
      if (_settings.enabled || _settings.dailyQuotePushEnabled) {
        await scheduleNextPush();
      } else {
        await _cancelAllSchedules();
      }
    } catch (e, stack) {
      AppLogger.e('保存智能推送设置失败', error: e, stackTrace: stack);
      rethrow;
    }
  }

  /// 从持久化存储重新加载设置并重新计算调度任务（用于备份恢复或跨 Isolate 数据同步）
  Future<void> reloadFromStorage() async {
    final mutationGen = ++_settingsMutationGeneration;
    _scheduleGeneration++;
    _latestAuthoritativeSettingsJson = null;
    try {
      await _reloadSharedStorageIfSupported();
      await _interactionLedger.reloadFromStorage();
      if (!_isSettingsMutationGenerationCurrent(mutationGen)) return;
      await _loadSettings();
      if (!_isSettingsMutationGenerationCurrent(mutationGen)) return;
      _latestAuthoritativeSettingsJson = _mmkv.getString(_settingsKey);
      await _bumpSettingsEpoch();
      if (!_isSettingsMutationGenerationCurrent(mutationGen)) return;
      notifyListeners();
      if (_settings.enabled || _settings.dailyQuotePushEnabled) {
        await scheduleNextPush(preserveDeliveredNotifications: true);
      } else {
        await _cancelAllSchedules();
      }
      AppLogger.i('智能推送服务已从存储重新加载并更新调度');
    } catch (e, stack) {
      AppLogger.w('从存储重新加载智能推送设置失败', error: e, stackTrace: stack);
    }
  }

  /// 预览推送内容
  Future<Quote?> previewPush() async {
    switch (_settings.pushMode) {
      case PushMode.smart:
        final result = await _smartSelectContent();
        return result.note;
      case PushMode.dailyQuote:
        return await _fetchDailyQuote();
      case PushMode.pastNotes:
      case PushMode.custom:
        final candidates = await getTypedCandidateNotes();
        if (candidates.isNotEmpty) {
          return candidates.first.note;
        }
        return null;
      case PushMode.both:
        final candidates = await getCandidateNotes();
        if (candidates.isNotEmpty) {
          return _selectUnpushedNote(candidates);
        }
        return await _fetchDailyQuote();
    }
  }

  /// 获取推送统计信息
  Map<String, dynamic> getStatistics() {
    return {
      'enabled': _settings.enabled,
      'mode': _settings.pushMode.name,
      'frequency': _settings.frequency.name,
      'lastPushTime': _settings.lastPushTime?.toIso8601String(),
      'recentPushCount': _settings.recentlyPushedNoteIds.length,
      'timeSlots': _settings.pushTimeSlots
          .where((s) => s.enabled)
          .map((s) => s.formattedTime)
          .toList(),
    };
  }
}

/// 预调度本地通知记录条目（用于跨重排、隐藏/删除笔记清理、点击内容还原、配额结算与生命周期对账）
class _PreScheduledEntry {
  final int id;
  final int epochMs;
  final String? noteId;
  final bool isDailyQuote;
  final String? contentType;
  final bool accounted;
  final int? slotHour;
  final int? slotMinute;
  final Map<String, dynamic>? dailyQuoteData;
  final String? quoteSourceFingerprint;
  final int commitSeq;

  const _PreScheduledEntry({
    required this.id,
    required this.epochMs,
    this.noteId,
    this.isDailyQuote = false,
    this.contentType,
    this.accounted = false,
    this.slotHour,
    this.slotMinute,
    this.dailyQuoteData,
    this.quoteSourceFingerprint,
    this.commitSeq = 0,
  });

  _PreScheduledEntry copyWith({
    String? noteId,
    bool? isDailyQuote,
    String? contentType,
    bool? accounted,
    int? slotHour,
    int? slotMinute,
    Map<String, dynamic>? dailyQuoteData,
    String? quoteSourceFingerprint,
    int? commitSeq,
  }) {
    return _PreScheduledEntry(
      id: id,
      epochMs: epochMs,
      noteId: noteId ?? this.noteId,
      isDailyQuote: isDailyQuote ?? this.isDailyQuote,
      contentType: contentType ?? this.contentType,
      accounted: accounted ?? this.accounted,
      slotHour: slotHour ?? this.slotHour,
      slotMinute: slotMinute ?? this.slotMinute,
      dailyQuoteData: dailyQuoteData ?? this.dailyQuoteData,
      quoteSourceFingerprint:
          quoteSourceFingerprint ?? this.quoteSourceFingerprint,
      commitSeq: commitSeq ?? this.commitSeq,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'epochMs': epochMs,
        if (noteId != null && noteId!.isNotEmpty) 'noteId': noteId,
        if (isDailyQuote) 'isDailyQuote': true,
        if (contentType != null && contentType!.isNotEmpty)
          'contentType': contentType,
        if (accounted) 'accounted': true,
        if (slotHour != null) 'slotHour': slotHour,
        if (slotMinute != null) 'slotMinute': slotMinute,
        if (dailyQuoteData != null && dailyQuoteData!.isNotEmpty)
          'dailyQuoteData': dailyQuoteData,
        if (quoteSourceFingerprint != null &&
            quoteSourceFingerprint!.isNotEmpty)
          'quoteSourceFingerprint': quoteSourceFingerprint,
        if (commitSeq > 0) 'commitSeq': commitSeq,
      };

  factory _PreScheduledEntry.fromJson(Map<String, dynamic> json) {
    final rawNoteId = json['noteId'] as String?;
    final rawContentType = json['contentType'] as String?;
    final rawQuoteData = json['dailyQuoteData'];
    final rawQuoteSourceFingerprint = json['quoteSourceFingerprint'] as String?;
    return _PreScheduledEntry(
      id: (json['id'] as num?)?.toInt() ?? 0,
      epochMs: (json['epochMs'] as num?)?.toInt() ?? 0,
      noteId: (rawNoteId != null && rawNoteId.isNotEmpty) ? rawNoteId : null,
      isDailyQuote: json['isDailyQuote'] as bool? ?? false,
      contentType: (rawContentType != null && rawContentType.isNotEmpty)
          ? rawContentType
          : null,
      accounted: json['accounted'] as bool? ?? false,
      slotHour: (json['slotHour'] as num?)?.toInt(),
      slotMinute: (json['slotMinute'] as num?)?.toInt(),
      dailyQuoteData: rawQuoteData is Map
          ? SmartPushService.normalizeDailyQuoteData(
              Map<String, dynamic>.from(rawQuoteData),
            )
          : null,
      quoteSourceFingerprint: (rawQuoteSourceFingerprint != null &&
              rawQuoteSourceFingerprint.isNotEmpty)
          ? rawQuoteSourceFingerprint
          : null,
      commitSeq: (json['commitSeq'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 待写入系统通知队列的单个预调度项
class _PlannedLocalNotification {
  final int id;
  final int slotIndex;
  final PushTimeSlot slot;
  final tz.TZDateTime scheduledDate;
  final bool isDailyQuote;
  final _PushContent? content;

  const _PlannedLocalNotification({
    required this.id,
    required this.slotIndex,
    required this.slot,
    required this.scheduledDate,
    this.isDailyQuote = false,
    this.content,
  });
}

/// 推送内容辅助类
class _PushContent {
  final String title;
  final String body;
  final String? noteId;
  final String? sourceNoteId;
  final String? contentType;
  final double priority;
  final Map<String, dynamic>? dailyQuoteData;
  final String? quoteSourceFingerprint;

  _PushContent({
    required this.title,
    required this.body,
    this.noteId,
    String? sourceNoteId,
    this.contentType,
    this.priority = 0,
    this.dailyQuoteData,
    this.quoteSourceFingerprint,
  }) : sourceNoteId = sourceNoteId ?? noteId;
}

/// 智能选择结果辅助类
class _SmartSelectResult {
  final Quote? note;
  final String title;
  final bool isDailyQuote;
  final String contentType; // 用于 SOTA 效果追踪

  /// 候选价值分（来自 scoreSmartPushCandidate），供当日第 2 条起的质量门槛判定。
  ///
  /// 每日一言等非笔记内容为 0 —— 它们永远过不了门槛，只能当天第一条推。
  final double priority;
  final Map<String, dynamic>? dailyQuoteData;
  final String? sourceNoteId;
  final String? quoteSourceFingerprint;

  _SmartSelectResult({
    required this.note,
    required this.title,
    required this.isDailyQuote,
    this.contentType = 'dailyQuote',
    this.priority = 0,
    this.dailyQuoteData,
    this.sourceNoteId,
    this.quoteSourceFingerprint,
  });

  factory _SmartSelectResult.empty() => _SmartSelectResult(
        note: null,
        title: '',
        isDailyQuote: false,
        contentType: '',
      );
}

/// 智能时间候选辅助类
class _TimeSlotCandidate {
  final int hour;
  final int minute;
  final String label;
  final int baseScore;
  final bool avoidCreationPeak;
  int score;

  _TimeSlotCandidate({
    required this.hour,
    required this.minute,
    required this.label,
    required this.baseScore,
    this.avoidCreationPeak = true,
  }) : score = baseScore;
}

/// 推送权限状态
///
/// 用于 UI 展示所有推送相关权限的状态
class PushPermissionStatus {
  /// 通知权限是否已授予
  final bool notificationEnabled;

  /// 精确闹钟权限是否已授予 (Android 12+)
  final bool exactAlarmEnabled;

  /// 是否已豁免电池优化
  final bool batteryOptimizationExempted;

  /// 设备制造商
  final String manufacturer;

  /// Android SDK 版本
  final int sdkVersion;

  /// 是否需要自启动权限（基于厂商判断）
  final bool needsAutoStartPermission;

  /// 自启动权限是否已手动授予
  final bool autoStartGranted;

  const PushPermissionStatus({
    required this.notificationEnabled,
    required this.exactAlarmEnabled,
    required this.batteryOptimizationExempted,
    required this.manufacturer,
    required this.sdkVersion,
    required this.needsAutoStartPermission,
    required this.autoStartGranted,
  });

  /// 检查所有关键权限是否都已授予
  bool get allPermissionsGranted =>
      notificationEnabled &&
      exactAlarmEnabled &&
      batteryOptimizationExempted &&
      (!needsAutoStartPermission || autoStartGranted);

  /// 是否需要显示权限引导
  bool get needsPermissionGuide =>
      !notificationEnabled ||
      !exactAlarmEnabled ||
      !batteryOptimizationExempted ||
      (needsAutoStartPermission && !autoStartGranted);

  /// 获取未授权的权限数量
  int get missingPermissionCount {
    int count = 0;
    if (!notificationEnabled) count++;
    if (!exactAlarmEnabled) count++;
    if (!batteryOptimizationExempted) count++;
    if (needsAutoStartPermission && !autoStartGranted) count++;
    return count;
  }
}
