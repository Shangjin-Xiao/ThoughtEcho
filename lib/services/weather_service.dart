import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import '../services/network_service.dart';
import '../services/weather_cache_manager.dart';
import '../models/weather_data.dart';
import '../gen_l10n/app_localizations.dart';
import 'package:thoughtecho/utils/app_logger.dart';

/// 天气服务状态枚举
enum WeatherServiceState {
  idle, // 空闲状态
  loading, // 加载中
  success, // 成功获取
  error, // 获取失败
  cached, // 使用缓存数据
}

class WeatherService extends ChangeNotifier {
  WeatherData? _currentWeatherData;
  WeatherServiceState _state = WeatherServiceState.idle;
  String? _lastError;

  WeatherCacheManager _cacheManager = WeatherCacheManager();

  @visibleForTesting
  set cacheManagerForTesting(WeatherCacheManager manager) =>
      _cacheManager = manager;

  bool _isInitialized = false;
  Future<void>? _initFuture;
  final Map<String, ({int seq, Future<void> future})> _pendingWeatherRequests =
      {};
  int _requestSequence = 0;

  // Getters
  WeatherData? get currentWeatherData => _currentWeatherData;
  WeatherServiceState get state => _state;
  String? get lastError => _lastError;
  bool get isLoading => _state == WeatherServiceState.loading;
  bool get hasData =>
      _currentWeatherData != null && _currentWeatherData!.isValid;

  // 兼容性Getters（保持与旧版本的兼容性）
  //
  // 无效数据（key 为 'error' / 'unknown'）一律返回 null。调用点普遍只做 null
  // 判断，如果这里把 'error' 当成天气交出去，笔记会被存成 weather: 'error'，
  // 失败提示也不会触发（判据是 == null）。
  String? get currentWeather => hasData ? _currentWeatherData?.key : null;
  String? get temperature =>
      hasData ? _currentWeatherData?.temperatureText : null;
  String? get weatherDescription =>
      hasData ? _currentWeatherData?.description : null;
  String? get weatherIcon => hasData ? _currentWeatherData?.iconCode : null;
  double? get temperatureValue =>
      hasData ? _currentWeatherData?.temperature : null;

  /// 确保服务已初始化（失败后允许重试，与 LocationService 行为一致）
  Future<void> _ensureInitialized() async {
    if (_isInitialized) return;

    _initFuture ??= _doInit();
    try {
      await _initFuture;
    } catch (e) {
      _initFuture = null;
      _isInitialized = false;
      _lastError = '服务初始化失败: $e';
      rethrow;
    }

    if (!_isInitialized) {
      _initFuture = null;
      throw Exception('Weather service initialization failed');
    }
  }

  Future<void> _doInit() async {
    await _cacheManager.initialize();
    _isInitialized = true;
    logDebug('天气服务初始化完成');
  }

  /// 获取天气数据的主要方法
  Future<void> getWeatherData(
    double latitude,
    double longitude, {
    bool forceRefresh = false,
    Duration? timeout,
  }) async {
    final requestKey = _buildRequestKey(latitude, longitude);

    // 如果同一坐标已有进行中的有效请求且不是强制刷新，复用
    if (!forceRefresh) {
      final pending = _pendingWeatherRequests[requestKey];
      if (pending != null && pending.seq == _requestSequence) {
        return pending.future;
      }
    }

    final requestSeq = ++_requestSequence;
    final requestFuture = _doGetWeatherData(
      latitude,
      longitude,
      requestSeq: requestSeq,
      forceRefresh: forceRefresh,
      timeout: timeout,
    );

    // 记录当前坐标的进行中请求，避免不同坐标间互相复用
    _pendingWeatherRequests[requestKey] = (
      seq: requestSeq,
      future: requestFuture,
    );

    try {
      await requestFuture;
    } finally {
      // 仅移除当前这次请求，避免覆盖并发中的更新请求
      if (_pendingWeatherRequests[requestKey]?.seq == requestSeq) {
        _pendingWeatherRequests.remove(requestKey);
      }
    }
  }

