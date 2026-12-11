import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:ui';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:sqflite/sqflite.dart';
import 'package:workmanager/workmanager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/network_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/utils/app_logger.dart';
import 'package:thoughtecho/utils/aptabase_helper.dart';
import 'package:thoughtecho/utils/global_exception_handler.dart';
import 'package:thoughtecho/utils/sentry_database_tracing.dart';
import 'package:thoughtecho/utils/sentry_helper.dart';
import 'package:thoughtecho/utils/sentry_network_tracing.dart';
import 'package:thoughtecho/services/database_platform_bootstrap.dart';

// WorkManager 任务名称常量
const String kBackgroundPushTask = 'com.shangjin.thoughtecho.backgroundPush';
const String kPeriodicCheckTask = 'com.shangjin.thoughtecho.periodicCheck';
const String kPreScheduleRenewTask =
    'com.shangjin.thoughtecho.renewPreSchedule';

/// 封装集中式后台监控初始化函数
///
/// 从 KV 存储读取设置，配置 Sentry（数据库与网络追踪）和 Aptabase 统计，
/// 并初始化全局未捕获异常处理器 GlobalExceptionHandler 与 PlatformDispatcher.instance.onError，
/// 消除后台 Isolate 监控盲区。
void initBackgroundMonitoring(AppPreferencesService mmkvService) {
  // 1. 初始化全局异常处理器与 PlatformDispatcher 未捕获异常回调
  try {
    GlobalExceptionHandler.initialize();
  } catch (e) {
    AppLogger.w('后台 GlobalExceptionHandler 初始化失败: $e');
  }

  try {
    PlatformDispatcher.instance.onError = (error, stack) {
      AppLogger.e(
        '后台 Isolate 捕获到未处理的异步异常: $error',
        error: error,
        stackTrace: stack,
        source: 'PlatformDispatcher',
      );
      return true;
    };
  } catch (e) {
    AppLogger.w('后台 PlatformDispatcher.instance.onError 设置失败: $e');
  }

  // 2. 读取 MMKV 中的 app_settings，解析 sentryEnabled 与 telemetryEnabled
  bool sentryEnabled = false;
  bool telemetryEnabled = false;

  try {
    final appSettingsJson = mmkvService.getString('app_settings');
    if (appSettingsJson != null) {
      final settingsMap = json.decode(appSettingsJson) as Map<String, dynamic>;
      sentryEnabled = settingsMap['sentryEnabled'] as bool? ?? false;
      telemetryEnabled = settingsMap['telemetryEnabled'] as bool? ?? false;
    }
  } catch (e) {
    AppLogger.w('后台解析 app_settings 失败，回退为默认配置: $e');
  }

  // 3. 配置 Sentry
  try {
    SentryDatabaseTracing.configure(enabled: sentryEnabled);
    SentryNetworkTracing.configure(enabled: sentryEnabled);
    SentryHelper.startIfEnabled(sentryEnabled);
  } catch (e) {
    AppLogger.w('后台 Sentry 初始化失败: $e');
  }

  // 4. 配置 Aptabase 统计
  try {
    unawaited(
      AptabaseHelper.configure(enabled: telemetryEnabled).catchError((e) {
        AppLogger.w('后台 Aptabase 初始化失败: $e');
      }),
    );
  } catch (e) {
    AppLogger.w('后台 Aptabase 配置失败: $e');
  }
}

