import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/config/release_highlights.dart';
import 'package:thoughtecho/controllers/search_controller.dart';
import 'package:thoughtecho/core/config/distribution_config.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/ai_task.dart';
import 'package:thoughtecho/models/app_settings.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/models/weather_data.dart';
import 'package:thoughtecho/pages/home/home_refresh_coordinator.dart';
import 'package:thoughtecho/pages/home_page.dart';
import 'package:thoughtecho/services/ai_service.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/clipboard_service.dart';
import 'package:thoughtecho/services/connectivity_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/excerpt_intent_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/insight_history_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/network_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/services/unified_log_service.dart';
import 'package:thoughtecho/services/weather_cache_manager.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/services/webdav_sync_service.dart';
import 'package:thoughtecho/utils/mmkv_binary_reader.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import '../test_harness.dart';

// ============================================================================
// SQLite SQL 计数、计划探针与低端机闪存延迟包装器
// ============================================================================

class SqlMetricsRecorder {
  int totalQueries = 0;
  int selectQueries = 0;
  int writeQueries = 0;
  int ddlQueries = 0;
  int pragmaQueries = 0;
  int transactions = 0;
  int fullTableScanOrHijackQueries = 0;
  int totalSqlElapsedMicroseconds = 0;
  bool enabled = false;

  void reset() {
    totalQueries = 0;
    selectQueries = 0;
    writeQueries = 0;
    ddlQueries = 0;
    pragmaQueries = 0;
    transactions = 0;
    fullTableScanOrHijackQueries = 0;
    totalSqlElapsedMicroseconds = 0;
  }

  void handleEvent(SqfliteLoggerEvent event) {
    if (!enabled) return;
    if (event is SqfliteLoggerSqlEvent) {
      totalSqlElapsedMicroseconds += event.sw?.elapsedMicroseconds ?? 0;
      _recordSql(event.sql);
    } else if (event is SqfliteLoggerBatchEvent) {
      totalSqlElapsedMicroseconds += event.sw?.elapsedMicroseconds ?? 0;
      for (final op in event.operations) {
        _recordSql(op.sql);
      }
    }
  }

  void _recordSql(String sql) {
    totalQueries++;
    final upper = sql.trimLeft().toUpperCase();
    if (upper == 'BEGIN IMMEDIATE' || upper.startsWith('BEGIN')) {
      transactions++;
    }
    if (upper.startsWith('CREATE ') ||
        upper.startsWith('DROP ') ||
        upper.startsWith('ALTER ')) {
      ddlQueries++;
    } else if (upper.startsWith('PRAGMA ') ||
        upper.contains('PRAGMA_TABLE_INFO')) {
      pragmaQueries++;
    } else if (upper.startsWith('INSERT ') ||
        upper.startsWith('UPDATE ') ||
        upper.startsWith('DELETE ')) {
      writeQueries++;
    } else {
      selectQueries++;
    }

    if (upper.contains('NOT GLOB') ||
        upper.contains('SELECT DISTINCT SENTIMENT FROM QUOTES') ||
        upper.contains('SELECT * FROM QUOTES LIMIT 1') ||
        (upper.contains('DAY_PERIOD IS NULL') &&
            upper.startsWith('UPDATE QUOTES'))) {
      fullTableScanOrHijackQueries++;
    }
  }
}

// ============================================================================
// 受控网络、定位、通知桩（保证 100% 确定性且零外网依赖）
// ============================================================================

class _ControlledHttpClientAdapter implements HttpClientAdapter {
  Duration hitokotoLatency = const Duration(milliseconds: 60);
  Duration nominatimLatency = const Duration(milliseconds: 55);
  Duration weatherLatency = const Duration(milliseconds: 65);
  bool weatherConnectionTimeout = false;
  Duration maxSimulatedConnectTimeoutCap = const Duration(milliseconds: 900);
  int totalRequests = 0;
  int weatherRequests = 0;
  int totalNetworkWaitMicroseconds = 0;

