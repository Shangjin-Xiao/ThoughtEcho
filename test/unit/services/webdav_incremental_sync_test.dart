import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppLifecycleState;

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/webdav_sync_manifest.dart';
import 'package:thoughtecho/services/webdav_sync_service.dart';

import '../../test_harness.dart';

class _LoopbackHttpOverrides extends HttpOverrides {
  _LoopbackHttpOverrides(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return _RewritingHttpClient(super.createHttpClient(context), port);
  }
}

class _RewritingHttpClient implements HttpClient {
  _RewritingHttpClient(this._inner, this._port);
  final HttpClient _inner;
  final int _port;

  Uri _rewrite(Uri uri) => uri.replace(
        scheme: 'http',
        host: InternetAddress.loopbackIPv4.address,
        port: _port,
      );

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _inner.openUrl(method, _rewrite(url));

  @override
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) =>
      _inner.open(method, InternetAddress.loopbackIPv4.address, _port, path);

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;
  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;
  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InMemoryWebDAVServer {
  late final HttpServer _server;
  final Map<String, List<int>> files = <String, List<int>>{};
  final Map<String, String> etags = <String, String>{};
  final List<({String method, String path})> requests =
      <({String method, String path})>[];
  int _rev = 0;

  /// 若非空，下一次匹配条件的 PUT 将返回该状态码（并自动清零）
  int? failNextPutStatus;
  bool Function(String path)? failNextPutPredicate;

  /// 若非空，在返回 412 时触发回调（模拟另一台设备并发写入）
  void Function()? onBefore412;

  int get port => _server.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handleRequest);
  }

  Future<void> close() => _server.close(force: true);

  void clearRequestLog() => requests.clear();

  void putFile(String relPath, List<int> bytes, {String? etag}) {
    final norm = _normalizePath(relPath);
    files[norm] = bytes;
    etags[norm] = etag ?? '"rev-${++_rev}"';
  }

  String _normalizePath(String path) {
    final idx = path.indexOf('/dav/thoughtecho/');
    if (idx >= 0) {
      return path.substring(idx + '/dav/thoughtecho/'.length);
    }
    return path.startsWith('/') ? path.substring(1) : path;
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final body = await request.fold<List<int>>([], (a, b) => a..addAll(b));
    final relPath = _normalizePath(request.uri.path);
    requests.add((method: request.method, path: relPath));
    final response = request.response;

    if (request.method == 'MKCOL') {
      response.statusCode = 201;
      await response.close();
      return;
    }

    // 目录探测（无扩展名或以 / 结尾）
    if (request.method == 'PROPFIND' &&
        (relPath.isEmpty ||
            relPath.endsWith('/') ||
            relPath == 'baselines' ||
            relPath == 'deltas' ||
            relPath == 'media')) {
      response.statusCode = 207;
      response.write(
        '<d:multistatus xmlns:d="DAV:"><d:response>'
        '<d:href>${request.uri.path}</d:href>'
        '<d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>'
        '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
        '</d:response></d:multistatus>',
      );
      await response.close();
      return;
    }

    switch (request.method) {
      case 'PROPFIND':
        final data = files[relPath];
        if (data == null) {
          response.statusCode = 404;
        } else {
          response.statusCode = 207;
          response.write('''
<d:multistatus xmlns:d="DAV:"><d:response>
<d:href>${request.uri.path}</d:href>
<d:propstat><d:prop><d:getetag>${etags[relPath]}</d:getetag>
<d:getcontentlength>${data.length}</d:getcontentlength>
</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
</d:response></d:multistatus>''');
        }
        break;
      case 'GET':
        final data = files[relPath];
        if (data == null) {
          response.statusCode = 404;
        } else {
          response.headers.set('etag', etags[relPath] ?? '"rev-0"');
          response.add(data);
        }
        break;
      case 'PUT':
        if (failNextPutStatus != null &&
            (failNextPutPredicate == null || failNextPutPredicate!(relPath))) {
          final code = failNextPutStatus!;
          failNextPutStatus = null;
          failNextPutPredicate = null;
          if (code == 412 && onBefore412 != null) {
            onBefore412!();
            onBefore412 = null;
          }
          response.statusCode = code;
          await response.close();
          return;
        }
        final ifMatch = request.headers.value('if-match');
        final currentEtag = etags[relPath];
        if (ifMatch != null &&
            currentEtag != null &&
            ifMatch != currentEtag &&
            ifMatch != '*') {
          response.statusCode = 412;
          await response.close();
          return;
        }
        putFile(relPath, body);
        response.headers.set('etag', etags[relPath]!);
        response.statusCode = 204;
        break;
      case 'DELETE':
        files.remove(relPath);
        etags.remove(relPath);
        response.statusCode = 204;
        break;
      default:
        response.statusCode = 405;
    }
    await response.close();
  }
}