/// WorkManager 回调分发器
@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    // 1. 初始化 Flutter 绑定
    WidgetsFlutterBinding.ensureInitialized();
    DartPluginRegistrant.ensureInitialized();

    // 2. 初始化日志
    AppLogger.initialize();
    AppLogger.w('WorkManager 任务启动: $task'); // 改为 warning 以便在非开发者模式下也能记录到数据库

    try {
      // 3. 初始化基础服务
      final mmkvService = AppPreferencesService();
      await mmkvService.init();

      // 初始化后台集中监控
      initBackgroundMonitoring(mmkvService);

      // 关键修复：后台 Isolate 必须先设置数据库路径
      // main.dart 中的 setDatabasesPath() 设置仅在主 Isolate 中生效，
      // 后台 Isolate 的 getDatabasesPath() 会返回系统默认路径，导致打开空数据库
      await initializeDatabasePlatform();

      final databaseService = DatabaseService();
      await databaseService.initForBackgroundReadOnly();

      // 初始化网络服务（后台获取一言需要）
      await NetworkService.instance.init();

      final locationService = LocationService();
      try {
        await locationService.init();
      } catch (e) {
        AppLogger.w('后台初始化位置服务失败: $e');
      }

      // 4. 创建服务实例
      final pushService = SmartPushService(
        databaseService: databaseService,
        locationService: locationService,
        mmkvService: mmkvService,
      );

      // 加载设置
      await pushService.loadSettingsForBackground();

      // 5. 根据任务类型执行
      switch (task) {
        case kBackgroundPushTask:
        case Workmanager.iOSBackgroundTask: // iOS 后台处理通用入口
          // 从 inputData 读取触发类型
          final triggerKind =
              inputData?['triggerKind'] as String? ?? 'smartPush';
          AppLogger.i('执行一次性推送检查 (triggerKind: $triggerKind)...');
          await pushService.checkAndPush(
              isBackground: true, triggerKind: triggerKind);
          break;

        case kPeriodicCheckTask:
          // 周期性检查逻辑
          AppLogger.i('执行周期性推送检查...');
          await backgroundPeriodicCheck();
          break;

        case kPreScheduleRenewTask:
          AppLogger.i('执行预调度通知队列后台续期...');
          await pushService.renewPreScheduledQueueFromBackground();
          break;

        default:
          AppLogger.w('未知的 WorkManager 任务: $task');
      }

      AppLogger.w('WorkManager 任务完成: $task');
      return true;
    } catch (e, stack) {
      AppLogger.e('WorkManager 任务失败', error: e, stackTrace: stack);
      return false;
    }
  });
}

/// 后台推送入口
///
/// 当 Android AlarmManager 触发时，会在独立的 isolate 中运行此函数。
/// 这里必须初始化最小的必要环境。
@pragma('vm:entry-point')
void backgroundPushCallback(int id) async {
  // 1. 初始化 Flutter 绑定
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();

  // 2. 初始化日志
  AppLogger.initialize();
  // 使用 Warning 级别以确保在后台 Isolate 中也能记录到数据库（除非开启了全量日志持久化）
  // 这是一个正常的生命周期事件，标记为 Warning 仅为了确保可见性
  AppLogger.w('后台推送任务启动 (AlarmId: $id)');

  try {
    // 3. 初始化基础服务
    AppLogger.i('正在初始化后台基础服务...');
    final mmkvService = AppPreferencesService();
    await mmkvService.init();
    AppLogger.d('MMKV 初始化完成');

    // 初始化后台集中监控
    initBackgroundMonitoring(mmkvService);

    // 关键修复：后台 Isolate 必须先设置数据库路径
    // main.dart 中的 setDatabasesPath() 设置仅在主 Isolate 中生效，
    // 后台 Isolate 的 getDatabasesPath() 会返回系统默认路径，导致打开空数据库
    await initializeDatabasePlatform();
    AppLogger.d('数据库平台初始化完成（路径已设置）');

    final databaseService = DatabaseService();
    await databaseService.initForBackgroundReadOnly();
    AppLogger.d('数据库初始化完成');

    // 诊断日志：验证后台数据库路径和笔记数量
    try {
      final dbPath = await getDatabasesPath();
      final noteCount = await databaseService.getQuotesCount();
      AppLogger.w('后台数据库诊断: 路径=$dbPath, 笔记数量=$noteCount');
    } catch (e) {
      AppLogger.w('后台数据库诊断失败: $e');
    }

    // 初始化网络服务（后台获取一言需要）
    await NetworkService.instance.init();
    AppLogger.d('网络服务初始化完成');

    final locationService = LocationService();
    try {
      await locationService.init();
      AppLogger.d('位置服务初始化完成');
    } catch (e) {
      AppLogger.w('后台初始化位置服务失败: $e');
    }
    AppLogger.i('后台基础服务初始化全部完成');

    // 4. 创建并运行 SmartPushService 的一次性检查
    final pushService = SmartPushService(
      databaseService: databaseService,
      locationService: locationService,
      mmkvService: mmkvService,
    );

    // 加载设置
    await pushService.loadSettingsForBackground();

    // 5. 执行检查和推送
    // 根据 alarm ID 确定触发类型
    final triggerKind = (id == 988) ? 'dailyQuote' : 'smartPush';
    AppLogger.i(
        '执行检查和推送 (isBackground: true, triggerKind: $triggerKind, alarmId: $id)');
    await pushService.checkAndPush(
        isBackground: true, triggerKind: triggerKind);

    // 6. 重新调度下一次推送（关键步骤！）
    // 因为 oneShotAt 是一次性的，需要在执行完后重新调度
    // 使用 fromBackground: true 避免 cancelAll() 清除刚显示的通知
    await pushService.scheduleNextPush(fromBackground: true);

    AppLogger.w('后台推送任务完成，已重新调度下次推送');
  } catch (e, stack) {
    AppLogger.e('后台推送任务发生严重错误', error: e, stackTrace: stack);
  } finally {
    AppLogger.i('后台推送任务结束');
  }
}

