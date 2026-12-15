import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/webdav_sync_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const connectivityChannel =
      MethodChannel('dev.fluttercommunity.plus/connectivity');

  late Directory sandboxDir;
  late Directory docsDir;
  late Directory supportDir;
  final secureStore = <String, String>{};
  HttpOverrides? previousHttpOverrides;

  setUpAll(() async {
    previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    sandboxDir = await Directory.systemTemp.createTemp('webdav_perf_opt_');
    docsDir = Directory(p.join(sandboxDir.path, 'docs'))..createSync();
    supportDir = Directory(p.join(sandboxDir.path, 'support'))..createSync();

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      switch (call.method) {
        case 'getApplicationDocumentsDirectory':
          return docsDir.path;
        case 'getApplicationSupportDirectory':
          return supportDir.path;
        case 'getTemporaryDirectory':
          return sandboxDir.path;
        default:
          return sandboxDir.path;
      }
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async {
      final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
      final key = args['key'] as String?;
      switch (call.method) {
        case 'write':
          if (key != null) {
            secureStore[key] = args['value']?.toString() ?? '';
          }
          return null;
        case 'read':
          return key != null ? secureStore[key] : null;
        case 'delete':
          if (key != null) secureStore.remove(key);
          return null;
        default:
          return null;
      }
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(connectivityChannel, (call) async {
      if (call.method == 'check') return ['wifi'];
      return null;
    });

    SharedPreferences.setMockInitialValues(<String, Object>{});
    await AppPreferencesService().init();
  });

  tearDownAll(() async {
    HttpOverrides.global = previousHttpOverrides;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(connectivityChannel, null);
    if (await sandboxDir.exists()) {
      await sandboxDir.delete(recursive: true);
    }
  });

  group('WebDAV ETag 短路、本地脏跳过下载、后台挂起与前台断点续传', () {
    late HttpServer server;
    late Database db;
    late String baseUrl;
    List<int>? remoteSyncZipBytes;
    var remoteEtagCounter = 0;
    String? currentEtag;
    var failPutWith500 = false;
    final requestLog = <String>[];

    setUp(() async {
      remoteSyncZipBytes = null;
      remoteEtagCounter = 0;
      currentEtag = null;
      failPutWith500 = false;
      requestLog.clear();

      // 清理暂存目录
      final stagedDir =
          Directory(p.join(supportDir.path, 'thoughtecho_webdav_staged'));
      if (await stagedDir.exists()) {
        await stagedDir.delete(recursive: true);
      }

      db = await databaseFactory.openDatabase(inMemoryDatabasePath);
      await DatabaseSchemaManager().createTables(db);
      await db.insert('quotes', {
        'id': 'perf-q-1',
        'content': '初始同步测试笔记',
        'date': '2026-06-01T10:00:00.000Z',
        'last_modified': '2026-06-01T10:00:00.000Z',
        'is_deleted': 0,
      });
      DatabaseService.setTestDatabase(db);

      // 使用普通 HTTP 监听并在测试中通过 dioFactoryForTesting 改写 URL
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'https://127.0.0.1:${server.port}/dav/';
      server.listen((request) async {
        final path = request.uri.path;
        final method = request.method;
        requestLog.add('$method $path');
        final response = request.response;

        if (path.endsWith('/')) {
          if (method == 'PROPFIND') {
            response.statusCode = 207;
            response.write(
              '<d:multistatus xmlns:d="DAV:"><d:response>'
              '<d:href>$path</d:href>'
              '<d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>'
              '<d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
              '</d:response></d:multistatus>',
            );
          } else if (method == 'MKCOL') {
            response.statusCode = 201;
          } else {
            response.statusCode = 200;
          }
          await response.close();
          return;
        }

        if (path.endsWith('thoughtecho_sync.zip')) {
          if (method == 'PROPFIND') {
            if (remoteSyncZipBytes == null) {
              response.statusCode = 404;
            } else {
              response.statusCode = 207;
              response.write(
                '<d:multistatus xmlns:d="DAV:"><d:response>'
                '<d:href>$path</d:href>'
                '<d:propstat><d:prop>'
                '<d:getetag>$currentEtag</d:getetag>'
                '<d:getcontentlength>${remoteSyncZipBytes!.length}</d:getcontentlength>'
                '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
                '</d:response></d:multistatus>',
              );
            }
          } else if (method == 'GET') {
            if (remoteSyncZipBytes == null) {
              response.statusCode = 404;
            } else {
              response.statusCode = 200;
              response.headers.set('etag', currentEtag ?? '');
              response.add(remoteSyncZipBytes!);
            }
          } else if (method == 'PUT') {
            final body = await request.fold<List<int>>(
              <int>[],
              (acc, chunk) => acc..addAll(chunk),
            );
            if (failPutWith500) {
              response.statusCode = 500;
              response.write('Internal Server Error');
            } else {
              remoteSyncZipBytes = body;
              remoteEtagCounter++;
              currentEtag = '"etag-rev-$remoteEtagCounter"';
              response.statusCode = 204;
              response.headers.set('etag', currentEtag!);
            }
          }
          await response.close();
          return;
        }

        response.statusCode = 404;
        await response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
      await db.close();
    });

    Dio createLoopbackDio() {
      final dio = Dio();
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            final rewritten = options.path.replaceFirst('https://', 'http://');
            handler.next(options.copyWith(path: rewritten));
          },
        ),
      );
      return dio;
    }

    test('冷启动持久化 ETag 零流量短路 + 本地仅笔记脏跳过远端下载', () async {
      final service1 = WebDAVSyncService.forTesting(isolateSyncState: false);
      service1.dioFactoryForTesting = createLoopbackDio;
      service1.passwordProviderForTesting = () async => 'test-pass';
      service1.cellularCheckForTesting = () async => false;
      service1.databaseProviderForTesting = () async => db;
      addTearDown(service1.dispose);

      await service1.saveSettings(
        enabled: true,
        provider: 'custom',
        url: baseUrl,
        username: 'perf-user',
        password: 'test-pass',
        syncOnLaunch: true,
        syncOnChange: true,
        syncOnCellular: false,
        syncNotesOnlyOnCellular: false,
      );

      // 第 1 轮同步：建立目录缓存 + 上传初始快照 + 持久化 ETag
      await service1.triggerSync(isBackground: true);
      expect(service1.syncStatus, WebDAVSyncStatus.success,
          reason: service1.lastSyncError);
      expect(service1.lastRemoteEtagForTesting, equals('"etag-rev-1"'));

      // 模拟冷启动：重新构造实例从 AppPreferencesService 恢复 ETag 与目录缓存
      requestLog.clear();
      final service2 = WebDAVSyncService.forTesting(isolateSyncState: false);
      service2.dioFactoryForTesting = createLoopbackDio;
      service2.passwordProviderForTesting = () async => 'test-pass';
      service2.cellularCheckForTesting = () async => false;
      service2.databaseProviderForTesting = () async => db;
      addTearDown(service2.dispose);

      await service2.triggerSync(isBackground: true);
      expect(service2.syncStatus, WebDAVSyncStatus.success);
      // 仅发送 1 次主包 PROPFIND：0 目录 PROPFIND、0 GET、0 PUT
      expect(requestLog,
          equals(['PROPFIND /dav/thoughtecho/thoughtecho_sync.zip']));

      // 仅本地笔记变更：跳过下载远端主包（0 GET），直接导出并上传
      requestLog.clear();
      await db.insert('quotes', {
        'id': 'perf-q-2',
        'content': '本地新增笔记',
        'date': '2026-06-02T10:00:00.000Z',
        'last_modified': '2026-06-02T10:00:00.000Z',
        'is_deleted': 0,
      });
      service2.markLocalDomainDirty(WebDAVSyncDomain.notes);

      await service2.triggerSync(isBackground: true);
      expect(service2.syncStatus, WebDAVSyncStatus.success);
      expect(
        requestLog.where(
            (e) => e.startsWith('GET /dav/thoughtecho/thoughtecho_sync.zip')),
        isEmpty,
        reason: '远端 ETag 未变化且仅本地脏时，不应重复下载远端 thoughtecho_sync.zip',
      );
      expect(
        requestLog.where(
            (e) => e.startsWith('PUT /dav/thoughtecho/thoughtecho_sync.zip')),
        hasLength(1),
      );
      expect(service2.lastRemoteEtagForTesting, equals('"etag-rev-2"'));
    });

    test('后台上传遇 HTTP 500 保留暂存 ZIP 且挂起重试，回到前台校验 ETag 后直接断点续传（0 GET）', () async {
      var lifecycle = AppLifecycleState.resumed;
      final service = WebDAVSyncService.forTesting(isolateSyncState: true);
      service.dioFactoryForTesting = createLoopbackDio;
      service.passwordProviderForTesting = () async => 'test-pass';
      service.cellularCheckForTesting = () async => false;
      service.databaseProviderForTesting = () async => db;
      service.debugLifecycleStateProvider = () => lifecycle;
      addTearDown(service.dispose);

      await service.saveSettings(
        enabled: true,
        provider: 'custom',
        url: baseUrl,
        username: 'staged-user',
        password: 'test-pass',
        syncOnLaunch: false,
        syncOnChange: false,
        syncOnCellular: false,
        syncNotesOnlyOnCellular: false,
      );

      // 建立初始基线
      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.success);

      // 切到后台，本地写入新笔记并令服务端 PUT 返回 500
      lifecycle = AppLifecycleState.paused;
      await db.insert('quotes', {
        'id': 'perf-q-staged',
        'content': '待断点续传笔记',
        'date': '2026-06-03T10:00:00.000Z',
        'last_modified': '2026-06-03T10:00:00.000Z',
        'is_deleted': 0,
      });
      service.markLocalDomainDirty(WebDAVSyncDomain.notes);
      failPutWith500 = true;

      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.failed);
      expect(service.hasDeferredForegroundRetryForTesting, isTrue);

      final stagedZip = File(
        p.join(supportDir.path, 'thoughtecho_webdav_staged', 'staged_sync.zip'),
      );
      expect(await stagedZip.exists(), isTrue);

      // 回到前台并恢复服务端，触发 onAppResumed：直接从暂存包续传，0 次 GET
      requestLog.clear();
      failPutWith500 = false;
      lifecycle = AppLifecycleState.resumed;

      await service.onAppResumed();
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);
      expect(service.hasDeferredForegroundRetryForTesting, isFalse);
      expect(
        requestLog.where((e) => e.startsWith('GET ')),
        isEmpty,
        reason: '前台断点续传在 ETag 一致时不得重新下载远端主包',
      );
      expect(
        requestLog.where(
            (e) => e.startsWith('PUT /dav/thoughtecho/thoughtecho_sync.zip')),
        hasLength(1),
      );
      expect(await stagedZip.exists(), isFalse);
    });
  });
}