  String _buildRequestKey(double latitude, double longitude) {
    return '${latitude.toStringAsFixed(6)},${longitude.toStringAsFixed(6)}';
  }

  /// 获取天气数据的实际实现
  Future<void> _doGetWeatherData(
    double latitude,
    double longitude, {
    required int requestSeq,
    bool forceRefresh = false,
    Duration? timeout,
  }) async {
    try {
      await _ensureInitialized();
      if (requestSeq != _requestSequence) return;

      _setState(WeatherServiceState.loading);
      _lastError = null;

      // 如果不强制刷新，先尝试从缓存加载
      if (!forceRefresh) {
        final cachedData = await _cacheManager.loadWeatherData(
          latitude: latitude,
          longitude: longitude,
        );
        if (requestSeq != _requestSequence) return;

        if (cachedData != null && cachedData.isValid) {
          _currentWeatherData = cachedData;
          _setState(WeatherServiceState.cached);
          logDebug('使用缓存的天气数据: ${cachedData.description}');
          return;
        }
      }

      // 从API获取新数据
      final weatherData = await _fetchWeatherFromAPI(
        latitude,
        longitude,
        timeout: timeout ?? const Duration(seconds: 15),
      );
      if (requestSeq != _requestSequence) return;

      // 保存到缓存
      if (weatherData.isValid) {
        await _cacheManager.saveWeatherData(weatherData);
        if (requestSeq != _requestSequence) return;
        _currentWeatherData = weatherData;
        _setState(WeatherServiceState.success);
      } else {
        _currentWeatherData = weatherData;
        _setState(WeatherServiceState.error);
      }
    } catch (e, stackTrace) {
      if (requestSeq != _requestSequence) {
        logDebug('忽略已过期的天气请求失败: $e');
        return;
      }

      _lastError = e.toString();

      // P2: API 失败时尝试使用过期缓存作为降级（总比空白好）
      try {
        final expiredCache = await _cacheManager.loadWeatherDataIgnoreExpiry(
          latitude: latitude,
          longitude: longitude,
        );
        if (requestSeq != _requestSequence) return;
        if (expiredCache != null && expiredCache.isValid) {
          _currentWeatherData = expiredCache;
          _setState(WeatherServiceState.cached);
          logWarning(
            '获取天气数据失败，已降级使用过期缓存(${expiredCache.description}): $e',
            source: 'WeatherService',
          );
          return;
        }
      } catch (_) {
        if (requestSeq != _requestSequence) return;
        // 过期缓存加载也失败，走原始错误逻辑
      }

      if (requestSeq != _requestSequence) return;

      if (_isTransientNetworkError(e)) {
        logWarning(
          '获取天气数据网络传输异常且无可用缓存: $e',
          source: 'WeatherService',
        );
      } else {
        logErrorOnce(
          '获取天气数据失败: $e',
          error: e,
          stackTrace: stackTrace,
          source: 'WeatherService',
        );
      }

      _currentWeatherData = WeatherData.error();
      _setState(WeatherServiceState.error);
    }
  }

  bool _isTransientNetworkError(Object error) {
    if (error is DioException) {
      return error.type == DioExceptionType.cancel || error.response == null;
    }
    return error is TimeoutException || error is SocketException;
  }