/// 后台定时检查入口（周期性任务）
/// 用于定期检查是否需要推送，而不是依赖精确的闹钟
///
/// 这是 Android 12+ 精确闹钟权限被拒绝时的备用方案
/// 每15分钟检查一次是否有遗漏的推送
@pragma('vm:entry-point')
Future<void> backgroundPeriodicCheck() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();

  AppLogger.initialize();
  AppLogger.i('后台周期性检查启动');

  try {
    final mmkvService = AppPreferencesService();
    await mmkvService.init();

    // 初始化后台集中监控
    initBackgroundMonitoring(mmkvService);

    // 关键修复：后台 Isolate 必须先设置数据库路径
    await initializeDatabasePlatform();

    final databaseService = DatabaseService();
    await databaseService.initForBackgroundReadOnly();

    // 初始化网络服务（后台获取一言需要）
    await NetworkService.instance.init();

    final locationService = LocationService();
    try {
      await locationService.init();
    } catch (e) {
      AppLogger.w('后台初始化位置服务失败: $e');
    }

    final pushService = SmartPushService(
      databaseService: databaseService,
      locationService: locationService,
      mmkvService: mmkvService,
    );

    await pushService.loadSettingsForBackground();

    final now = DateTime.now();
    final settings = pushService.settings;

    if (!settings.enabled && !settings.dailyQuotePushEnabled) {
      AppLogger.d('推送未启用，跳过检查');
      return;
    }

    if (await pushService.shouldUseAndroidPreScheduledNotifications()) {
      AppLogger.i('周期性任务检测到本地预调度模式，滚动续期未来通知队列');
      await pushService.renewPreScheduledQueueFromBackground();
      return;
    }

    // 检查常规推送时间（使用持久化的实际调度时间，兼容智能模式）
    bool pushedRegular = false;
    if (settings.enabled && settings.shouldPushToday()) {
      // 防重复：距上次推送不足 30 分钟则跳过
      final lastPush = settings.lastPushTime;
      if (lastPush != null && now.difference(lastPush).inMinutes < 30) {
        AppLogger.d('周期性检查：距上次推送仅 ${now.difference(lastPush).inMinutes} 分钟，跳过');
      } else {
        final scheduledSlots = pushService.getScheduledTimesForToday();
        final slotsToCheck = scheduledSlots.isNotEmpty
            ? scheduledSlots
            : settings.pushTimeSlots.where((s) => s.enabled).toList();

        for (final slot in slotsToCheck) {
          if (SmartPushService.isWithinPushWindow(now, slot)) {
            AppLogger.i('周期性检查：匹配到推送时间 ${slot.hour}:${slot.minute}，触发推送');
            await pushService.checkAndPush(
                isBackground: true, triggerKind: 'smartPush');
            pushedRegular = true;
            break;
          }
        }
      }
    }

    // 检查每日一言推送
    if (settings.dailyQuotePushEnabled && !pushedRegular) {
      final dailySlot = settings.dailyQuotePushTime;
      if (SmartPushService.isWithinPushWindow(now, dailySlot)) {
        AppLogger.i('周期性检查：当前时间接近每日一言时间 ${dailySlot.formattedTime}，触发推送');
        await pushService.checkAndPush(
            isBackground: true, triggerKind: 'dailyQuote');
      }
    }

    AppLogger.i('后台周期性检查完成');
  } catch (e, stack) {
    AppLogger.e('后台周期性检查失败', error: e, stackTrace: stack);
  }
}

