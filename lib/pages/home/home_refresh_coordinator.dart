import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/services/connectivity_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/utils/app_logger.dart';
import 'package:thoughtecho/widgets/app_snackbar.dart';

typedef HomePromptRefresh = Future<void> Function({bool initialLoad});

/// Owns environment initialization and the ordered home refresh flow.
class HomeRefreshCoordinator {
  const HomeRefreshCoordinator({
    required this.context,
    required this.isMounted,
    required this.refreshQuote,
    required this.refreshPrompt,
    this.isMemorySlotActive,
    this.cycleNextMemory,
    this.initializeHomeDeck,
    this.onEnvironmentUpdated,
  });

  final BuildContext context;
  final bool Function() isMounted;
  final Future<void> Function() refreshQuote;
  final HomePromptRefresh refreshPrompt;
  final bool Function()? isMemorySlotActive;
  final Future<void> Function()? cycleNextMemory;
  final Future<void> Function()? initializeHomeDeck;
  final Future<void> Function()? onEnvironmentUpdated;

  static const Duration _initWeatherTimeout = Duration(seconds: 10);
  static const Duration _initEnvironmentPromptBudget =
      Duration(milliseconds: 150);
  static const Duration _manualRefreshEnvironmentBudget = Duration(seconds: 3);
  static const Duration _manualRefreshPositionTimeout = Duration(seconds: 8);
  static const Duration _manualRefreshWeatherTimeout = Duration(seconds: 10);

  bool get _active => isMounted() && context.mounted;

  Future<void> refresh() async {
    try {
      if ((isMemorySlotActive?.call() ?? false) && cycleNextMemory != null) {
        logDebug('当前激活槽位为往日回忆，执行轻量切换下一条回忆...');
        await cycleNextMemory!();
        return;
      }

      logDebug('开始刷新：并发更新环境上下文与每日一言...');
      Future<void>? quoteFuture;
      Future<void> triggerQuote() {
        if (quoteFuture != null) return quoteFuture!;
        final future = refreshQuote();
        unawaited(future.catchError((Object _) {}));
        quoteFuture = future;
        return future;
      }

      final environmentFuture = _refreshEnvironmentInternal(
        onStatusChecked: () {
          if (_active) {
            triggerQuote();
          }
        },
        positionTimeout: _manualRefreshPositionTimeout,
        weatherTimeout: _manualRefreshWeatherTimeout,
      ).catchError((Object error) {
        logDebug('后台环境刷新异常: $error');
      });

      await _waitWithBudget(
        environmentFuture,
        _manualRefreshEnvironmentBudget,
      );
      if (!_active) {
        if (quoteFuture != null) {
          await quoteFuture;
        }
        return;
      }

      logDebug('环境刷新前台预算结束或已完成，开始刷新提示内容...');
      await Future.wait([
        triggerQuote(),
        refreshPrompt(initialLoad: false),
      ]);
      if (_active && onEnvironmentUpdated != null) {
        unawaited(
          onEnvironmentUpdated!().catchError((Object error) {
            logDebug('刷新后同步环境上下文至首页卡片组失败: $error');
          }),
        );
      }
      logDebug('刷新完成');
    } catch (error) {
      logDebug('刷新失败: $error');
      if (!isMounted() || !context.mounted) return;
      AppSnackBar.error(
        context,
        AppLocalizations.of(context).refreshFailed(error.toString()),
      );
    }
  }

  Future<void> initialize() async {
    try {
      logDebug('开始初始化首页卡片组与位置天气服务...');
      // 本地回忆快通道与定位天气并行启动，零 GPS 等待阻塞。
      if (initializeHomeDeck != null) {
        unawaited(
          initializeHomeDeck!().catchError((Object error) {
            logDebug('初始化首页卡片组失败: $error');
          }),
        );
      }
      await _initializeEnvironment();
      if (!_active) return;
      if (onEnvironmentUpdated != null) {
        unawaited(
          onEnvironmentUpdated!().catchError((Object error) {
            logDebug('环境初始化后同步首页卡片组失败: $error');
          }),
        );
      }
      logDebug('位置和天气服务初始化完成，开始获取每日提示...');
      await refreshPrompt(initialLoad: true);
    } catch (error) {
      logDebug('初始化位置天气和获取每日提示失败: $error');
      if (_active) await refreshPrompt(initialLoad: true);
    }
  }

  Future<void> refreshEnvironment() => _refreshEnvironmentInternal();