List<int> _encodeSingleJsonZip(Map<String, dynamic> payload) {
  final jsonBytes = utf8.encode(jsonEncode(payload));
  return ZipEncoder().encode(
    Archive()
      ..addFile(ArchiveFile('backup_data.json', jsonBytes.length, jsonBytes)),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _InMemoryWebDAVServer mockServer;
  late Database db;
  late WebDAVSyncService service;

  setUp(() async {
    await TestHarness.initialize();
    final appPrefs = AppPreferencesService();
    await appPrefs.init();
    await appPrefs.clear();

    db = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await DatabaseSchemaManager().createTables(db);
    DatabaseService.setTestDatabase(db);
    await DatabaseService().init();

    const connectivityChannel =
        MethodChannel('dev.fluttercommunity.plus/connectivity');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(connectivityChannel, (_) async => ['wifi']);

    mockServer = _InMemoryWebDAVServer();
    await mockServer.start();

    service = WebDAVSyncService.forTesting();
    WebDAVSyncService.debugLifecycleStateProvider =
        () => AppLifecycleState.resumed;
    await service.saveSettings(
      enabled: true,
      provider: 'custom',
      url: 'https://webdav.example.invalid/dav/',
      username: 'test-user',
      password: 'synthetic-password',
      syncOnLaunch: false,
      syncOnChange: false,
      syncOnCellular: true,
      syncNotesOnlyOnCellular: true,
    );
  });

  tearDown(() async {
    service.dispose();
    WebDAVSyncService.debugLifecycleStateProvider = null;
    DatabaseService.clearTestDatabase();
    await db.close();
    await mockServer.close();
    const connectivityChannel =
        MethodChannel('dev.fluttercommunity.plus/connectivity');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(connectivityChannel, null);
  });

  Future<void> runSync() => HttpOverrides.runWithHttpOverrides(
        () => service.triggerSync(),
        _LoopbackHttpOverrides(mockServer.port),
      );

  group('Stage C WebDAV 增量清单、分片基线与前台自愈测试', () {
    test('零变更二次同步走零流量短路（仅 1 次 manifest PROPFIND，0 GET、0 PUT）', () async {
      await db.insert('quotes', {
        'id': 'q-init',
        'content': 'Initial note',
        'date': '2026-01-01T00:00:00Z',
        'last_modified': '2026-01-01T00:00:00Z',
        'is_deleted': 0,
      });

      // 首次同步建立基线和清单
      await runSync();
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);
      expect(mockServer.files.containsKey('sync_manifest.json'), isTrue);

      // 第二次同步：本地与云端均无变更 -> 零流量短路
      mockServer.clearRequestLog();
      await runSync();
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);

      final gets = mockServer.requests.where((r) => r.method == 'GET').toList();
      final puts = mockServer.requests.where((r) => r.method == 'PUT').toList();
      final manifestPropfinds = mockServer.requests
          .where(
              (r) => r.method == 'PROPFIND' && r.path == 'sync_manifest.json')
          .toList();
      expect(gets, isEmpty);
      expect(puts, isEmpty);
      expect(manifestPropfinds.length, 1);
    });

    test('修改 1 条笔记仅上传轻量级增量 delta ZIP（< 10 KiB），不重传全量基线', () async {
      for (var i = 0; i < 20; i++) {
        await db.insert('quotes', {
          'id': 'q-$i',
          'content': 'Baseline note $i',
          'date': '2026-01-01T00:00:00Z',
          'last_modified': '2026-01-01T00:00:00Z',
          'is_deleted': 0,
        });
      }
      await runSync();
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);

      // 仅修改 1 条笔记
      await db.update(
        'quotes',
        {
          'content': 'Edited single note',
          'last_modified': '2026-01-05T00:00:00Z',
        },
        where: 'id = ?',
        whereArgs: ['q-0'],
      );

      mockServer.clearRequestLog();
      await runSync();
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);

      final baselinePuts = mockServer.requests
          .where((r) => r.method == 'PUT' && r.path.startsWith('baselines/'))
          .toList();
      final deltaPuts = mockServer.requests
          .where((r) => r.method == 'PUT' && r.path.startsWith('deltas/'))
          .toList();
      expect(baselinePuts, isEmpty);
      expect(deltaPuts.length, 1);

      final deltaBytes = mockServer.files[deltaPuts.single.path]!;
      expect(deltaBytes.length, lessThan(10 * 1024));
    });

    test('拉取总未压缩 JSON 超过 32 MiB 的多分片基线（每片 <= 8 MiB），零超限报错并完整合入', () async {
      // 构造 5 个 notes 分片，每片未压缩约 7 MiB，总未压缩约 35 MiB（突破单包 32 MiB 限制）
      final shardRefs = <WebDAVBaselineShardRef>[];
      final largePad = 'A' * 700 * 1024; // 700 KiB 单条内容，压缩率极高
      for (var s = 0; s < 5; s++) {
        final quotes = <Map<String, dynamic>>[];
        for (var i = 0; i < 10; i++) {
          quotes.add({
            'id': 'big-s$s-q$i',
            'content': 'Shard $s Note $i $largePad',
            'date': '2026-01-01T00:00:00Z',
            'last_modified': '2026-01-02T00:00:00Z',
            'is_deleted': 0,
          });
        }
        final payload = <String, dynamic>{
          'categories': <Map<String, dynamic>>[],
          'quotes': quotes,
        };
        final jsonBytes = utf8.encode(jsonEncode(payload));
        expect(jsonBytes.length, greaterThan(6 * 1024 * 1024));
        expect(jsonBytes.length, lessThan(8 * 1024 * 1024));

        final zipBytes = ZipEncoder().encode(
          Archive()
            ..addFile(
              ArchiveFile('backup_data.json', jsonBytes.length, jsonBytes),
            ),
        );
        final digest = sha256.convert(zipBytes).toString();
        final fileName = 'notes_shard_$digest.zip';
        mockServer.putFile('baselines/$fileName', zipBytes);
        shardRefs.add(
          WebDAVBaselineShardRef(
            domain: 'notes',
            file: fileName,
            sha256: digest,
            compressedBytes: zipBytes.length,
            uncompressedBytes: jsonBytes.length,
            itemCount: quotes.length,
            shardIndex: s,
          ),
        );
      }

      final totalUncompressed =
          shardRefs.fold<int>(0, (sum, r) => sum + r.uncompressedBytes);
      expect(totalUncompressed, greaterThan(32 * 1024 * 1024));

      // 同时放入一个 memory 分片，验证未启用记忆功能的本机同步后仍完整保留远端 memory 基线
      final memZip = _encodeSingleJsonZip({'facts': <Object>[]});
      final memSha = sha256.convert(memZip).toString();
      final memFile = 'memory_shard_$memSha.zip';
      mockServer.putFile('baselines/$memFile', memZip);

      final manifest = WebDAVSyncManifest(
        manifestId: 'epoch-sharded-1',
        revision: 1,
        updatedAt: '2026-01-02T00:00:00Z',
        updatedByDevice: 'peer-device',
        baselines: {
          'notes': shardRefs,
          'memory': [
            WebDAVBaselineShardRef(
              domain: 'memory',
              file: memFile,
              sha256: memSha,
              compressedBytes: memZip.length,
              uncompressedBytes: 32,
              itemCount: 0,
              shardIndex: 0,
            ),
          ],
        },
        deltas: const [],
      );
      mockServer.putFile(
        'sync_manifest.json',
        utf8.encode(jsonEncode(manifest.toJson())),
      );

      await runSync();
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);

      final countRows = await db.rawQuery('SELECT COUNT(*) AS c FROM quotes');
      expect((countRows.first['c'] as num).toInt(), 50);

      // 验证远端 memory 基线被完整保留
      final finalManifest = WebDAVSyncManifest.fromJson(
        jsonDecode(utf8.decode(mockServer.files['sync_manifest.json']!))
            as Map<String, dynamic>,
      );
      expect(finalManifest.baselines['memory'], hasLength(1));
      expect(finalManifest.baselines['memory']!.single.file, memFile);
    });

    test('HTTP 412 并发写入清单冲突时自动重拉对齐，不覆盖对端并发增量', () async {
      await db.insert('quotes', {
        'id': 'q-base',
        'content': 'Base note',
        'date': '2026-01-01T00:00:00Z',
        'last_modified': '2026-01-01T00:00:00Z',
        'is_deleted': 0,
      });
      await runSync();
      expect(service.syncStatus, WebDAVSyncStatus.success);

      // 本地修改 q-base
      await db.update(
        'quotes',
        {
          'content': 'Local concurrent edit',
          'last_modified': '2026-01-03T00:00:00Z',
        },
        where: 'id = ?',
        whereArgs: ['q-base'],
      );

      // 安排下一次 PUT sync_manifest.json 返回 412，并在返回前模拟对端写入了一个 delta
      mockServer.failNextPutStatus = 412;
      mockServer.failNextPutPredicate = (p) => p == 'sync_manifest.json';
      mockServer.onBefore412 = () {
        final peerDeltaZip = _encodeSingleJsonZip({
          'categories': <Object>[],
          'quotes': [
            {
              'id': 'q-peer-concurrent',
              'content': 'Peer concurrent note',
              'date': '2026-01-03T00:00:00Z',
              'last_modified': '2026-01-03T00:00:00Z',
              'is_deleted': 0,
            },
          ],
        });
        final peerSha = sha256.convert(peerDeltaZip).toString();
        const peerFile = 'delta_peer_concurrent_001.zip';
        mockServer.putFile('deltas/$peerFile', peerDeltaZip);

        final currentManifest = WebDAVSyncManifest.fromJson(
          jsonDecode(utf8.decode(mockServer.files['sync_manifest.json']!))
              as Map<String, dynamic>,
        );
        final updated = currentManifest.copyWith(
          revision: currentManifest.revision + 1,
          updatedAt: '2026-01-03T00:00:01Z',
          updatedByDevice: 'peer-device-2',
          deltas: [
            ...currentManifest.deltas,
            WebDAVDeltaEntry(
              id: 'peer-delta-1',
              file: peerFile,
              sha256: peerSha,
              compressedBytes: peerDeltaZip.length,
              uncompressedBytes: 256,
              domains: const ['notes'],
              createdAt: '2026-01-03T00:00:01Z',
              deviceId: 'peer-device-2',
            ),
          ],
        );
        mockServer.putFile(
          'sync_manifest.json',
          utf8.encode(jsonEncode(updated.toJson())),
        );
      };

      await runSync();
      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);

      // 本地应已合入对端并发写入的 q-peer-concurrent
      final peerRows = await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-peer-concurrent'],
      );
      expect(peerRows, hasLength(1));

      // 清单应同时保留 peer-delta-1 和本机新追加的 delta
      final finalManifest = WebDAVSyncManifest.fromJson(
        jsonDecode(utf8.decode(mockServer.files['sync_manifest.json']!))
            as Map<String, dynamic>,
      );
      expect(
        finalManifest.deltas.any((d) => d.id == 'peer-delta-1'),
        isTrue,
      );
      expect(finalManifest.deltas.length, greaterThanOrEqualTo(2));
    });

    test('后台遇 HTTP 500 暂存增量包不重试，切回前台后直传续传（零重下、零重导出）', () async {
      await db.insert('quotes', {
        'id': 'q-stage-1',
        'content': 'Before failure',
        'date': '2026-01-01T00:00:00Z',
        'last_modified': '2026-01-01T00:00:00Z',
        'is_deleted': 0,
      });
      await runSync();
      expect(service.syncStatus, WebDAVSyncStatus.success);

      // 本地新增一条变更，并模拟处于后台 + 云端增量 PUT 返回 500
      await db.update(
        'quotes',
        {
          'content': 'Staged delta content',
          'last_modified': '2026-01-04T00:00:00Z',
        },
        where: 'id = ?',
        whereArgs: ['q-stage-1'],
      );

      WebDAVSyncService.debugLifecycleStateProvider =
          () => AppLifecycleState.paused;
      mockServer.failNextPutStatus = 500;
      mockServer.failNextPutPredicate = (p) => p.startsWith('deltas/');

      await runSync();
      // 失败后应暂存待续传，且因处于后台不启动后台重试
      expect(service.syncStatus, WebDAVSyncStatus.failed);
      expect(service.hasPendingStagedUpload, isTrue);

      // 在后台等待片刻，确认零后台网络请求
      mockServer.clearRequestLog();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(mockServer.requests, isEmpty);

      // 切回前台并触发 handleAppResumed -> 直传暂存包，0 GET 重下载
      WebDAVSyncService.debugLifecycleStateProvider =
          () => AppLifecycleState.resumed;
      await HttpOverrides.runWithHttpOverrides(
        () async {
          service.handleAppResumed();
          // 等待续传异步任务完成
          for (var i = 0; i < 40; i++) {
            if (service.syncStatus == WebDAVSyncStatus.success &&
                !service.hasPendingStagedUpload) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        },
        _LoopbackHttpOverrides(mockServer.port),
      );

      expect(service.syncStatus, WebDAVSyncStatus.success,
          reason: service.lastSyncError);
      expect(service.hasPendingStagedUpload, isFalse);

      // 续传阶段不应重新下载历史基线或历史增量
      final baselineGets = mockServer.requests
          .where((r) => r.method == 'GET' && r.path.startsWith('baselines/'))
          .toList();
      expect(baselineGets, isEmpty);
    });
  });
}