  void resetCounters() {
    totalRequests = 0;
    weatherRequests = 0;
    totalNetworkWaitMicroseconds = 0;
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    totalRequests++;
    final uri = options.uri.toString();

    Future<void> waitWithCancel(Duration duration) async {
      final sw = Stopwatch()..start();
      final completer = Completer<void>();
      Zone.root.createTimer(duration, () {
        if (!completer.isCompleted) {
          completer.complete();
        }
      });
      if (cancelFuture != null) {
        await Future.any<void>(<Future<void>>[
          completer.future,
          cancelFuture,
        ]);
      } else {
        await completer.future;
      }
      sw.stop();
      totalNetworkWaitMicroseconds += sw.elapsedMicroseconds;
      if (options.cancelToken?.isCancelled ?? false) {
        throw DioException.requestCancelled(
          requestOptions: options,
          reason: options.cancelToken?.cancelError,
        );
      }
    }

    if (uri.contains('api.open-meteo.com')) {
      weatherRequests++;
      if (weatherConnectionTimeout) {
        final configuredConnectTimeout =
            options.connectTimeout ?? const Duration(seconds: 15);
        final simulatedWait =
            configuredConnectTimeout < maxSimulatedConnectTimeoutCap
                ? configuredConnectTimeout
                : maxSimulatedConnectTimeoutCap;
        await waitWithCancel(simulatedWait);
        throw DioException.connectionTimeout(
          timeout: configuredConnectTimeout,
          requestOptions: options,
        );
      }
      await waitWithCancel(weatherLatency);
      return ResponseBody.fromString(
        jsonEncode(<String, dynamic>{
          'current': <String, dynamic>{
            'temperature_2m': 22.5,
            'weather_code': 0,
          },
        }),
        200,
        headers: <String, List<String>>{
          Headers.contentTypeHeader: <String>['application/json'],
        },
      );
    }

    if (uri.contains('nominatim.openstreetmap.org')) {
      await waitWithCancel(nominatimLatency);
      return ResponseBody.fromString(
        jsonEncode(<String, dynamic>{
          'name': 'MockPOI',
          'address': <String, dynamic>{
            'country': '中国',
            'province': '示例省',
            'city': '示例市',
            'district': '示例一区',
          },
        }),
        200,
        headers: <String, List<String>>{
          Headers.contentTypeHeader: <String>['application/json'],
        },
      );
    }

    // 默认视为每日一言请求（如 hitokoto.cn）
    await waitWithCancel(hitokotoLatency);
    return ResponseBody.fromString(
      jsonEncode(<String, dynamic>{
        'hitokoto': '流水不争先，争的是滔滔不绝。',
        'from_who': '示例作者',
        'from': '示例文集',
        'type': 'd',
      }),
      200,
      headers: <String, List<String>>{
        Headers.contentTypeHeader: <String>['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _BenchmarkGeolocatorPlatform extends GeolocatorPlatform {
  Duration positionDelay = const Duration(milliseconds: 50);
  int getCurrentPositionCalls = 0;
  int totalLocationWaitMicroseconds = 0;

  void resetCounters() {
    getCurrentPositionCalls = 0;
    totalLocationWaitMicroseconds = 0;
  }

  @override
  Future<bool> isLocationServiceEnabled() async => true;

  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.whileInUse;

  @override
  Future<LocationPermission> requestPermission() async =>
      LocationPermission.whileInUse;

  @override
  Future<Position> getCurrentPosition({
    LocationSettings? locationSettings,
  }) async {
    getCurrentPositionCalls++;
    final sw = Stopwatch()..start();
    final completer = Completer<void>();
    Zone.root.createTimer(positionDelay, () {
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
    await completer.future;
    sw.stop();
    totalLocationWaitMicroseconds += sw.elapsedMicroseconds;
    return Position(
      latitude: 30.25,
      longitude: 120.15,
      timestamp: DateTime.utc(2026, 5, 10, 0, 0),
      accuracy: 15.0,
      altitude: 10.0,
      altitudeAccuracy: 5.0,
      heading: 0.0,
      headingAccuracy: 0.0,
      speed: 0.0,
      speedAccuracy: 0.0,
    );
  }

  @override
  Future<Position?> getLastKnownPosition({
    bool forceLocationManager = false,
  }) async =>
      null;
}

class _BenchmarkNotificationsPlugin implements FlutterLocalNotificationsPlugin {
  final DateTime Function() nowProvider;
  final Map<int, DateTime> _scheduled = <int, DateTime>{};
  int scheduledCount = 0;
  int cancelledCount = 0;

  _BenchmarkNotificationsPlugin({required this.nowProvider});

  @override
  Future<bool?> initialize(
    InitializationSettings initializationSettings, {
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
        onDidReceiveBackgroundNotificationResponse,
  }) async =>
      true;

  @override
  T? resolvePlatformSpecificImplementation<
          T extends FlutterLocalNotificationsPlatform>() =>
      null;

  @override
  Future<void> zonedSchedule(
    int id,
    String? title,
    String? body,
    tz.TZDateTime scheduledDate,
    NotificationDetails notificationDetails, {
    required AndroidScheduleMode androidScheduleMode,
    String? payload,
    DateTimeComponents? matchDateTimeComponents,
  }) async {
    scheduledCount++;
    _scheduled[id] = scheduledDate;
  }

  @override
  Future<void> cancel(int id, {String? tag}) async {
    cancelledCount++;
    _scheduled.remove(id);
  }

  @override
  Future<void> cancelAll() async {
    cancelledCount++;
    _scheduled.clear();
  }

  @override
  Future<List<ActiveNotification>> getActiveNotifications() async =>
      const <ActiveNotification>[];

  @override
  Future<List<PendingNotificationRequest>> pendingNotificationRequests() async {
    final nowMs = nowProvider().millisecondsSinceEpoch;
    return <PendingNotificationRequest>[
      for (final entry in _scheduled.entries)
        if (entry.value.millisecondsSinceEpoch > nowMs)
          PendingNotificationRequest(entry.key, null, null, null),
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkConnectivityService extends ChangeNotifier
    implements ConnectivityService {
  @override
  bool get isConnected => true;

  @override
  Future<bool> checkConnectionNow() async => true;

  @override
  Future<bool> isCellularConnection() async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkAIService extends ChangeNotifier implements AIService {
  @override
  bool hasValidApiKey({AITask? task}) => false;

  @override
  String buildLocalEmptyPeriodInsight({
    required String periodLabel,
    int? daysSinceLastNote,
    bool everWroteAnything = true,
    bool isFallback = false,
  }) =>
      '$periodLabel暂无记录。';

  @override
  String buildLocalReportInsight({
    required String periodLabel,
    String? mostTimePeriod,
    String? mostWeather,
    String? topTag,
    required int activeDays,
    required int noteCount,
    required int totalWordCount,
    bool isFallback = false,
  }) =>
      '$periodLabel共记录 $noteCount 条思考。';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkFeatureGuideService extends ChangeNotifier
    implements FeatureGuideService {
  @override
  bool hasShown(String guideId) => true;
  @override
  Future<void> markAsShown(String guideId) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkClipboardService extends ChangeNotifier
    implements ClipboardService {
  @override
  bool get enableClipboardMonitoring => false;
  @override
  Future<Map<String, dynamic>?> checkClipboard() async => null;
  @override
  void showClipboardCapturePrompt(
    BuildContext context,
    Map<String, dynamic> clipboardData, {
    required ClipboardCaptureAccepted onAccept,
  }) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkInsightHistoryService extends ChangeNotifier
    implements InsightHistoryService {
  @override
  PeriodicInsight? getInsightBySignature(String signature) => null;
  @override
  Future<void> addInsight({
    required String insight,
    required String periodType,
    required String periodLabel,
    bool isAiGenerated = true,
    String? dataSignature,
  }) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkExcerptIntentService implements ExcerptIntentService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkUnifiedLogService extends ChangeNotifier
    implements UnifiedLogService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkWebDAVSyncService extends ChangeNotifier
    implements WebDAVSyncService {
  @override
  bool get enabled => false;

  @override
  WebDAVSyncStatus get syncStatus => WebDAVSyncStatus.idle;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BenchmarkUiLocationService extends ChangeNotifier
    implements LocationService {
  @override
  String? get city => '示例市';
  @override
  bool get hasLocationPermission => false;
  @override
  bool get isLocationServiceEnabled => false;
  @override
  bool get isInitialized => true;
  @override
  bool get isLoading => false;
  @override
  String? get currentAddress => '中国, 示例省, 示例市';
  @override
  bool get hasCoordinates => false;
  @override
  Position? get currentPosition => null;
  @override
  Future<void> init() async {}
  @override
  Future<void> refreshServiceStatus() async {}
  @override
  String getFormattedLocation() => '示例省·示例市';
  @override
  String getDisplayLocation() => '示例省·示例市';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InMemoryWeatherCacheManager extends WeatherCacheManager {
  WeatherData? storedData;

  @override
  Future<void> initialize() async {}

  @override
  Future<WeatherData?> loadWeatherData({
    double? latitude,
    double? longitude,
    Duration? maxAge,
  }) async {
    final data = storedData;
    if (data == null) return null;
    final effectiveMaxAge = maxAge ?? const Duration(minutes: 30);
    if (DateTime.now().difference(data.timestamp) > effectiveMaxAge) {
      return null;
    }
    return data;
  }

  @override
  Future<WeatherData?> loadWeatherDataIgnoreExpiry({
    double? latitude,
    double? longitude,
  }) async {
    return storedData;
  }

  @override
  Future<void> saveWeatherData(WeatherData weatherData) async {
    storedData = weatherData;
  }
}

// ============================================================================
// 真实分布确定性夹具构建器
// ============================================================================

class _FixtureConfig {
  final int noteCount;
  final int deletedNoteCount;
  final int hiddenNoteCount;
  final int sessionCount;
  final int messageCount;
  final int mmkvArchiveBytes;

  const _FixtureConfig({
    required this.noteCount,
    required this.deletedNoteCount,
    required this.hiddenNoteCount,
    required this.sessionCount,
    required this.messageCount,
    required this.mmkvArchiveBytes,
  });
}

class _ScenarioMetrics {
  final String name;
  final double totalMs;
  final double pureComputeMs;
  final double waitAndRedundantIoMs;
  final double mainIsolateSyncBlockMs;
  final int sqlTotal;
  final int sqlFullScansOrHijacks;
  final String extraSummary;

  const _ScenarioMetrics({
    required this.name,
    required this.totalMs,
    required this.pureComputeMs,
    required this.waitAndRedundantIoMs,
    required this.mainIsolateSyncBlockMs,
    required this.sqlTotal,
    required this.sqlFullScansOrHijacks,
    this.extraSummary = '',
  });
}

Future<void> _seedRealisticFixture({
  required DatabaseFactory rawFactory,
  required String dbDirPath,
  required String chatDbPath,
  required String mmkvBasePath,
  required _FixtureConfig config,
}) async {
  // 1. 生成数 MB 已迁移 .migrated.bak 与 .crc（无明文凭据，已迁移稳态用户）
  final encoder = MmkvBinaryEncoder()
    ..writeString('theme_style', 'paper')
    ..writeBool('app_installed_v2', true)
    ..writeString('daily_quote_provider', 'hitokoto');
  final fillerChunk = List<String>.filled(32, '合成历史偏好设置缓存块').join('_');
  var idx = 0;
  while (idx < 120) {
    encoder.writeString('legacy_pref_pad_$idx', fillerChunk);
    idx++;
  }
  File('$mmkvBasePath.migrated.bak').writeAsBytesSync(
    encoder.toFileBytes(minTotalSize: config.mmkvArchiveBytes),
  );
  File('$mmkvBasePath.migrated.bak.crc').writeAsBytesSync(
    encoder.toCrcBytes(),
  );

  // 2. 构建真实主数据库 thoughtecho.db（使用当前生产 Schema）
  final mainDbPath = p.join(dbDirPath, 'thoughtecho.db');
  final schemaDefs = DatabaseSchemaDefinitions();
  final mainDb = await rawFactory.openDatabase(
    mainDbPath,
    options: OpenDatabaseOptions(
      version: DatabaseSchemaDefinitions.schemaVersion,
      onCreate: (db, version) async {
        await schemaDefs.createCurrentSchema(db);
      },
    ),
  );

  final rng = Random(20260510);
  const weathers = <String>['sunny', 'cloudy', 'rainy', 'windy'];
  const dayPeriods = <String>['morning', 'afternoon', 'evening', 'night'];
  const tagIds = <String>[
    'default_hitokoto',
    'default_novel',
    'default_philosophy',
    'default_poem',
    'default_original',
    'default_movie',
  ];
  const defaultTags = <Map<String, Object?>>[
    {'id': 'default_hitokoto', 'name': '每日一言', 'icon': 'format_quote'},
    {'id': 'default_anime', 'name': '动画', 'icon': '🎬'},
    {'id': 'default_comic', 'name': '漫画', 'icon': '📚'},
    {'id': 'default_game', 'name': '游戏', 'icon': '🎮'},
    {'id': 'default_novel', 'name': '文学', 'icon': '📖'},
    {'id': 'default_original', 'name': '原创', 'icon': '✨'},
    {'id': 'default_internet', 'name': '来自网络', 'icon': '🌐'},
    {'id': 'default_other', 'name': '其他', 'icon': '📦'},
    {'id': 'default_movie', 'name': '影视', 'icon': '🎞️'},
    {'id': 'default_poem', 'name': '诗词', 'icon': '🪶'},
    {'id': 'default_music', 'name': '网易云', 'icon': '🎧'},
    {'id': 'default_philosophy', 'name': '哲学', 'icon': '🤔'},
    {'id': 'system_hidden_tag', 'name': '隐藏笔记', 'icon': '🔒'},
  ];

  final baseNow = DateTime(2026, 5, 10, 7, 30);

  await mainDb.transaction((txn) async {
    final batch = txn.batch();
    for (final tag in defaultTags) {
      batch.insert('categories', <String, Object?>{
        'id': tag['id'],
        'name': tag['name'],
        'is_default': 1,
        'icon_name': tag['icon'],
        'last_modified': '2026-05-01T00:00:00.000Z',
      });
    }

    for (var i = 0; i < config.noteCount; i++) {
      final isDeleted = i < config.deletedNoteCount ? 1 : 0;
      final isHidden = !isDeleted.isOdd &&
          i >= config.deletedNoteCount &&
          i < config.deletedNoteCount + config.hiddenNoteCount;

      DateTime noteDate;
      if (i % 40 == 0) {
        // 去年今日
        noteDate = DateTime(2025, 5, 10, 8 + (i % 12), (i * 7) % 60);
      } else if (i % 40 == 1) {
        // 上月今日
        noteDate = DateTime(2026, 4, 10, 8 + (i % 12), (i * 7) % 60);
      } else if (i % 40 == 2) {
        // 上周今日
        noteDate = DateTime(2026, 5, 3, 8 + (i % 12), (i * 7) % 60);
      } else if (i % 25 == 0) {
        // 本周内活跃笔记（供探索页周期统计）
        noteDate = baseNow.subtract(Duration(hours: (i % 96) + 1));
      } else {
        noteDate = baseNow.subtract(
          Duration(
            days: 5 + (i % 700),
            hours: rng.nextInt(23),
            minutes: rng.nextInt(59),
          ),
        );
      }

      final districtIdx = (i % 8) + 1;
      final contentText = '第 $i 条思考记录：在时间流逝中保持专注与复盘，探索长周期认知沉淀与日常节律之间的平衡点。'
          '记录样本编号 #$i，用于验证富文本折叠排版测量、多标签关联与历史回顾筛选。';
      final deltaJson = jsonEncode(<Map<String, dynamic>>[
        <String, dynamic>{
          'insert': '第 $i 条思考记录',
          'attributes': <String, dynamic>{'bold': true},
        },
        <String, dynamic>{'insert': '：在时间流逝中保持专注与复盘，探索长周期认知沉淀与日常节律之间的平衡点。\n'},
        <String, dynamic>{
          'insert': '延伸摘录段落：保持克制的设计与清晰的数据边界，让每一次打开都轻盈敏锐。\n',
        },
      ]);

      final quoteId = 'quote_${i.toString().padLeft(6, "0")}';
      final isoDate = noteDate.toIso8601String();
      final chosenTag = tagIds[i % tagIds.length];

      batch.insert('quotes', <String, Object?>{
        'id': quoteId,
        'content': contentText,
        'date': isoDate,
        'source': '示例作者 - 示例文集',
        'source_author': '示例作者',
        'source_work': '示例文集',
        'category_id': chosenTag,
        'location': '中国, 示例省, 示例市, 示例$districtIdx区',
        'latitude': 30.25,
        'longitude': 120.15,
        'poi_name': 'MockPOI_$districtIdx',
        'weather': weathers[i % weathers.length],
        'temperature': '22°C',
        'delta_content': deltaJson,
        'day_period': dayPeriods[i % dayPeriods.length],
        'last_modified': isoDate,
        'favorite_count': i % 7 == 0 ? 3 : 0,
        'is_deleted': isDeleted,
        'deleted_at': isDeleted == 1 ? '2026-05-09T12:00:00.000Z' : null,
      });

      batch.insert('quote_tags', <String, Object?>{
        'quote_id': quoteId,
        'tag_id': chosenTag,
      });
      if (isHidden) {
        batch.insert('quote_tags', <String, Object?>{
          'quote_id': quoteId,
          'tag_id': 'system_hidden_tag',
        });
      }
    }
    await batch.commit(noResult: true);
  });
  await mainDb.close();

  // 3. 构建真实会话数据库 chat.db（含数百会话与数千~上万条消息）
  final chatService = ChatSessionService(databasePath: chatDbPath);
  await chatService.init();
  await chatService.close();
  chatService.dispose();

  final rawChatDb = await rawFactory.openDatabase(chatDbPath);
  await rawChatDb.transaction((txn) async {
    final batch = txn.batch();
    final messagesPerSession =
        max(1, config.messageCount ~/ max(1, config.sessionCount));
    var msgSeq = 0;
    for (var s = 0; s < config.sessionCount; s++) {
      final sessionId = 'sess_${s.toString().padLeft(5, "0")}';
      final isAgentSession = s % 4 != 0; // 75% 为探索页全局 Thoughter 会话
      final ts = DateTime.utc(2026, 5, 1)
          .add(Duration(minutes: s * 5))
          .toIso8601String();
      batch.insert('chat_sessions', <String, Object?>{
        'id': sessionId,
        'session_type': isAgentSession ? 'agent' : 'note',
        'note_id': isAgentSession ? null : 'quote_000100',
        'title': '深度复盘对话 #$s',
        'created_at': ts,
        'last_active_at': ts,
        'updated_at': ts,
        'is_pinned': s < 2 ? 1 : 0,
      });

      final countForThis = s == config.sessionCount - 1
          ? (config.messageCount - msgSeq)
          : messagesPerSession;
      for (var m = 0; m < countForThis; m++) {
        final msgTs = DateTime.utc(2026, 5, 1)
            .add(Duration(minutes: s * 5, seconds: m * 3))
            .toIso8601String();
        batch.insert('chat_messages', <String, Object?>{
          'id': 'msg_${msgSeq.toString().padLeft(6, "0")}',
          'session_id': sessionId,
          'role': m.isEven ? 'user' : 'assistant',
          'content': '围绕阶段性目标与日常节律的第 $msgSeq 条对话消息内容摘要。',
          'created_at': msgTs,
          'updated_at': msgTs,
          'included_in_context': 1,
        });
        msgSeq++;
      }
    }
    await batch.commit(noResult: true);
  });
  await rawChatDb.close();
}

Map<String, Object> _buildInitialSharedPreferencesMap() {
  final smartPushSettings = SmartPushSettings(
    enabled: true,
    pushMode: PushMode.smart,
    enabledPastNoteTypes: const <PastNoteType>{
      PastNoteType.yearAgoToday,
      PastNoteType.monthAgoToday,
      PastNoteType.weekAgoToday,
      PastNoteType.sameLocation,
      PastNoteType.sameWeather,
      PastNoteType.randomMemory,
    },
    pushTimeSlots: const <PushTimeSlot>[
      PushTimeSlot(hour: 8, minute: 30, label: '晨间回顾', enabled: true),
      PushTimeSlot(hour: 13, minute: 0, label: '午间思考', enabled: true),
      PushTimeSlot(hour: 21, minute: 0, label: '晚间沉淀', enabled: true),
    ],
    dailyQuotePushEnabled: true,
    dailyQuotePushTime: const PushTimeSlot(
      hour: 8,
      minute: 0,
      label: '每日一言',
      enabled: true,
    ),
  );
  final appSettings = AppSettings.defaultSettings().copyWith(
    useLocalQuotesOnly: true,
    defaultStartPage: 0,
  );
  return <String, Object>{
    kKvEngineMigratedKey: true,
    'app_installed_v2': true,
    'initial_database_setup_complete': true,
    'sentry_disclosure_shown': true,
    'last_seen_release_version': ReleaseHighlights.latestVersion,
    'app_settings': jsonEncode(appSettings.toJson()),
    'smart_push_settings_v2': jsonEncode(smartPushSettings.toJson()),
    'smart_push_last_daily_quote': jsonEncode(<String, String>{
      'hitokoto': '日拱一卒，功不唐捐。',
      'from_who': '示例作者',
      'from': '示例随笔',
    }),
    'smart_push_last_daily_quote_date': '2026-05-10',
  };
}

double _percentile(List<double> sortedValues, double p) {
  if (sortedValues.isEmpty) return 0;
  if (sortedValues.length == 1) return sortedValues.first;
  final rank = (p / 100.0) * (sortedValues.length - 1);
  final lower = rank.floor();
  final upper = rank.ceil();
  if (lower == upper) return sortedValues[lower];
  final weight = rank - lower;
  return sortedValues[lower] * (1 - weight) + sortedValues[upper] * weight;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DatabaseFactory rawFfiFactory;
  late SqlMetricsRecorder sqlRecorder;
  late DatabaseFactory countingFactory;
  late _ControlledHttpClientAdapter httpAdapter;
  GeolocatorPlatform? originalGeolocator;
  late _BenchmarkGeolocatorPlatform geolocatorPlatform;

  setUpAll(() async {
    await TestHarness.initialize();
    tz_data.initializeTimeZones();
    tz.setLocalLocation(tz.getLocation('Etc/GMT-8'));
    sqfliteFfiInit();
    rawFfiFactory = databaseFactoryFfi;
    sqlRecorder = SqlMetricsRecorder();
    // ignore: invalid_use_of_visible_for_testing_member, experimental_member_use
    countingFactory = SqfliteDatabaseFactoryLogger(
      rawFfiFactory,
      options: SqfliteLoggerOptions(
        log: sqlRecorder.handleEvent,
        type: SqfliteDatabaseFactoryLoggerType.all,
      ),
    );
    databaseFactory = countingFactory;

    httpAdapter = _ControlledHttpClientAdapter();
    await NetworkService.instance.init();
    NetworkService.instance.generalDio.httpClientAdapter = httpAdapter;

    originalGeolocator = GeolocatorPlatform.instance;
    geolocatorPlatform = _BenchmarkGeolocatorPlatform();
    GeolocatorPlatform.instance = geolocatorPlatform;
    DistributionConfig.debugChannelOverride = DistributionChannel.play;
  });

  tearDownAll(() async {
    if (originalGeolocator != null) {
      GeolocatorPlatform.instance = originalGeolocator!;
    }
    DistributionConfig.debugChannelOverride = null;
    databaseFactory = rawFfiFactory;
  });

  testWidgets(
    'Four-Scenario Lifecycle Benchmark (Cold Start / Warm Resume / Extended Wake / Low-End Device)',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final results = <_ScenarioMetrics>[];
      late Directory tempRoot;
      await tester.runAsync(() async {
        tempRoot =
            await TestHarness.createTempDirectory('lifecycle_4scenarios_bench');
      });
      addTearDown(() async {
        await tester.runAsync(() async {
          await TestHarness.deleteTempDirectory(tempRoot);
        });
      });

      // ======================================================================
      // 准备标准场景夹具（5,000 条富文本笔记 + 3,000 条聊天消息 + 4 MB .migrated.bak）
      // ======================================================================
      debugPrint('[PROGRESS] Seeding standard fixture...');
      final stdDir = Directory(p.join(tempRoot.path, 'standard'))
        ..createSync(recursive: true);
      final stdDbDir = Directory(p.join(stdDir.path, 'databases'))
        ..createSync(recursive: true);
      final stdChatDbPath = p.join(stdDir.path, 'chat.db');
      final stdMmkvPath = p.join(stdDir.path, 'mmkv.default');

      await tester.runAsync(() async {
        sqlRecorder.enabled = false;
        await _seedRealisticFixture(
          rawFactory: rawFfiFactory,
          dbDirPath: stdDbDir.path,
          chatDbPath: stdChatDbPath,
          mmkvBasePath: stdMmkvPath,
          config: const _FixtureConfig(
            noteCount: 5000,
            deletedNoteCount: 200,
            hiddenNoteCount: 50,
            sessionCount: 150,
            messageCount: 3000,
            mmkvArchiveBytes: 4 * 1024 * 1024,
          ),
        );
        await rawFfiFactory.setDatabasesPath(stdDbDir.path);
        await countingFactory.setDatabasesPath(stdDbDir.path);
      });

      // 预演一次历史会话（代表用户此前已完成首次升级，现进行常规冷启动）
      debugPrint('[PROGRESS] Running prior session warmup...');
      SharedPreferences.setMockInitialValues(
          _buildInitialSharedPreferencesMap());
      await tester.runAsync(() async {
        AppPreferencesService().configureForTesting(
          candidateMmkvFiles: <String>[stdMmkvPath],
        );
        await AppPreferencesService().init();
        await DatabaseService.closeDatabase();
        await DatabaseService().init();
        // 对可写主库触发一次后台健康巡检，模拟已安装应用的稳态库环境
        await DatabaseService.closeDatabase();

        final warmChat = ChatSessionService(databasePath: stdChatDbPath);
        await warmChat.init();
        await warmChat.close();
        warmChat.dispose();
      });

      // ======================================================================
      // SCENARIO 1: 冷启动（Cold Start）
      // ======================================================================
      late SmartPushService activeSmartPush;
      late ChatSessionService activeChatService;
      late LocationService activeLocationService;
      late WeatherService activeWeatherService;
      late SettingsService settingsService;
      late _InMemoryWeatherCacheManager weatherCache;
      late _BenchmarkNotificationsPlugin notificationsPlugin;
      late BuildContext capturedCoordinatorContext;
      var currentNow = DateTime(2026, 5, 10, 9, 0);

      final uiLocationService = _BenchmarkUiLocationService();
      final webdavSyncService = _BenchmarkWebDAVSyncService();
      final searchController = NoteSearchController();
      final connectivityService = _BenchmarkConnectivityService();
      final aiService = _BenchmarkAIService();
      final featureGuideService = _BenchmarkFeatureGuideService();
      final clipboardService = _BenchmarkClipboardService();
      final insightHistoryService = _BenchmarkInsightHistoryService();
      final excerptIntentService = _BenchmarkExcerptIntentService();
      final unifiedLogService = _BenchmarkUnifiedLogService();

      httpAdapter
        ..weatherConnectionTimeout = false
        ..hitokotoLatency = const Duration(milliseconds: 60)
        ..nominatimLatency = const Duration(milliseconds: 55)
        ..weatherLatency = const Duration(milliseconds: 65)
        ..resetCounters();
      geolocatorPlatform
        ..positionDelay = const Duration(milliseconds: 50)
        ..resetCounters();
      sqlRecorder
        ..reset()
        ..enabled = true;

      var coldPreFrameKvMs = 0.0;
      var coldDbInitAndFirstQueryMs = 0.0;
      var coldPostLaunchChatAndPushMs = 0.0;
      var coldRefreshInitMs = 0.0;
      var coldMainSyncBlockMs = 0.0;

      debugPrint('[PROGRESS] Starting Scenario 1 (Cold Start)...');
      final coldTotalSw = Stopwatch()..start();

      // 1.1 首帧前：AppPreferencesService + DatabaseService 初始化与首屏查询
      await tester.runAsync(() async {
        AppPreferencesService().configureForTesting(
          candidateMmkvFiles: <String>[stdMmkvPath],
        );
        final kvSw = Stopwatch()..start();
        await AppPreferencesService().init();
        settingsService = await SettingsService.create();
        kvSw.stop();
        coldPreFrameKvMs = kvSw.elapsedMicroseconds / 1000.0;

        final dbSw = Stopwatch()..start();
        await DatabaseService().init();
        final firstPage = await DatabaseService().getUserQuotes(limit: 20);
        expect(firstPage, hasLength(20));
        dbSw.stop();
        coldDbInitAndFirstQueryMs = dbSw.elapsedMicroseconds / 1000.0;

        activeLocationService = LocationService()..currentLocaleCode = 'zh';
        weatherCache = _InMemoryWeatherCacheManager();
        activeWeatherService = WeatherService()
          ..cacheManagerForTesting = weatherCache;
        activeChatService = ChatSessionService(databasePath: stdChatDbPath);
        notificationsPlugin = _BenchmarkNotificationsPlugin(
          nowProvider: () => currentNow,
        );
        activeSmartPush = SmartPushService(
          databaseService: DatabaseService(),
          locationService: activeLocationService,
          mmkvService: AppPreferencesService(),
          notificationsPlugin: notificationsPlugin,
          isAndroidOverride: true,
          isIOSOverride: false,
          timeZoneOverride: 'Etc/GMT-8',
          canScheduleExactAlarmsOverride: () async => false,
          registerPreScheduleRenewalOverride: () async {},
          cancelPreScheduleRenewalOverride: () async {},
          nowProvider: () => currentNow,
        )..setWeatherService(activeWeatherService);
      });

      debugPrint('[PROGRESS] Pumping HomePage in Scenario 1...');
      // 1.2 HomePage 首帧挂载 + 首屏空闲窗口（测试离屏标签页挂载/预取/TextPainter 预热开销）
      final mountSyncSw = Stopwatch()..start();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<bool>.value(value: true),
            ChangeNotifierProvider<DatabaseService>.value(
              value: DatabaseService(),
            ),
            ChangeNotifierProvider<SettingsService>.value(
              value: settingsService,
            ),
            ChangeNotifierProvider<NoteSearchController>.value(
              value: searchController,
            ),
            ChangeNotifierProvider<ConnectivityService>.value(
              value: connectivityService,
            ),
            ChangeNotifierProvider<AIService>.value(value: aiService),
            ChangeNotifierProvider<LocationService>.value(
              value: uiLocationService,
            ),
            ChangeNotifierProvider<WeatherService>.value(
              value: activeWeatherService,
            ),
            Provider<ExcerptIntentService>.value(value: excerptIntentService),
            ChangeNotifierProvider<SmartPushService>.value(
              value: activeSmartPush,
            ),
            ChangeNotifierProvider<FeatureGuideService>.value(
              value: featureGuideService,
            ),
            ChangeNotifierProvider<ClipboardService>.value(
              value: clipboardService,
            ),
            ChangeNotifierProvider<InsightHistoryService>.value(
              value: insightHistoryService,
            ),
            ChangeNotifierProvider<ChatSessionService>.value(
              value: activeChatService,
            ),
            ChangeNotifierProvider<UnifiedLogService>.value(
              value: unifiedLogService,
            ),
            ChangeNotifierProvider<WebDAVSyncService>.value(
              value: webdavSyncService,
            ),
          ],
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('zh'),
            home: Stack(
              children: [
                const HomePage(),
                Offstage(
                  child: MultiProvider(
                    providers: [
                      ChangeNotifierProvider<LocationService>.value(
                        value: activeLocationService,
                      ),
                      ChangeNotifierProvider<WeatherService>.value(
                        value: activeWeatherService,
                      ),
                      ChangeNotifierProvider<ConnectivityService>.value(
                        value: connectivityService,
                      ),
                    ],
                    child: Builder(
                      builder: (ctx) {
                        capturedCoordinatorContext = ctx;
                        return const SizedBox.shrink();
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      mountSyncSw.stop();
      coldMainSyncBlockMs += mountSyncSw.elapsedMicroseconds / 1000.0;

      // 让首帧后挂起的异步流与空闲定时器（如隐藏页分页预取/TextPainter 预热）在 1.2s 空闲窗内执行并测量主线程同步帧耗时
      for (var step = 0; step < 6; step++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        final frameSw = Stopwatch()..start();
        await tester.pump(const Duration(milliseconds: 250));
        frameSw.stop();
        coldMainSyncBlockMs += frameSw.elapsedMicroseconds / 1000.0;
      }

      debugPrint('[PROGRESS] Running Scenario 1 post-launch async chain...');
      // 1.3 启动后关键异步链路：ChatSessionService 打开与迁移检查 + SmartPushService.initialize + HomeRefreshCoordinator.initialize
      await tester.runAsync(() async {
        databaseFactory = countingFactory;
        final chatPushSw = Stopwatch()..start();
        await activeChatService.migrateFromMainDatabase(
          DatabaseService().database,
        );
        await activeSmartPush.initialize(recordAppOpenOnLaunch: true);
        chatPushSw.stop();
        coldPostLaunchChatAndPushMs = chatPushSw.elapsedMicroseconds / 1000.0;

        final refreshSw = Stopwatch()..start();
        final coordinator = HomeRefreshCoordinator(
          context: capturedCoordinatorContext,
          isMounted: () => true,
          refreshQuote: () async {
            final res = await NetworkService.instance.get(
              'https://v1.hitokoto.cn/?c=d',
              timeoutSeconds: 5,
            );
            expect(res.statusCode, 200);
          },
          refreshPrompt: ({bool initialLoad = false}) async {},
        );
        await coordinator.initialize();
        refreshSw.stop();
        coldRefreshInitMs = refreshSw.elapsedMicroseconds / 1000.0;
      });

      final settleSw = Stopwatch()..start();
      await tester.pump(const Duration(milliseconds: 100));
      settleSw.stop();
      coldMainSyncBlockMs += settleSw.elapsedMicroseconds / 1000.0;

      coldTotalSw.stop();
      final coldTotalMs = coldTotalSw.elapsedMicroseconds / 1000.0;
      final coldNetworkAndLocWaitMs =
          (httpAdapter.totalNetworkWaitMicroseconds +
                  geolocatorPlatform.totalLocationWaitMicroseconds) /
              1000.0;
      // 串行等待与离屏冗余 I/O 包括：网络/定位串行等待 + 300ms 硬编码盲等/重复归档读取
      final coldWaitAndRedundantMs = min(
        coldTotalMs,
        coldPreFrameKvMs +
            coldRefreshInitMs.clamp(0, coldNetworkAndLocWaitMs + 320.0),
      );
      final coldComputeMs = max(0.0, coldTotalMs - coldWaitAndRedundantMs);

      results.add(
        _ScenarioMetrics(
          name: '1. 冷启动 (Cold Start)',
          totalMs: coldTotalMs,
          pureComputeMs: coldComputeMs,
          waitAndRedundantIoMs: coldWaitAndRedundantMs,
          mainIsolateSyncBlockMs: coldMainSyncBlockMs,
          sqlTotal: sqlRecorder.totalQueries,
          sqlFullScansOrHijacks: sqlRecorder.fullTableScanOrHijackQueries,
          extraSummary:
              'kv=${coldPreFrameKvMs.toStringAsFixed(1)}ms, db=${coldDbInitAndFirstQueryMs.toStringAsFixed(1)}ms, uiSync=${coldMainSyncBlockMs.toStringAsFixed(1)}ms, chat+push=${coldPostLaunchChatAndPushMs.toStringAsFixed(1)}ms, refreshInit=${coldRefreshInitMs.toStringAsFixed(1)}ms',
        ),
      );

      // ======================================================================
      // SCENARIO 2: 热恢复（Warm Resume）
      // 先模拟用户本会话内曾访问过“记录”页与“探索”页并回到“首页”（真实会话保活状态），
      // 随后触发一次只读分页加载 + 短暂前后台切换（paused -> 2 分钟无写入 -> resumed）
      // ======================================================================
      debugPrint(
          '[PROGRESS] Scenario 1 complete! Starting Scenario 2 (Warm Resume)...');
      // 访问记录页（index 1）与探索页（index 2）后切回首页（index 0）
      final navBar = find.byType(NavigationBar);
      if (navBar.evaluate().isNotEmpty) {
        final destinations = find.descendant(
          of: navBar,
          matching: find.byType(NavigationDestination),
        );
        if (destinations.evaluate().length >= 3) {
          await tester.tap(destinations.at(1));
          await tester.pump(const Duration(milliseconds: 100));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 100));

          await tester.tap(destinations.at(2));
          await tester.pump(const Duration(milliseconds: 100));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 100));

          await tester.tap(destinations.at(0));
          await tester.pump(const Duration(milliseconds: 300));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 200));
        }
      }

      databaseFactory = countingFactory;
      sqlRecorder.reset();
      httpAdapter.resetCounters();
      geolocatorPlatform.resetCounters();

      var warmMainSyncBlockMs = 0.0;
      var warmAsyncOverheadMs = 0.0;
      var warmIdlePollWaitMs = 0.0;
      final warmTotalSw = Stopwatch()..start();

      // 2.1 只读分页加载（验证是否误发全局 notifyListeners 惊群唤醒隐藏页与 SmartPush）
      await tester.runAsync(() async {
        final beforeEpoch =
            AppPreferencesService().getInt('smart_push_schedule_epoch') ?? 0;
        final beforeSched = notificationsPlugin.scheduledCount;
        final pageSw = Stopwatch()..start();
        await DatabaseService().loadMoreQuotes();
        await Future<void>.delayed(const Duration(milliseconds: 25));
        warmIdlePollWaitMs += 25.0;
        final afterEpoch =
            AppPreferencesService().getInt('smart_push_schedule_epoch') ?? 0;
        if (afterEpoch != beforeEpoch) {
          // 捕获到只读分页误触发了未 await 的全量推送重排：等待其真正执行完毕，计入场景 2 真实开销并防止串入场景 3
          for (var poll = 0;
              poll < 200 && notificationsPlugin.scheduledCount == beforeSched;
              poll++) {
            await Future<void>.delayed(const Duration(milliseconds: 15));
          }
          // 等待尾部剩余槽位落库完成
          await Future<void>.delayed(const Duration(milliseconds: 40));
          warmIdlePollWaitMs += 40.0;
        }
        pageSw.stop();
        warmAsyncOverheadMs +=
            max(0.0, pageSw.elapsedMicroseconds / 1000.0 - warmIdlePollWaitMs);
      });

      // 2.2 退后台 35 分钟（同日、未跨越任何已启用推送槽位、无任何写库）后热恢复 resumed
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      currentNow = currentNow.add(const Duration(minutes: 35));

      final resumeSyncSw = Stopwatch()..start();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      resumeSyncSw.stop();
      warmMainSyncBlockMs += resumeSyncSw.elapsedMicroseconds / 1000.0;

      await tester.runAsync(() async {
        final resumeAsyncSw = Stopwatch()..start();
        await activeSmartPush.handleAppResumed();
        resumeAsyncSw.stop();
        warmAsyncOverheadMs += resumeAsyncSw.elapsedMicroseconds / 1000.0;
      });

      // 推进恢复后的空闲定时器窗口（检验隐藏的 NoteListView 是否在 resumed 时重跑 120 条富文本预热）
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        final idlePumpSw = Stopwatch()..start();
        await tester.pump(const Duration(milliseconds: 250));
        idlePumpSw.stop();
        warmMainSyncBlockMs += idlePumpSw.elapsedMicroseconds / 1000.0;
      }

      warmTotalSw.stop();
      // 扣除基准测试主动给空闲轮询留出的静默片（warmIdlePollWaitMs + 4*15ms），精确反映真实业务开销
      final rawWarmElapsedMs = warmTotalSw.elapsedMicroseconds / 1000.0;
      final warmEffectiveTotalMs = max(
        warmMainSyncBlockMs + warmAsyncOverheadMs,
        rawWarmElapsedMs - warmIdlePollWaitMs - 60.0,
      );

      results.add(
        _ScenarioMetrics(
          name: '2. 热恢复 (Warm Resume)',
          totalMs: warmEffectiveTotalMs,
          pureComputeMs: warmMainSyncBlockMs,
          waitAndRedundantIoMs:
              max(0.0, warmEffectiveTotalMs - warmMainSyncBlockMs),
          mainIsolateSyncBlockMs: warmMainSyncBlockMs,
          sqlTotal: sqlRecorder.totalQueries,
          sqlFullScansOrHijacks: sqlRecorder.fullTableScanOrHijacksOrZero,
          extraSummary:
              'uiSync=${warmMainSyncBlockMs.toStringAsFixed(2)}ms, asyncListener+push=${warmAsyncOverheadMs.toStringAsFixed(2)}ms',
        ),
      );

      // ======================================================================
      // SCENARIO 3: 后台放置一段时间后的唤醒（Extended Background Wake）
      // 模拟后台静置 8 小时跨多个推送槽 + 天气缓存过期 + 天气接口连接超时回退过期缓存
      // ======================================================================
      databaseFactory = countingFactory;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();

      // 推进时钟 8 小时（07:47 -> 15:47，跨越 08:00 每日一言、08:30 晨间槽、13:00 午间槽）
      currentNow = currentNow.add(const Duration(hours: 8));
      // 将天气缓存置为 8 小时前的过期缓存，以便在弱网连接超时时验证过期缓存回退
      weatherCache.storedData = WeatherData(
        key: 'sunny',
        description: '晴',
        temperature: 21.0,
        iconCode: '0',
        timestamp: DateTime.now().subtract(const Duration(hours: 8)),
        latitude: 30.25,
        longitude: 120.15,
      );
      httpAdapter
        ..weatherConnectionTimeout = true
        ..maxSimulatedConnectTimeoutCap = const Duration(milliseconds: 650)
        ..hitokotoLatency = const Duration(milliseconds: 120)
        ..nominatimLatency = const Duration(milliseconds: 70)
        ..resetCounters();
      geolocatorPlatform
        ..positionDelay = const Duration(milliseconds: 60)
        ..resetCounters();
      sqlRecorder.reset();

      var wakePushRescheduleMs = 0.0;
      var wakeCoordinatorRefreshMs = 0.0;
      var wakeMainSyncBlockMs = 0.0;

      final wakeTotalSw = Stopwatch()..start();

      final wakeUiSw = Stopwatch()..start();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      wakeUiSw.stop();
      wakeMainSyncBlockMs += wakeUiSw.elapsedMicroseconds / 1000.0;

      await tester.runAsync(() async {
        final pushSw = Stopwatch()..start();
        await activeSmartPush.handleAppResumed();
        pushSw.stop();
        wakePushRescheduleMs = pushSw.elapsedMicroseconds / 1000.0;

        final refreshSw = Stopwatch()..start();
        final coordinator = HomeRefreshCoordinator(
          context: capturedCoordinatorContext,
          isMounted: () => true,
          refreshQuote: () async {
            final res = await NetworkService.instance.get(
              'https://v1.hitokoto.cn/?c=d',
              timeoutSeconds: 5,
            );
            expect(res.statusCode, 200);
          },
          refreshPrompt: ({bool initialLoad = false}) async {},
        );
        await coordinator.refresh();
        refreshSw.stop();
        wakeCoordinatorRefreshMs = refreshSw.elapsedMicroseconds / 1000.0;
      });

      final wakeSettleSw = Stopwatch()..start();
      await tester.pump(const Duration(milliseconds: 250));
      wakeSettleSw.stop();
      wakeMainSyncBlockMs += wakeSettleSw.elapsedMicroseconds / 1000.0;

      wakeTotalSw.stop();
      final wakeTotalMs = wakeTotalSw.elapsedMicroseconds / 1000.0;
      // 验证天气过期缓存降级生效（红线：降级行为 100% 保留）
      expect(activeWeatherService.hasData, isTrue);

      results.add(
        _ScenarioMetrics(
          name: '3. 后台长时唤醒 (Extended Wake)',
          totalMs: wakeTotalMs,
          pureComputeMs: wakePushRescheduleMs + wakeMainSyncBlockMs,
          waitAndRedundantIoMs: max(
              0.0, wakeTotalMs - wakePushRescheduleMs - wakeMainSyncBlockMs),
          mainIsolateSyncBlockMs: wakeMainSyncBlockMs,
          sqlTotal: sqlRecorder.totalQueries,
          sqlFullScansOrHijacks: sqlRecorder.fullTableScanOrHijackQueries,
          extraSummary:
              'pushReschedule=${wakePushRescheduleMs.toStringAsFixed(1)}ms, refreshWaterfall=${wakeCoordinatorRefreshMs.toStringAsFixed(1)}ms, weatherReqAttempts=${httpAdapter.weatherRequests}',
        ),
      );

      // 清理标准场景挂载与服务资源
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      await tester.runAsync(() async {
        activeSmartPush.dispose();
        await activeChatService.close();
        activeChatService.dispose();
        await DatabaseService.closeDatabase();
      });

      // ======================================================================
      // SCENARIO 4: 低端机高压场景（Low-End Device）
      // 12,000 条富文本笔记 + 10,000 条聊天消息（400 会话）+ 6 MB .migrated.bak
      // + 受限闪存 I/O 延迟预算 + 严格 16.67ms 帧预算，连续测量 5 轮输出 p50 / p95
      // ======================================================================
      debugPrint(
          '[PROGRESS] Scenario 3 complete! Starting Scenario 4 (Low-End Device)...');
      final lowDir = Directory(p.join(tempRoot.path, 'low_end'))
        ..createSync(recursive: true);
      final lowDbDir = Directory(p.join(lowDir.path, 'databases'))
        ..createSync(recursive: true);
      final lowChatDbPath = p.join(lowDir.path, 'chat.db');
      final lowMmkvPath = p.join(lowDir.path, 'mmkv.default');

      await tester.runAsync(() async {
        sqlRecorder.enabled = false;
        await _seedRealisticFixture(
          rawFactory: rawFfiFactory,
          dbDirPath: lowDbDir.path,
          chatDbPath: lowChatDbPath,
          mmkvBasePath: lowMmkvPath,
          config: const _FixtureConfig(
            noteCount: 12000,
            deletedNoteCount: 500,
            hiddenNoteCount: 120,
            sessionCount: 400,
            messageCount: 10000,
            mmkvArchiveBytes: 6 * 1024 * 1024,
          ),
        );
        await rawFfiFactory.setDatabasesPath(lowDbDir.path);
        await countingFactory.setDatabasesPath(lowDbDir.path);
      });

      // 预演一次历史会话（稳态已安装低端机环境）
      SharedPreferences.setMockInitialValues(
          _buildInitialSharedPreferencesMap());
      await tester.runAsync(() async {
        databaseFactory = countingFactory;
        AppPreferencesService().configureForTesting(
          candidateMmkvFiles: <String>[lowMmkvPath],
        );
        await AppPreferencesService().init();
        await DatabaseService.closeDatabase();
        await DatabaseService().init();
        await DatabaseService.closeDatabase();
        final warmLowChat = ChatSessionService(databasePath: lowChatDbPath);
        await warmLowChat.init();
        await warmLowChat.close();
        warmLowChat.dispose();
      });

      final lowEndSamplesMs = <double>[];
      final lowEndSyncSamplesMs = <double>[];
      final lowEndWaitSamplesMs = <double>[];
      final lowEndSqlSamples = <int>[];
      final lowEndScanSamples = <int>[];
      String activeQueryPlanDetail = '';

      for (var iter = 0; iter < 5; iter++) {
        databaseFactory = countingFactory;
        httpAdapter
          ..weatherConnectionTimeout = false
          ..hitokotoLatency = const Duration(milliseconds: 90)
          ..nominatimLatency = const Duration(milliseconds: 85)
          ..weatherLatency = const Duration(milliseconds: 95)
          ..resetCounters();
        geolocatorPlatform
          ..positionDelay = const Duration(milliseconds: 70)
          ..resetCounters();
        sqlRecorder
          ..reset()
          ..enabled = true;

        late SmartPushService iterPush;
        late ChatSessionService iterChat;
        late LocationService iterLoc;
        late WeatherService iterWeather;
        late BuildContext iterContext;
        var iterSyncBlockMs = 0.0;
        final iterTime = DateTime(2026, 5, 10, 7, 45);

        final iterSw = Stopwatch()..start();

        await tester.runAsync(() async {
          AppPreferencesService().configureForTesting(
            candidateMmkvFiles: <String>[lowMmkvPath],
          );
          await AppPreferencesService().init();
          await DatabaseService().init();
          final page = await DatabaseService().getUserQuotes(limit: 20);
          expect(page, hasLength(20));

          if (iter == 0) {
            final planRows = await DatabaseService().database.rawQuery(
                  'EXPLAIN QUERY PLAN SELECT id, date FROM quotes '
                  'WHERE (is_deleted = 0 OR is_deleted IS NULL) '
                  'ORDER BY date DESC LIMIT 20',
                );
            activeQueryPlanDetail =
                planRows.map((r) => r['detail']?.toString() ?? '').join(' | ');
          }

          iterLoc = LocationService()..currentLocaleCode = 'zh';
          iterWeather = WeatherService()
            ..cacheManagerForTesting = _InMemoryWeatherCacheManager();
          iterChat = ChatSessionService(databasePath: lowChatDbPath);
          iterPush = SmartPushService(
            databaseService: DatabaseService(),
            locationService: iterLoc,
            mmkvService: AppPreferencesService(),
            notificationsPlugin: _BenchmarkNotificationsPlugin(
              nowProvider: () => iterTime,
            ),
            isAndroidOverride: true,
            isIOSOverride: false,
            timeZoneOverride: 'Etc/GMT-8',
            canScheduleExactAlarmsOverride: () async => false,
            registerPreScheduleRenewalOverride: () async {},
            cancelPreScheduleRenewalOverride: () async {},
            nowProvider: () => iterTime,
          )..setWeatherService(iterWeather);
        });

        final syncMountSw = Stopwatch()..start();
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              Provider<bool>.value(value: true),
              ChangeNotifierProvider<DatabaseService>.value(
                value: DatabaseService(),
              ),
              ChangeNotifierProvider<SettingsService>.value(
                value: settingsService,
              ),
              ChangeNotifierProvider<NoteSearchController>.value(
                value: searchController,
              ),
              ChangeNotifierProvider<ConnectivityService>.value(
                value: connectivityService,
              ),
              ChangeNotifierProvider<AIService>.value(value: aiService),
              ChangeNotifierProvider<LocationService>.value(
                value: uiLocationService,
              ),
              ChangeNotifierProvider<WeatherService>.value(value: iterWeather),
              Provider<ExcerptIntentService>.value(value: excerptIntentService),
              ChangeNotifierProvider<SmartPushService>.value(value: iterPush),
              ChangeNotifierProvider<FeatureGuideService>.value(
                value: featureGuideService,
              ),
              ChangeNotifierProvider<ClipboardService>.value(
                value: clipboardService,
              ),
              ChangeNotifierProvider<InsightHistoryService>.value(
                value: insightHistoryService,
              ),
              ChangeNotifierProvider<ChatSessionService>.value(value: iterChat),
              ChangeNotifierProvider<UnifiedLogService>.value(
                value: unifiedLogService,
              ),
              ChangeNotifierProvider<WebDAVSyncService>.value(
                value: webdavSyncService,
              ),
            ],
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              locale: const Locale('zh'),
              home: Stack(
                children: [
                  const HomePage(),
                  Offstage(
                    child: MultiProvider(
                      providers: [
                        ChangeNotifierProvider<LocationService>.value(
                          value: iterLoc,
                        ),
                        ChangeNotifierProvider<WeatherService>.value(
                          value: iterWeather,
                        ),
                        ChangeNotifierProvider<ConnectivityService>.value(
                          value: connectivityService,
                        ),
                      ],
                      child: Builder(
                        builder: (ctx) {
                          iterContext = ctx;
                          return const SizedBox.shrink();
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        syncMountSw.stop();
        iterSyncBlockMs += syncMountSw.elapsedMicroseconds / 1000.0;

        var lowIdleSlicesMs = 0.0;
        for (var k = 0; k < 10; k++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          lowIdleSlicesMs += 25.0;
          final fSw = Stopwatch()..start();
          await tester.pump(
            k < 4 ? const Duration(milliseconds: 300) : Duration.zero,
          );
          fSw.stop();
          iterSyncBlockMs += fSw.elapsedMicroseconds / 1000.0;
        }

        await tester.runAsync(() async {
          databaseFactory = countingFactory;
          await iterChat.migrateFromMainDatabase(DatabaseService().database);
          final pushSyncCheckSw = Stopwatch()..start();
          await iterPush.initialize(recordAppOpenOnLaunch: true);
          pushSyncCheckSw.stop();

          final coordinator = HomeRefreshCoordinator(
            context: iterContext,
            isMounted: () => true,
            refreshQuote: () async {
              await NetworkService.instance.get(
                'https://v1.hitokoto.cn/?c=d',
                timeoutSeconds: 5,
              );
            },
            refreshPrompt: ({bool initialLoad = false}) async {},
          );
          await coordinator.initialize();
        });

        iterSw.stop();
        debugPrint('[PROGRESS] Scenario 4 iter ${iter + 1}/5 complete');
        // 扣除固定测试轮询片
        final iterTotalMs =
            max(0.0, iterSw.elapsedMicroseconds / 1000.0 - lowIdleSlicesMs);
        final iterWaitMs = (sqlRecorder.totalSqlElapsedMicroseconds +
                httpAdapter.totalNetworkWaitMicroseconds +
                geolocatorPlatform.totalLocationWaitMicroseconds) /
            1000.0;

        lowEndSamplesMs.add(iterTotalMs);
        lowEndSyncSamplesMs.add(iterSyncBlockMs);
        lowEndWaitSamplesMs.add(min(iterTotalMs, iterWaitMs));
        lowEndSqlSamples.add(sqlRecorder.totalQueries);
        lowEndScanSamples.add(sqlRecorder.fullTableScanOrHijackQueries);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.runAsync(() async {
          iterPush.dispose();
          await iterChat.close();
          iterChat.dispose();
          await DatabaseService.closeDatabase();
        });
      }

      final sortedTotals = List<double>.from(lowEndSamplesMs)..sort();
      final sortedSyncs = List<double>.from(lowEndSyncSamplesMs)..sort();
      final sortedWaits = List<double>.from(lowEndWaitSamplesMs)..sort();
      final lowP50 = _percentile(sortedTotals, 50);
      final lowP95 = _percentile(sortedTotals, 95);
      final lowSyncP50 = _percentile(sortedSyncs, 50);
      final lowSyncP95 = _percentile(sortedSyncs, 95);
      final lowWaitP50 = _percentile(sortedWaits, 50);

      results.add(
        _ScenarioMetrics(
          name: '4. 低端机高压 (Low-End Device)',
          totalMs: lowP50,
          pureComputeMs: max(0.0, lowP50 - lowWaitP50),
          waitAndRedundantIoMs: lowWaitP50,
          mainIsolateSyncBlockMs: lowSyncP50,
          sqlTotal: lowEndSqlSamples.first,
          sqlFullScansOrHijacks: lowEndScanSamples.first,
          extraSummary:
              'p50=${lowP50.toStringAsFixed(1)}ms, p95=${lowP95.toStringAsFixed(1)}ms, uiSyncP50=${lowSyncP50.toStringAsFixed(1)}ms, uiSyncP95=${lowSyncP95.toStringAsFixed(1)}ms, plan=[$activeQueryPlanDetail]',
        ),
      );

      // ======================================================================
      // 输出结构化四场景基准报告
      // ======================================================================
      debugPrint(
        '\n================ FOUR-SCENARIO LIFECYCLE BENCHMARK ================',
      );
      for (final m in results) {
        debugPrint(
          '[BENCH] ${m.name} | '
          'total=${m.totalMs.toStringAsFixed(2)}ms | '
          'compute=${m.pureComputeMs.toStringAsFixed(2)}ms | '
          'wait_io=${m.waitAndRedundantIoMs.toStringAsFixed(2)}ms | '
          'ui_sync=${m.mainIsolateSyncBlockMs.toStringAsFixed(2)}ms | '
          'sql=${m.sqlTotal} (scans=${m.sqlFullScansOrHijacks}) | '
          '${m.extraSummary}',
        );
      }
      debugPrint(
        '===================================================================\n',
      );

      expect(results, hasLength(4));
    },
  );
}

extension on SqlMetricsRecorder {
  int get fullTableScanOrHijacksOrZero => fullTableScanOrHijackQueries;
}
