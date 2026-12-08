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
  });

  final BuildContext context;
  final bool Function() isMounted;
  final Future<void> Function() refreshQuote;
  final HomePromptRefresh refreshPrompt;

  static const Duration _initWeatherTimeout = Duration(seconds: 10);
  static const Duration _initEnvironmentPromptBudget =
      Duration(milliseconds: 150);

  bool get _active => isMounted() && context.mounted;

  Future<void> refresh() async {
    try {
      logDebug('开始刷新：并发更新环境上下文与每日一言...');
      Future<void>? quoteFuture;
      await _refreshEnvironmentInternal(
        onStatusChecked: () {
          if (_active) {
            quoteFuture = refreshQuote();
          }
        },
      );
      if (!isMounted() || !context.mounted) {
        if (quoteFuture != null) {
          await quoteFuture;
        }
        return;
      }

      logDebug('位置和天气信息更新完成，开始刷新提示内容...');
      quoteFuture ??= refreshQuote();
      await Future.wait([
        quoteFuture!,
        refreshPrompt(initialLoad: false),
      ]);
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
      logDebug('开始初始化位置和天气服务...');
      await _initializeEnvironment();
      if (!_active) return;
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

      final acquired = await locationService.acquirePositionWithParallelAddress(
        skipPermissionRequest: true,
      );
      final position = acquired.position;
      if (!isMounted() || !context.mounted || position == null) return;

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
      );

      await Future.wait<void>([addressAndOfflineTask, weatherTask]);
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