  Future<void> _refreshEnvironmentInternal({
    VoidCallback? onStatusChecked,
    Duration? positionTimeout,
    Duration? weatherTimeout,
  }) async {
    if (!_active) return;
    try {
      final locationService = context.read<LocationService>();
      final weatherService = context.read<WeatherService>();
      final connectivityService = context.read<ConnectivityService>();

      final isConnected = await connectivityService.checkConnectionNow();
      await locationService.refreshServiceStatus();
      onStatusChecked?.call();
      if (!_active) return;

      if (!locationService.hasLocationPermission ||
          !locationService.isLocationServiceEnabled) {
        logDebug('位置权限未授予或位置服务未启用，跳过位置和天气刷新');
        return;
      }

      final acquiredFuture = locationService.acquirePositionWithParallelAddress(
        skipPermissionRequest: true,
      );
      final acquired = positionTimeout != null
          ? await acquiredFuture.timeout(
              positionTimeout,
              onTimeout: () {
                logDebug('刷新位置获取超时(${positionTimeout.inSeconds}s)');
                return (
                  position: null,
                  addressResolution: Future<void>.value(),
                );
              },
            )
          : await acquiredFuture;
      final position = acquired.position;
      if (!_active || position == null) return;

      final addressAndOfflineTask = () async {
        await acquired.addressResolution;
        if (!_active) return;
        if (isConnected && locationService.isOfflineLocation) {
          final resolved = await locationService.resolveOfflineLocation();
          if (resolved && _active) _retroUpdateOfflineNotes(locationService);
        }
      }();

      final weatherTask = weatherService.getWeatherData(
        position.latitude,
        position.longitude,
        forceRefresh: isConnected,
        timeout: weatherTimeout,
      );

      await Future.wait<void>([addressAndOfflineTask, weatherTask]);
      if (!_active) return;
      logDebug('天气数据刷新完成: ${weatherService.currentWeather}');
    } catch (error) {
      logDebug('刷新位置和天气信息时发生错误: $error');
    }
  }

  Future<void> _initializeEnvironment() async {
    if (!_active) return;
    try {
      final locationService = context.read<LocationService>();
      final weatherService = context.read<WeatherService>();
      await locationService.init();
      if (!_active) return;

      if (!locationService.hasLocationPermission ||
          !locationService.isLocationServiceEnabled) {
        logDebug('位置权限未授予或位置服务未启用');
        return;
      }

      final acquired = await locationService
          .acquirePositionWithParallelAddress(
        highAccuracy: false,
        skipPermissionRequest: true,
      )
          .timeout(
        const Duration(seconds: 8),
        onTimeout: () {
          logDebug('位置获取超时');
          return (position: null, addressResolution: Future<void>.value());
        },
      );
      final position = acquired.position;
      if (!isMounted() || !context.mounted || position == null) return;

      final isConnected = context.read<ConnectivityService>().isConnected;
      final weatherFuture = weatherService
          .getWeatherData(
            position.latitude,
            position.longitude,
            forceRefresh: isConnected,
            timeout: _initWeatherTimeout,
          )
          .then((_) => logDebug('天气数据更新完成: ${weatherService.currentWeather}'))
          .catchError((error) => logDebug('天气数据更新失败: $error'));

      // 为并行逆地理编码与天气查询留出短预算窗口（替代原固定 300ms 延时）：
      // 命中缓存或极快响应时可立即携带环境上下文进入首次提示；慢网下最多等待 150ms 后先行返回，后台继续完成
      await _waitWithBudget(
        Future.wait<void>([acquired.addressResolution, weatherFuture]),
        _initEnvironmentPromptBudget,
      );
    } catch (error) {
      logDebug('初始化位置和天气服务时发生错误: $error');
    }
  }

  Future<void> _waitWithBudget(Future<void> work, Duration budget) {
    final completer = Completer<void>();
    final timer = Timer(budget, () {
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
    work.whenComplete(() {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
    return completer.future;
  }

  void _retroUpdateOfflineNotes(LocationService locationService) {
    if (!_active) return;
    // 必须写存储格式「国家,省份,城市,区县」：quotes.location 全链路按逗号分段
    // 解析（智能推送的同地点筛选取第 4 段），写显示串会让这些笔记再也匹配不上，
    // 地址还没解析出来时 getLocationDisplayText() 甚至会回退成「📍 坐标」。
    final resolvedAddress = locationService.getFormattedLocation();
    if (resolvedAddress.isEmpty) return;
    final database = context.read<DatabaseService>();

    unawaited(() async {
      try {
        final count = await database.batchUpdatePendingLocations(
          resolvedAddress: resolvedAddress,
        );
        if (count > 0) logDebug('P1: 回溯更新了 $count 条离线笔记的位置信息');
      } catch (error) {
        logDebug('回溯更新离线笔记位置失败: $error');
      }
    }());
  }
}
