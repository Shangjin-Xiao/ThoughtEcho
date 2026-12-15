import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/agent_memory_service.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/assistant_data_sync_service.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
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
    var omitPutEtag = false;
    var omitGetEtag = false;
    var simulateConcurrentOverwriteAfterPut = false;
    var failDirPropfindWith500 = false;
    var thoughtechoDirExists = true;
    final requestLog = <String>[];

    setUp(() async {
      remoteSyncZipBytes = null;
      remoteEtagCounter = 0;
      currentEtag = null;
      failPutWith500 = false;
      omitPutEtag = false;
      omitGetEtag = false;
      simulateConcurrentOverwriteAfterPut = false;
      failDirPropfindWith500 = false;
      thoughtechoDirExists = true;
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
            if (failDirPropfindWith500 &&
                request.headers.value('depth') == '0') {
              response.statusCode = 500;
            } else if (!thoughtechoDirExists &&
                path.contains('/thoughtecho/')) {
              response.statusCode = 404;
            } else {
              response.statusCode = 207;
              response.write(
                '<d:multistatus xmlns:d="DAV:"><d:response>'
                '<d:href>$path</d:href>'
                '<d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>'
                '<d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
                '</d:response></d:multistatus>',
              );
            }
          } else if (method == 'MKCOL') {
            if (path.contains('/thoughtecho/')) {
              thoughtechoDirExists = true;
            }
            response.statusCode = 201;
          } else {
            response.statusCode = 200;
          }
          await response.close();
          return;
        }

        if (path.endsWith('thoughtecho_sync.zip')) {
          if (method == 'PROPFIND') {
            if (!thoughtechoDirExists || remoteSyncZipBytes == null) {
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
            if (!thoughtechoDirExists || remoteSyncZipBytes == null) {
              response.statusCode = 404;
            } else {
              response.statusCode = 200;
              if (!omitGetEtag && currentEtag != null) {
                response.headers.set('etag', currentEtag!);
              }
              response.headers.contentLength = remoteSyncZipBytes!.length;
              response.add(remoteSyncZipBytes!);
            }
          } else if (method == 'PUT') {
            final body = await request.fold<List<int>>(
              <int>[],
              (acc, chunk) => acc..addAll(chunk),
            );
            if (!thoughtechoDirExists) {
              response.statusCode = 409;
              response.write('Conflict: parent collection missing');
            } else if (failPutWith500) {
              response.statusCode = 500;
              response.write('Internal Server Error');
            } else {
              remoteSyncZipBytes = body;
              remoteEtagCounter++;
              currentEtag = '"etag-rev-$remoteEtagCounter"';
              response.statusCode = 204;
              if (!omitPutEtag) {
                response.headers.set('etag', currentEtag!);
              }
              if (simulateConcurrentOverwriteAfterPut) {
                // 模拟另一台设备在 PUT 完成与客户端二次校验之间覆盖了远端主包
                remoteSyncZipBytes = <int>[...body, 0x20];
                remoteEtagCounter++;
                currentEtag = '"etag-other-device-$remoteEtagCounter"';
              }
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

    test('PUT 缺失 ETag 时校验远端内容一致才缓存 ETag，遭并发覆盖时清空缓存不误存他端 ETag (#3)', () async {
      final service = WebDAVSyncService.forTesting(isolateSyncState: true);
      service.dioFactoryForTesting = createLoopbackDio;
      service.passwordProviderForTesting = () async => 'test-pass';
      service.cellularCheckForTesting = () async => false;
      service.databaseProviderForTesting = () async => db;
      addTearDown(service.dispose);

      await service.saveSettings(
        enabled: true,
        provider: 'custom',
        url: baseUrl,
        username: 'etag-verify-user',
        password: 'test-pass',
        syncOnLaunch: false,
        syncOnChange: false,
        syncOnCellular: false,
        syncNotesOnlyOnCellular: false,
      );

      // 场景 A：PUT 不返回 ETag，但远端内容与本地刚上传的 ZIP 完全一致 -> 验证通过并缓存 ETag
      omitPutEtag = true;
      simulateConcurrentOverwriteAfterPut = false;
      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);
      expect(service.lastRemoteEtagForTesting, equals('"etag-rev-1"'));

      // 场景 B：PUT 不返回 ETag 且另一台设备并发覆盖了远端主包 -> 拒绝缓存他端 ETag，清空 _lastRemoteEtag
      await db.insert('quotes', {
        'id': 'perf-q-race',
        'content': '并发覆盖测试笔记',
        'date': '2026-06-04T10:00:00.000Z',
        'last_modified': '2026-06-04T10:00:00.000Z',
        'is_deleted': 0,
      });
      service.markLocalDomainDirty(WebDAVSyncDomain.notes);
      simulateConcurrentOverwriteAfterPut = true;
      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);
      expect(
        service.lastRemoteEtagForTesting,
        isNull,
        reason: '远端内容已被其他设备替换，不得误将他端 ETag 缓存为本次上传结果',
      );
    });

    test('目录探测失败不写入已验证缓存；目录被远端删除后上传遇 409 自动重建目录并重试成功 (#6)', () async {
      final service = WebDAVSyncService.forTesting(isolateSyncState: true);
      service.dioFactoryForTesting = createLoopbackDio;
      service.passwordProviderForTesting = () async => 'test-pass';
      service.cellularCheckForTesting = () async => false;
      service.databaseProviderForTesting = () async => db;
      addTearDown(service.dispose);

      await service.saveSettings(
        enabled: true,
        provider: 'custom',
        url: baseUrl,
        username: 'dir-recover-user',
        password: 'test-pass',
        syncOnLaunch: false,
        syncOnChange: false,
        syncOnCellular: false,
        syncNotesOnlyOnCellular: false,
      );

      // 1) 目录检查返回 500 时不得写入 _verifiedDirsScope 缓存
      failDirPropfindWith500 = true;
      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);
      expect(service.verifiedDirsScopeForTesting, isEmpty);

      // 2) 目录恢复正常，建立 _verifiedDirsScope 缓存
      failDirPropfindWith500 = false;
      service.markLocalDomainDirty(WebDAVSyncDomain.notes);
      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.success);
      expect(service.verifiedDirsScopeForTesting, isNotEmpty);

      // 3) 服务端删除 thoughtecho/ 目录后，在仅笔记同步（跳过媒体探测）下直接 PUT -> 首次 PUT 409 -> 清缓存、MKCOL 重建并重试 PUT 成功
      await service.saveSettings(
        enabled: true,
        provider: 'custom',
        url: baseUrl,
        username: 'dir-recover-user',
        password: 'test-pass',
        syncOnLaunch: false,
        syncOnChange: false,
        syncOnCellular: false,
        syncNotesOnlyOnCellular: true,
      );
      service.cellularCheckForTesting = () async => true;
      thoughtechoDirExists = false;
      remoteSyncZipBytes = null;
      currentEtag = null;
      requestLog.clear();
      await db.insert('quotes', {
        'id': 'perf-q-dir-recover',
        'content': '目录重建恢复笔记',
        'date': '2026-06-05T10:00:00.000Z',
        'last_modified': '2026-06-05T10:00:00.000Z',
        'is_deleted': 0,
      });
      service.markLocalDomainDirty(WebDAVSyncDomain.notes);

      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);
      expect(
        requestLog.where((e) => e.startsWith('MKCOL /dav/thoughtecho/')),
        isNotEmpty,
        reason: '409 检测到父目录缺失后应自动执行 MKCOL 重建目录',
      );
      expect(
        requestLog.where(
            (e) => e.startsWith('PUT /dav/thoughtecho/thoughtecho_sync.zip')),
        hasLength(2),
        reason: '首次 PUT 返回 409 后应在重建目录后立即重试 PUT',
      );
      expect(thoughtechoDirExists, isTrue);
    });

    test('上传本地记忆后更新 _remoteHasAgentMemory；随后关闭记忆仅改笔记仍下载并保留远端 agent_memory (#4)',
        () async {
      final tempSubDir = await Directory.systemTemp.createTemp('webdav_mem_');
      addTearDown(() async {
        if (await tempSubDir.exists()) {
          await tempSubDir.delete(recursive: true);
        }
      });

      final prefs = await SharedPreferences.getInstance();
      final settingsService = SettingsService(prefs);
      await settingsService.setAgentMemoryEnabled(true);

      final chatService = ChatSessionService(
        databasePath: p.join(tempSubDir.path, 'chat.db'),
      );
      await chatService.init();
      addTearDown(() async {
        await chatService.close();
        chatService.dispose();
      });

      final memoryService = AgentMemoryService(
        settingsService: settingsService,
        databasePath: p.join(tempSubDir.path, 'agent_memory.db'),
      );
      addTearDown(memoryService.dispose);

      await memoryService.addFact(content: '喜欢手冲浅烘咖啡');

      final assistantSync = AssistantDataSyncService(
        chatSessionService: chatService,
        agentMemoryService: memoryService,
        settingsService: settingsService,
        databaseService: DatabaseService(),
      );

      final service = WebDAVSyncService.forTesting(isolateSyncState: true);
      service.dioFactoryForTesting = createLoopbackDio;
      service.passwordProviderForTesting = () async => 'test-pass';
      service.cellularCheckForTesting = () async => false;
      service.databaseProviderForTesting = () async => db;
      service.attachAssistantDataSync(assistantSync);
      addTearDown(service.dispose);

      await service.saveSettings(
        enabled: true,
        provider: 'custom',
        url: baseUrl,
        username: 'mem-preserve-user',
        password: 'test-pass',
        syncOnLaunch: false,
        syncOnChange: false,
        syncOnCellular: false,
        syncNotesOnlyOnCellular: false,
      );

      // 第 1 轮：云端为空，上传本地笔记与记忆 -> _remoteHasAgentMemory 应变为 true
      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);
      expect(service.remoteHasAgentMemoryForTesting, isTrue);

      // 关闭本地记忆，仅新增一条笔记 -> 不得跳过下载远端，上传后的新主包必须仍保留远端 agent_memory
      await settingsService.setAgentMemoryEnabled(false);
      await db.insert('quotes', {
        'id': 'perf-q-after-mem-off',
        'content': '关闭记忆后新增的笔记',
        'date': '2026-06-06T10:00:00.000Z',
        'last_modified': '2026-06-06T10:00:00.000Z',
        'is_deleted': 0,
      });
      service.markLocalDomainDirty(WebDAVSyncDomain.notes);
      requestLog.clear();

      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);
      expect(
        requestLog.where(
            (e) => e.startsWith('GET /dav/thoughtecho/thoughtecho_sync.zip')),
        isNotEmpty,
        reason: '远端存在 agent_memory 且本地已关闭记忆时，必须下载远端以透传保留 agent_memory',
      );

      final archive = ZipDecoder().decodeBytes(remoteSyncZipBytes!);
      final dataEntry = archive.findFile('backup_data.json')!;
      final uploadedJson =
          jsonDecode(utf8.decode(dataEntry.content as List<int>))
              as Map<String, dynamic>;
      expect(uploadedJson['agent_memory'], isNotNull);
      expect(
        jsonEncode(uploadedJson['agent_memory']),
        contains('喜欢手冲浅烘咖啡'),
      );
    });

    test('记忆开启时上传失败产生暂存 ZIP，关闭记忆后立即清除暂存包且续传绝不上传私密记忆 (#5)', () async {
      final tempSubDir = await Directory.systemTemp.createTemp('webdav_sec_');
      addTearDown(() async {
        if (await tempSubDir.exists()) {
          await tempSubDir.delete(recursive: true);
        }
      });

      final prefs = await SharedPreferences.getInstance();
      final settingsService = SettingsService(prefs);
      await settingsService.setAgentMemoryEnabled(true);

      final chatService = ChatSessionService(
        databasePath: p.join(tempSubDir.path, 'chat.db'),
      );
      await chatService.init();
      addTearDown(() async {
        await chatService.close();
        chatService.dispose();
      });

      final memoryService = AgentMemoryService(
        settingsService: settingsService,
        databasePath: p.join(tempSubDir.path, 'agent_memory.db'),
      );
      addTearDown(memoryService.dispose);

      await memoryService.addFact(content: '绝密个人记忆内容');

      final assistantSync = AssistantDataSyncService(
        chatSessionService: chatService,
        agentMemoryService: memoryService,
        settingsService: settingsService,
        databaseService: DatabaseService(),
      );

      var lifecycle = AppLifecycleState.paused;
      final service = WebDAVSyncService.forTesting(isolateSyncState: true);
      service.dioFactoryForTesting = createLoopbackDio;
      service.passwordProviderForTesting = () async => 'test-pass';
      service.cellularCheckForTesting = () async => false;
      service.databaseProviderForTesting = () async => db;
      service.debugLifecycleStateProvider = () => lifecycle;
      service.attachAssistantDataSync(assistantSync);
      addTearDown(service.dispose);

      await service.saveSettings(
        enabled: true,
        provider: 'custom',
        url: baseUrl,
        username: 'staged-mem-sec-user',
        password: 'test-pass',
        syncOnLaunch: false,
        syncOnChange: false,
        syncOnCellular: false,
        syncNotesOnlyOnCellular: false,
      );

      // 1) 开启记忆下上传失败，生成含私密记忆的暂存 ZIP
      failPutWith500 = true;
      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.failed);

      final stagedZip = File(
        p.join(supportDir.path, 'thoughtecho_webdav_staged', 'staged_sync.zip'),
      );
      expect(await stagedZip.exists(), isTrue);

      // 2) 用户关闭记忆 -> 应立即触发策略变更清理暂存 ZIP
      await settingsService.setAgentMemoryEnabled(false);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await stagedZip.exists(), isFalse);

      // 3) 恢复服务端与前台重新同步 -> 上传的新包不得包含私密记忆
      failPutWith500 = false;
      lifecycle = AppLifecycleState.resumed;
      await service.onAppResumed();
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);

      final archive = ZipDecoder().decodeBytes(remoteSyncZipBytes!);
      final dataEntry = archive.findFile('backup_data.json')!;
      final uploadedJson =
          jsonDecode(utf8.decode(dataEntry.content as List<int>))
              as Map<String, dynamic>;
      expect(uploadedJson['agent_memory'], isNull);
    });

    test('非 WebDAV 合并对话/记忆标记脏域；覆盖恢复对话清空已合并分片摘要与 ETag 基线 (#1 & #2)', () async {
      final tempSubDir = await Directory.systemTemp.createTemp('webdav_rst_');
      addTearDown(() async {
        if (await tempSubDir.exists()) {
          await tempSubDir.delete(recursive: true);
        }
      });

      final prefs = await SharedPreferences.getInstance();
      final settingsService = SettingsService(prefs);
      await settingsService.setAgentMemoryEnabled(true);

      final chatService = ChatSessionService(
        databasePath: p.join(tempSubDir.path, 'chat.db'),
      );
      await chatService.init();
      addTearDown(() async {
        await chatService.close();
        chatService.dispose();
      });

      final memoryService = AgentMemoryService(
        settingsService: settingsService,
        databasePath: p.join(tempSubDir.path, 'agent_memory.db'),
      );
      addTearDown(memoryService.dispose);

      final assistantSync = AssistantDataSyncService(
        chatSessionService: chatService,
        agentMemoryService: memoryService,
        settingsService: settingsService,
        databaseService: DatabaseService(),
      );

      final service = WebDAVSyncService.forTesting(isolateSyncState: true);
      service.dioFactoryForTesting = createLoopbackDio;
      service.passwordProviderForTesting = () async => 'test-pass';
      service.cellularCheckForTesting = () async => false;
      service.databaseProviderForTesting = () async => db;
      service.attachAssistantDataSync(assistantSync);
      addTearDown(service.dispose);

      await service.saveSettings(
        enabled: true,
        provider: 'custom',
        url: baseUrl,
        username: 'restore-chat-user',
        password: 'test-pass',
        syncOnLaunch: false,
        syncOnChange: false,
        syncOnCellular: false,
        syncNotesOnlyOnCellular: false,
      );

      // 建立干净基线
      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.success);
      expect(service.dirtyChatForTesting, isFalse);
      expect(service.lastRemoteEtagForTesting, equals('"etag-rev-1"'));

      // 1) 非 WebDAV mergeSections（例如 LocalSend 导入）应标记 chat 脏域
      await assistantSync.mergeSections({
        'chat': {
          'schema_version': 5,
          'sessions': [
            {
              'id': 'localsend-session-1',
              'title': '来自局域网导入的对话',
              'created_at': '2026-06-07T10:00:00.000Z',
              'updated_at': '2026-06-07T10:00:00.000Z',
              'is_deleted': 0,
            },
          ],
          'messages': <Map<String, dynamic>>[],
        },
      });
      expect(service.dirtyChatForTesting, isTrue);

      // 同步清除脏标记
      await service.triggerSync(isBackground: true);
      expect(service.syncStatus, WebDAVSyncStatus.success);
      expect(service.dirtyChatForTesting, isFalse);
      expect(service.lastRemoteEtagForTesting, equals('"etag-rev-2"'));

      // 2) 覆盖恢复对话（例如备份恢复旧副本）应清空已合并分片摘要与 _lastRemoteEtag，并标记 chat 脏
      await assistantSync.restoreSections({
        'chat': {
          'schema_version': 5,
          'sessions': [
            {
              'id': 'old-backup-session',
              'title': '旧备份恢复的对话',
              'created_at': '2026-05-01T10:00:00.000Z',
              'updated_at': '2026-05-01T10:00:00.000Z',
              'is_deleted': 0,
            },
          ],
          'messages': <Map<String, dynamic>>[],
        },
      });
      expect(service.dirtyChatForTesting, isTrue);
      expect(service.lastRemoteEtagForTesting, isNull);
      expect(service.mergedChatShardDigestsForTesting, isEmpty);
    });
  });
}