final Map<String, DateTime> _recentNotificationFavoriteActions =
    <String, DateTime>{};
const Duration _notificationIdFavoriteDedupeWindow = Duration(seconds: 60);
const Duration _noteOnlyFavoriteDedupeWindow = Duration(seconds: 3);

@visibleForTesting
void resetRecentNotificationFavoriteActionsForTest() {
  _recentNotificationFavoriteActions.clear();
}

void _notifyMainIsolateFavoriteUpdated(String quoteId, int newCount) {
  try {
    final SendPort? mainPort = IsolateNameServer.lookupPortByName(
      SmartPushService.kFavoriteSyncPortName,
    );
    mainPort?.send(<String, Object?>{
      'quoteId': quoteId,
      'favoriteCount': newCount,
    });
  } catch (e) {
    AppLogger.w('通知主 Isolate 同步珍藏数失败: $e');
  }
}

/// Android 通知栏「珍藏」后台静默快捷操作入口
///
/// 当用户点击 Android 智能推送通知上的「珍藏」按钮（`showsUserInterface: false`）时，
/// `ActionBroadcastReceiver` 会在独立后台 Isolate 中直接触发本回调，
/// 无需拉起应用界面即可将对应笔记的 `favorite_count` +1 并持久化落库；
/// 若主 Isolate 正在前台或后台运行，则通过 `IsolateNameServer` 实时通知刷新 UI。
@pragma('vm:entry-point')
Future<void> smartPushNotificationActionBackgroundHandler(
  NotificationResponse response,
) async {
  await handleSmartPushNotificationBackgroundAction(response);
}

/// 可测试的后台通知「珍藏」动作核心实现，返回更新后的珍藏数（未执行时返回 `null`）。
Future<int?> handleSmartPushNotificationBackgroundAction(
  NotificationResponse response, {
  Future<int?> Function(String quoteId)? incrementFavorite,
  void Function(String quoteId, int newCount)? notifyMainIsolate,
  DateTime Function()? clock,
  bool skipPlatformBootstrap = false,
}) async {
  if (response.actionId != SmartPushService.kFavoriteNotificationActionId) {
    return null;
  }

  final parsed = SmartPushService.parseNotificationPayload(
    response.payload,
    fallbackNotificationId: response.id,
  );
  final noteId = parsed.noteId;
  if (noteId == null) {
    AppLogger.w('后台通知珍藏忽略：payload 中缺少有效 noteId (${response.payload})');
    return null;
  }

  final now = (clock ?? DateTime.now)();
  final notificationId = parsed.notificationId;
  final dedupeKey =
      notificationId != null ? 'notif:$notificationId:$noteId' : 'note:$noteId';
  final dedupeWindow = notificationId != null
      ? _notificationIdFavoriteDedupeWindow
      : _noteOnlyFavoriteDedupeWindow;

  _recentNotificationFavoriteActions.removeWhere(
    (_, ts) => now.difference(ts) > _notificationIdFavoriteDedupeWindow,
  );
  final lastHandled = _recentNotificationFavoriteActions[dedupeKey];
  if (lastHandled != null && now.difference(lastHandled) < dedupeWindow) {
    AppLogger.d('后台通知珍藏防抖跳过重复事件: key=$dedupeKey');
    return null;
  }
  _recentNotificationFavoriteActions[dedupeKey] = now;

  try {
    if (!skipPlatformBootstrap) {
      WidgetsFlutterBinding.ensureInitialized();
      DartPluginRegistrant.ensureInitialized();
      AppLogger.initialize();
      await initializeDatabasePlatform();
    }

    final newCount = await (incrementFavorite ??
        DatabaseService.incrementFavoriteCountInBackground)(noteId);
    if (newCount == null) {
      return null;
    }

    (notifyMainIsolate ?? _notifyMainIsolateFavoriteUpdated)(noteId, newCount);
    AppLogger.i('后台通知珍藏完成: noteId=$noteId, favoriteCount=$newCount');
    return newCount;
  } catch (e, stack) {
    _recentNotificationFavoriteActions.remove(dedupeKey);
    AppLogger.e('后台通知珍藏处理失败: noteId=$noteId', error: e, stackTrace: stack);
    return null;
  }
}