  /// 从API获取天气数据
  Future<WeatherData> _fetchWeatherFromAPI(
    double latitude,
    double longitude, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    try {
      final url = 'https://api.open-meteo.com/v1/forecast'
          '?latitude=$latitude'
          '&longitude=$longitude'
          '&current=temperature_2m,weather_code,wind_speed_10m'
          '&timezone=auto';

      final response = await NetworkService.instance
          .get(url, timeoutSeconds: timeout.inSeconds);

      if (response.statusCode != 200) {
        throw Exception('API请求失败: ${response.statusCode}');
      }

      final data = json.decode(response.body);

      if (data == null || data['current'] is! Map<String, dynamic>) {
        throw Exception('API响应格式错误: 缺少 current 数据');
      }

      final current = data['current'] as Map<String, dynamic>;

      // 解析天气代码
      final weatherCode = (current['weather_code'] as num?)?.toInt();
      if (weatherCode == null) {
        throw Exception('API响应格式错误: 缺少 weather_code');
      }

      // 解析温度
      final temperatureValue = (current['temperature_2m'] as num?)?.toDouble();
      String? temperatureText;
      if (temperatureValue != null) {
        temperatureText = '${temperatureValue.toStringAsFixed(0)}°C';
      }

      // 生成天气数据
      final weatherKey = WeatherCodeMapper.getWeatherKey(weatherCode);
      final description = WeatherCodeMapper.getDescription(weatherKey);
      final iconCode = WeatherCodeMapper.getIconCode(weatherKey);

      final weatherData = WeatherData(
        key: weatherKey,
        description: description,
        temperature: temperatureValue,
        temperatureText: temperatureText,
        iconCode: iconCode,
        timestamp: DateTime.now(),
        latitude: latitude,
        longitude: longitude,
      );

      logDebug(
        '从API获取天气数据成功: ${weatherData.description}, ${weatherData.temperatureText}',
      );
      return weatherData;
    } catch (e) {
      logDebug('API获取天气数据失败: $e', source: 'WeatherService');
      rethrow;
    }
  }

  /// 手动刷新天气数据
  Future<void> refreshWeather(double latitude, double longitude) async {
    await getWeatherData(latitude, longitude, forceRefresh: true);
  }

  /// 设置状态并通知监听器
  void _setState(WeatherServiceState newState) {
    if (_state != newState) {
      _state = newState;
      notifyListeners();
    }
  }

  /// 重置天气状态
  void resetWeatherState() {
    _currentWeatherData = null;
    _lastError = null;
    _setState(WeatherServiceState.idle);
    logDebug('天气状态已重置');
  }

  /// 检查是否有有效的天气数据
  bool get hasValidWeatherData => hasData;

  /// 获取格式化的天气字符串（兼容性方法，需传入 l10n）
  String getFormattedWeather(AppLocalizations l10n) {
    final data = _currentWeatherData;
    return data == null ? '' : data.formattedText(l10n);
  }

  /// 获取天气图标（兼容性方法）
  IconData getWeatherIconData() {
    return _currentWeatherData?.icon ?? Icons.cloud_queue;
  }

  /// 根据天气key获取图标数据（静态方法，兼容性）
  static IconData getWeatherIconDataByKey(String key) {
    return WeatherCodeMapper.getIcon(key);
  }

  /// 获取天气描述（静态方法，兼容性，用于非 UI 场景）
  static String getWeatherDescription(String key) {
    return WeatherCodeMapper.getDescription(key);
  }

  /// 获取国际化天气描述（静态方法，用于 UI 显示）
  static String getLocalizedWeatherDescription(
    AppLocalizations l10n,
    String key,
  ) {
    return WeatherCodeMapper.getLocalizedDescription(l10n, key);
  }

  /// 获取天气key（静态方法，兼容性）
  static String getWeatherKey(int weatherCode) {
    return WeatherCodeMapper.getWeatherKey(weatherCode);
  }

  /// 获取天气图标代码（静态方法，兼容性）
  static String getWeatherIconCode(String key) {
    return WeatherCodeMapper.getIconCode(key);
  }

  /// 获取缓存信息（用于调试）
  Future<Map<String, dynamic>?> getCacheInfo() async {
    try {
      await _ensureInitialized();
      return await _cacheManager.getCacheInfo();
    } catch (e) {
      logError('获取缓存信息失败: $e', error: e);
      return null;
    }
  }

  /// 清除缓存
  Future<void> clearCache() async {
    try {
      await _ensureInitialized();
      await _cacheManager.clearCache();
      logDebug('天气缓存已清除');
    } catch (e) {
      logError('清除天气缓存失败: $e', error: e);
    }
  }

  /// 设置模拟天气数据（兼容性方法）
  void setMockWeatherData() {
    _currentWeatherData = WeatherData.error();
    _lastError = 'weather_fetch_failed';
    _state = WeatherServiceState.error;
    notifyListeners();
    logDebug('天气数据获取失败，显示错误状态');
  }

  /// 硬编码中文标签（仅用于数据库旧数据兼容与迁移），UI 显示应使用 [getLocalizedWeatherLabel]
  static const legacyWeatherKeyToLabel = {
    'clear': '晴',
    'partly_cloudy': '少云',
    'cloudy': '多云',
    'fog': '雾',
    'drizzle': '毛毛雨',
    'freezing_rain': '冻雨',
    'rain': '雨',
    'snow': '雪',
    'snow_grains': '雪粒',
    'rain_shower': '阵雨',
    'snow_shower': '阵雪',
    'thunderstorm': '雷雨',
    'thunderstorm_heavy': '雷暴雨',
    'unknown': '未知',
  };

  /// 获取天气 key 的本地化标签（UI 显示专用）
  static String getLocalizedWeatherLabel(BuildContext context, String key) {
    final l10n = AppLocalizations.of(context);
    switch (key) {
      case 'clear':
        return l10n.weatherClear;
      case 'partly_cloudy':
        return l10n.weatherPartlyCloudy;
      case 'cloudy':
        return l10n.weatherCloudy;
      case 'fog':
        return l10n.weatherFog;
      case 'drizzle':
        return l10n.weatherDrizzle;
      case 'freezing_rain':
        return l10n.weatherFreezingRain;
      case 'rain':
        return l10n.weatherRain;
      case 'snow':
        return l10n.weatherSnow;
      case 'snow_grains':
        return l10n.weatherSnowGrains;
      case 'rain_shower':
        return l10n.weatherRainShower;
      case 'snow_shower':
        return l10n.weatherSnowShower;
      case 'thunderstorm':
        return l10n.weatherThunderstorm;
      case 'thunderstorm_heavy':
        return l10n.weatherThunderstormHeavy;
      default:
        return key;
    }
  }

  // 简化分类到具体天气key的映射
  static const filterCategoryToKeys = {
    'sunny': ['clear'],
    'rainy': [
      'drizzle',
      'freezing_rain',
      'rain',
      'rain_shower',
      'thunderstorm',
      'thunderstorm_heavy',
    ],
    'cloudy': ['partly_cloudy', 'cloudy', 'fog'],
    'snowy': ['snow', 'snow_grains', 'snow_shower'],
  };

  /// 根据筛选分类获取对应的具体天气key列表
  static List<String> getWeatherKeysByFilterCategory(String filterCategory) {
    return filterCategoryToKeys[filterCategory] ?? [];
  }

  /// 根据具体天气key获取对应的筛选分类
  static String? getFilterCategoryByWeatherKey(String weatherKey) {
    for (final entry in filterCategoryToKeys.entries) {
      if (entry.value.contains(weatherKey)) {
        return entry.key;
      }
    }
    return null;
  }

  /// 获取筛选分类的图标
  static IconData getFilterCategoryIcon(String filterCategory) {
    switch (filterCategory) {
      case 'sunny':
        return Icons.wb_sunny;
      case 'rainy':
        return Icons.water_drop;
      case 'cloudy':
        return Icons.cloud;
      case 'snowy':
        return Icons.ac_unit;
      default:
        return Icons.cloud_queue;
    }
  }

  /// 获取筛选分类的本地化标签（用于 UI 显示）
  static String getLocalizedFilterCategoryLabel(
    BuildContext context,
    String filterCategory,
  ) {
    final l10n = AppLocalizations.of(context);
    switch (filterCategory) {
      case 'sunny':
        return l10n.weatherFilterSunny;
      case 'rainy':
        return l10n.weatherFilterRainy;
      case 'cloudy':
        return l10n.weatherFilterCloudy;
      case 'snowy':
        return l10n.weatherFilterSnowy;
      default:
        return filterCategory;
    }
  }
}
