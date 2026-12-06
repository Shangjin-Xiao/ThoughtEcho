import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:thoughtecho/services/localsend/localsend_send_provider.dart';
import 'package:thoughtecho/services/localsend/localsend_server.dart';
import 'package:thoughtecho/services/localsend/models/device.dart';
import 'package:thoughtecho/services/localsend/models/session_status.dart';
import 'package:thoughtecho/services/localsend/receive_controller.dart';
import 'package:thoughtecho/services/media_sync_manifest.dart';

class _FakeHttpHeaders extends Fake implements HttpHeaders {
  _FakeHttpHeaders(this.contentType);

  @override
  final ContentType? contentType;
}

class _FakeUploadRequest extends Fake implements HttpRequest {
  _FakeUploadRequest({
    Stream<Uint8List>? body,
    ContentType? contentType,
  })  : _body = body ??
            Stream<Uint8List>.fromIterable([
              Uint8List.fromList([1, 2, 3, 4]),
            ]),
        _headers = _FakeHttpHeaders(contentType);

  final Stream<Uint8List> _body;
  final _FakeHttpHeaders _headers;

  @override
  HttpHeaders get headers => _headers;

  @override
  Stream<R> cast<R>() => _body.cast<R>();

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return _body.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}

// Extension to access private method for testing
extension LocalSendServerTest on LocalSendServer {
  bool testIsSafeAddress(InternetAddress address) {
    // We can't easily access private method from another file even with extension
    // unless it's in the same library or we use a workaround.
    // Since I can't change the library structure easily, I might make it visible for testing in the source.
    return isSafeAddressForTesting(address);
  }
}

void main() {
  group('LocalSendServer Security Tests', () {
    late LocalSendServer server;

    setUp(() {
      server = LocalSendServer();
    });

    test('isSafeAddress identifies loopback addresses as safe', () {
      expect(
        server.isSafeAddressForTesting(InternetAddress('127.0.0.1')),
        isTrue,
      );
      expect(server.isSafeAddressForTesting(InternetAddress('::1')), isTrue);
    });

    test('isSafeAddress identifies link-local addresses as safe', () {
      expect(
        server.isSafeAddressForTesting(InternetAddress('169.254.1.1')),
        isTrue,
      );
      expect(
        server.isSafeAddressForTesting(InternetAddress('fe80::1')),
        isTrue,
      );
    });

    test('isSafeAddress identifies private IPv4 ranges as safe', () {
      expect(
        server.isSafeAddressForTesting(InternetAddress('10.0.0.1')),
        isTrue,
      );
      expect(
        server.isSafeAddressForTesting(InternetAddress('10.255.255.255')),
        isTrue,
      );

      expect(
        server.isSafeAddressForTesting(InternetAddress('172.16.0.1')),
        isTrue,
      );
      expect(
        server.isSafeAddressForTesting(InternetAddress('172.31.255.255')),
        isTrue,
      );

      expect(
        server.isSafeAddressForTesting(InternetAddress('192.168.1.1')),
        isTrue,
      );
      expect(
        server.isSafeAddressForTesting(InternetAddress('192.168.255.255')),
        isTrue,
      );
    });

    test('isSafeAddress identifies private IPv6 (ULA) as safe', () {
      expect(
        server.isSafeAddressForTesting(InternetAddress('fd00::1')),
        isTrue,
      );
      expect(
        server.isSafeAddressForTesting(InternetAddress('fc00::1')),
        isTrue,
      );
    });

    test('isSafeAddress identifies public addresses as unsafe', () {
      expect(
        server.isSafeAddressForTesting(InternetAddress('8.8.8.8')),
        isFalse,
      );
      expect(
        server.isSafeAddressForTesting(InternetAddress('1.1.1.1')),
        isFalse,
      );
      expect(
        server.isSafeAddressForTesting(InternetAddress('2001:4860:4860::8888')),
        isFalse,
      );
    });
  });

  group('LocalSendServer preparation approval', () {
    for (final route in [
      '/api/localsend/v2/prepare-upload',
      '/api/localsend/v1/send-request',
    ]) {
      test(
        'intent approval cannot authorize a claimed fingerprint on $route',
        () async {
          final server = LocalSendServer();
          addTearDown(server.stop);
          final approvalSizes = <int>[];
          var allowPreparation = false;
          await server.start(
            port: 0,
            onReceiveSessionCreated: (_, __, ___) {},
            onApprovalNeeded: (_, totalBytes, __) async {
              approvalSizes.add(totalBytes);
              return totalBytes == 0 || allowPreparation;
            },
          );

          final sender = HttpClient();
          final attacker = HttpClient();
          addTearDown(sender.close);
          addTearDown(attacker.close);
          Future<(int, Map<String, dynamic>)> post(
            HttpClient client,
            String path,
            Map<String, dynamic> body,
          ) async {
            final request = await client.postUrl(
              Uri.parse('http://127.0.0.1:${server.port}$path'),
            );
            request.headers.contentType = ContentType.json;
            request.write(jsonEncode(body));
            final response = await request.close();
            return (
              response.statusCode,
              jsonDecode(await utf8.decoder.bind(response).join())
                  as Map<String, dynamic>,
            );
          }

          final (
            _,
            intent,
          ) = await post(sender, '/api/thoughtecho/v1/sync-intent', {
            'intentId': 'approved-intent',
            'fingerprint': 'public-sender-fingerprint',
            'alias': 'Sender',
          });
          expect(intent['approved'], isTrue);

          final preparation = {
            'info': {
              'alias': 'Sender',
              'fingerprint': 'public-sender-fingerprint',
            },
            'files': {
              'file-1': {
                'id': 'file-1',
                'fileName': 'package.zip',
                'size': 4,
                'fileType': 'application/zip',
              },
            },
          };
          final (deniedStatus, deniedBody) = await post(
            attacker,
            route,
            preparation,
          );
          expect(deniedStatus, isNot(HttpStatus.ok));
          expect(deniedBody, isNot(contains('files')));
          expect(approvalSizes, [0, 4]);

          allowPreparation = true;
          final (approvedStatus, approvedBody) = await post(
            sender,
            route,
            preparation,
          );
          expect(approvedStatus, HttpStatus.ok);
          expect(approvedBody['sessionId'], isA<String>());
          expect(approvedBody['files']['file-1'], isA<String>());
          expect(approvalSizes, [0, 4, 4]);
        },
      );
    }
  });

  group('LocalSendServer media manifest approval', () {
    test('returns media manifest only after approval', () async {
      final server = LocalSendServer();
      addTearDown(server.stop);
      var manifestRequests = 0;
      await server.start(
        port: 0,
        onReceiveSessionCreated: (_, __, ___) {},
        onApprovalNeeded: (_, __, ___) async => true,
        onMediaManifestRequested: () async {
          manifestRequests++;
          return const MediaSyncManifest({'images/photo.jpg': 3});
        },
      );

      final client = HttpClient();
      addTearDown(client.close);
      final request = await client.postUrl(
        Uri.parse(
          'http://127.0.0.1:${server.port}/api/thoughtecho/v1/sync-intent',
        ),
      );
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({
        'intentId': 'intent-approved',
        'fingerprint': 'sender',
        'alias': 'Sender',
      }));
      final response = await request.close();
      final body = jsonDecode(await utf8.decoder.bind(response).join())
          as Map<String, dynamic>;

      expect(body['approved'], isTrue);
      expect(body['mediaManifest'], {
        'version': 1,
        'files': {'images/photo.jpg': 3},
      });
      expect(manifestRequests, 1);
    });

    test('does not return or scan media manifest after rejection', () async {
      final server = LocalSendServer();
      addTearDown(server.stop);
      var manifestRequests = 0;
      await server.start(
        port: 0,
        onReceiveSessionCreated: (_, __, ___) {},
        onApprovalNeeded: (_, __, ___) async => false,
        onMediaManifestRequested: () async {
          manifestRequests++;
          return const MediaSyncManifest({});
        },
      );

      final client = HttpClient();
      addTearDown(client.close);
      final request = await client.postUrl(
        Uri.parse(
          'http://127.0.0.1:${server.port}/api/thoughtecho/v1/sync-intent',
        ),
      );
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({
        'intentId': 'intent-rejected',
        'fingerprint': 'sender',
        'alias': 'Sender',
      }));
      final response = await request.close();
      final body = jsonDecode(await utf8.decoder.bind(response).join())
          as Map<String, dynamic>;

      expect(body['approved'], isFalse);
      expect(body, isNot(contains('mediaManifest')));
      expect(manifestRequests, 0);
    });
  });

  group('LocalSendServer CSRF Origin & DNS Rebinding Host Hardening', () {
    test('isValidHostHeaderForTesting validates allowed and blocked hosts', () {
      final server = LocalSendServer();

      final validHosts = [
        'localhost',
        'LOCALHOST',
        'localhost:53320',
        'LOCALHOST:53320',
        'localhost:1',
        'localhost:65535',
        '127.0.0.1',
        '127.0.0.1:53320',
        '192.168.1.10:53320',
        '10.0.0.5:8080',
        '172.16.0.1:53320',
        '169.254.1.1:53320',
        '[::1]',
        '[::1]:53320',
        '[fe80::1]',
        '[fe80::1]:53320',
        '[fe80::1%eth0]:53320',
        '[fd00::1]:53320',
        '::1',
        'fe80::1',
        'fd00::1',
      ];
      for (final host in validHosts) {
        expect(
          server.isValidHostHeaderForTesting(host),
          isTrue,
          reason: 'Expected valid host: $host',
        );
      }

      final invalidHosts = [
        null,
        '',
        '   ',
        'localhost ',
        ' localhost',
        'localhost/evil',
        r'localhost\evil',
        'user@localhost',
        'localhost\r\n',
        'evil.com',
        'evil.com:53320',
        'evil.localhost',
        'evil.localhost:53320',
        '8.8.8.8',
        '8.8.8.8:53320',
        '0.0.0.0:53320',
        '[2001:4860:4860::8888]:53320',
        '2001:4860:4860::8888',
        '[::]',
        'localhost:0',
        'localhost:65536',
        'localhost:+80',
        'localhost:-1',
        'localhost:abc',
        'localhost:',
        '[::1',
        '::1]',
        '[fe80::1%]:53320',
        '[127.0.0.1]:53320',
        '127.0.0.1:53320:80',
      ];
      for (final host in invalidHosts) {
        expect(
          server.isValidHostHeaderForTesting(host),
          isFalse,
          reason: 'Expected invalid host: $host',
        );
      }
    });

    test('rejects non-empty Origin header with 403 across endpoints', () async {
      final server = LocalSendServer();
      addTearDown(server.stop);
      var approvalCalled = false;
      await server.start(
        port: 0,
        onReceiveSessionCreated: (_, __, ___) {
          approvalCalled = true;
        },
        onApprovalNeeded: (_, __, ___) async {
          approvalCalled = true;
          return true;
        },
      );

      final client = HttpClient();
      addTearDown(client.close);

      final endpoints = [
        ('GET', '/api/localsend/v2/info', null),
        ('POST', '/api/localsend/v2/register', '{}'),
        (
          'POST',
          '/api/thoughtecho/v1/sync-intent',
          jsonEncode({'alias': 'Sender', 'fingerprint': 'fp'}),
        ),
        (
          'POST',
          '/api/localsend/v2/prepare-upload',
          jsonEncode({
            'info': {'alias': 'Sender'},
            'files': {
              'f1': {
                'id': 'f1',
                'fileName': 'note.txt',
                'size': 4,
                'fileType': 'text/plain',
              },
            },
          }),
        ),
        (
          'POST',
          '/api/localsend/v2/upload?sessionId=s1&fileId=f1&token=t1',
          'data',
        ),
      ];

      for (final (method, path, body) in endpoints) {
        for (final origin in ['https://evil.com', 'null']) {
          final request = await client.openUrl(
            method,
            Uri.parse('http://127.0.0.1:${server.port}$path'),
          );
          request.headers.set('Origin', origin);
          if (body != null) {
            request.headers.contentType = ContentType.json;
            request.write(body);
          }
          final response = await request.close();
          await response.drain<void>();
          expect(
            response.statusCode,
            HttpStatus.forbidden,
            reason: 'Expected 403 for $method $path with Origin=$origin',
          );
        }
      }
      expect(approvalCalled, isFalse);

      // Whitespace-only Origin header is treated as empty and allowed.
      final okReq = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/api/localsend/v2/info'),
      );
      okReq.headers.set('Origin', '   ');
      final okResp = await okReq.close();
      await okResp.drain<void>();
      expect(okResp.statusCode, HttpStatus.ok);
    });

    test('rejects DNS rebinding Host headers and missing Host with 403',
        () async {
      final server = LocalSendServer();
      addTearDown(server.stop);
      await server.start(port: 0);

      final client = HttpClient();
      addTearDown(client.close);

      for (final badHost in [
        'evil.com:53320',
        '8.8.8.8:53320',
        'evil.localhost',
        '[2001:4860:4860::8888]:53320',
      ]) {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${server.port}/api/localsend/v2/info'),
        );
        request.headers.set(HttpHeaders.hostHeader, badHost);
        final response = await request.close();
        await response.drain<void>();
        expect(
          response.statusCode,
          HttpStatus.forbidden,
          reason: 'Expected 403 for Host=$badHost',
        );
      }

      for (final goodHost in [
        'localhost',
        'LOCALHOST:${server.port}',
        '127.0.0.1:${server.port}',
        '192.168.1.10:${server.port}',
        '[::1]:${server.port}',
        '[fe80::1]:${server.port}',
      ]) {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${server.port}/api/localsend/v2/info'),
        );
        request.headers.set(HttpHeaders.hostHeader, goodHost);
        final response = await request.close();
        await response.drain<void>();
        expect(
          response.statusCode,
          HttpStatus.ok,
          reason: 'Expected 200 for Host=$goodHost',
        );
      }

      // Raw HTTP/1.0 request with no Host header must fail closed with 403.
      final socket = await Socket.connect('127.0.0.1', server.port);
      addTearDown(socket.destroy);
      socket.write('GET /api/localsend/v2/info HTTP/1.0\r\n\r\n');
      await socket.flush();
      final rawResponse = await utf8.decoder.bind(socket).join();
      expect(rawResponse, startsWith('HTTP/1.0 403'));
    });
  });

  group('LocalSendServer Sender Metadata Propagation', () {
    test(
        'sync-intent emits onSenderInfoReceived before onReceiveSessionCreated (explicit and fallback port)',
        () async {
      final server = LocalSendServer();
      addTearDown(server.stop);

      final events = <String>[];
      final received = <(String, String?, int?, String?)>[];

      await server.start(
        port: 0,
        onSenderInfoReceived: (sid, ip, port, fp) {
          events.add('senderInfo:$sid');
          received.add((sid, ip, port, fp));
        },
        onReceiveSessionCreated: (sid, _, __) {
          events.add('sessionCreated:$sid');
        },
        onApprovalNeeded: (_, __, ___) async => true,
      );

      final client = HttpClient();
      addTearDown(client.close);

      Future<void> sendIntent(Map<String, dynamic> payload) async {
        final req = await client.postUrl(
          Uri.parse(
            'http://127.0.0.1:${server.port}/api/thoughtecho/v1/sync-intent',
          ),
        );
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(payload));
        final resp = await req.close();
        expect(resp.statusCode, HttpStatus.ok);
        await resp.drain<void>();
      }

      await sendIntent({
        'intentId': 'intent-with-port',
        'alias': 'Sender A',
        'port': 53325,
        'fingerprint': '  fp-sync-1  ',
      });

      await sendIntent({
        'intentId': 'intent-fallback-port',
        'alias': 'Sender B',
        'fingerprint': '   ',
      });

      expect(events, [
        'senderInfo:intent-with-port',
        'sessionCreated:intent-with-port',
        'senderInfo:intent-fallback-port',
        'sessionCreated:intent-fallback-port',
      ]);

      expect(
          received[0], ('intent-with-port', '127.0.0.1', 53325, 'fp-sync-1'));
      expect(received[1].$1, 'intent-fallback-port');
      expect(received[1].$2, '127.0.0.1');
      expect(received[1].$3, isNull);
      expect(received[1].$4, isNull);
    });

    for (final route in [
      '/api/localsend/v2/prepare-upload',
      '/api/localsend/v1/send-request',
    ]) {
      test(
          '$route emits onSenderInfoReceived before onReceiveSessionCreated (explicit and fallback port)',
          () async {
        final server = LocalSendServer();
        addTearDown(server.stop);

        final events = <String>[];
        final received = <(String, String?, int?, String?)>[];

        await server.start(
          port: 0,
          onSenderInfoReceived: (sid, ip, port, fp) {
            events.add('senderInfo:$sid');
            received.add((sid, ip, port, fp));
          },
          onReceiveSessionCreated: (sid, _, __) {
            events.add('sessionCreated:$sid');
          },
          onApprovalNeeded: (_, __, ___) async => true,
        );

        final client = HttpClient();
        addTearDown(client.close);

        Future<String> sendPrepare(Map<String, dynamic> info) async {
          final req = await client.postUrl(
            Uri.parse('http://127.0.0.1:${server.port}$route'),
          );
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode({
            'info': info,
            'files': {
              'f1': {
                'id': 'f1',
                'fileName': 'notes.json',
                'size': 4,
                'fileType': 'application/json',
              },
            },
          }));
          final resp = await req.close();
          expect(resp.statusCode, HttpStatus.ok);
          final body = jsonDecode(await utf8.decoder.bind(resp).join())
              as Map<String, dynamic>;
          return body['sessionId'] as String;
        }

        final sid1 = await sendPrepare({
          'alias': 'Sender A',
          'port': 53329,
          'fingerprint': '  fp-prep-1  ',
        });
        final sid2 = await sendPrepare({
          'alias': 'Sender B',
          'fingerprint': '',
        });

        expect(events, [
          'senderInfo:$sid1',
          'sessionCreated:$sid1',
          'senderInfo:$sid2',
          'sessionCreated:$sid2',
        ]);

        expect(received[0], (sid1, '127.0.0.1', 53329, 'fp-prep-1'));
        expect(received[1].$1, sid2);
        expect(received[1].$2, '127.0.0.1');
        expect(received[1].$3, isNull);
        expect(received[1].$4, isNull);
      });
    }
  });

  group('ReceiveController Hardening', () {
    void cleanupReceivedFile(String path) {
      addTearDown(() async {
        final file = File(path);
        final parent = file.parent;
        if (p.basename(parent.path).startsWith('thoughtecho_recv_')) {
          if (await parent.exists()) {
            await parent.delete(recursive: true);
          }
        } else if (await file.exists()) {
          await file.delete();
        }
      });
    }

    Map<String, dynamic> buildPreparePayload({
      Map<String, Map<String, dynamic>>? files,
    }) {
      return {
        'info': {
          'alias': 'Test Sender',
          'fingerprint': 'sender-fp',
          'port': 53320,
        },
        'files': files ??
            {
              'file-1': {
                'id': 'file-1',
                'fileName': 'note.txt',
                'size': 4,
                'fileType': 'text/plain',
              },
            },
      };
    }

    test(
        'consumes single-use upload token on success, failure, and concurrency',
        () async {
      final controller = ReceiveController(
        onApprovalNeeded: (_, __, ___) async => true,
        onFileReceived: cleanupReceivedFile,
      );
      addTearDown(controller.dispose);

      // 1) Replay after success on 1-file session (finished) and 2-file session (Invalid token).
      final prepSingle = await controller.handlePrepareUpload(
        buildPreparePayload(),
      );
      final singleSid = prepSingle['sessionId'] as String;
      final singleTok = prepSingle['files']['file-1'] as String;

      await controller.handleFileUpload(
        singleSid,
        'file-1',
        singleTok,
        _FakeUploadRequest(),
      );
      expect(
        controller.getSession(singleSid)!.status,
        SessionStatus.finished,
      );
      expect(
        controller.getSession(singleSid)!.completedFileIds,
        {'file-1'},
      );
      await expectLater(
        controller.handleFileUpload(
          singleSid,
          'file-1',
          singleTok,
          _FakeUploadRequest(),
        ),
        throwsException,
      );

      final prepTwo = await controller.handlePrepareUpload(
        buildPreparePayload(
          files: {
            'file-1': {
              'id': 'file-1',
              'fileName': 'one.txt',
              'size': 4,
              'fileType': 'text/plain',
            },
            'file-2': {
              'id': 'file-2',
              'fileName': 'two.txt',
              'size': 4,
              'fileType': 'text/plain',
            },
          },
        ),
      );
      final twoSid = prepTwo['sessionId'] as String;
      final twoTok1 = prepTwo['files']['file-1'] as String;
      final twoTok2 = prepTwo['files']['file-2'] as String;

      await controller.handleFileUpload(
        twoSid,
        'file-1',
        twoTok1,
        _FakeUploadRequest(),
      );
      expect(
        controller.getSession(twoSid)!.status,
        SessionStatus.sending,
      );
      await expectLater(
        controller.handleFileUpload(
          twoSid,
          'file-1',
          twoTok1,
          _FakeUploadRequest(),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Invalid token'),
          ),
        ),
      );
      await controller.handleFileUpload(
        twoSid,
        'file-2',
        twoTok2,
        _FakeUploadRequest(),
      );
      expect(
        controller.getSession(twoSid)!.status,
        SessionStatus.finished,
      );
      expect(
        controller.getSession(twoSid)!.completedFileIds,
        {'file-1', 'file-2'},
      );

      // 2) Replay after failure: empty stream consumes token and marks 1-file session finishedWithErrors.
      final prepFail = await controller.handlePrepareUpload(
        buildPreparePayload(),
      );
      final failSid = prepFail['sessionId'] as String;
      final failTok = prepFail['files']['file-1'] as String;
      await expectLater(
        controller.handleFileUpload(
          failSid,
          'file-1',
          failTok,
          _FakeUploadRequest(body: const Stream<Uint8List>.empty()),
        ),
        throwsException,
      );
      expect(
        controller.getSession(failSid)!.status,
        SessionStatus.finishedWithErrors,
      );
      await expectLater(
        controller.handleFileUpload(
          failSid,
          'file-1',
          failTok,
          _FakeUploadRequest(),
        ),
        throwsException,
      );

      // 2b) Replay after failure on 2-file session rejects with Invalid token without killing file-2.
      final prepTwoFail = await controller.handlePrepareUpload(
        buildPreparePayload(
          files: {
            'file-1': {
              'id': 'file-1',
              'fileName': 'one.txt',
              'size': 4,
              'fileType': 'text/plain',
            },
            'file-2': {
              'id': 'file-2',
              'fileName': 'two.txt',
              'size': 4,
              'fileType': 'text/plain',
            },
          },
        ),
      );
      final twoFailSid = prepTwoFail['sessionId'] as String;
      final twoFailTok1 = prepTwoFail['files']['file-1'] as String;
      await expectLater(
        controller.handleFileUpload(
          twoFailSid,
          'file-1',
          twoFailTok1,
          _FakeUploadRequest(body: const Stream<Uint8List>.empty()),
        ),
        throwsException,
      );
      expect(
        controller.getSession(twoFailSid)!.status,
        SessionStatus.sending,
      );
      await expectLater(
        controller.handleFileUpload(
          twoFailSid,
          'file-1',
          twoFailTok1,
          _FakeUploadRequest(),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Invalid token'),
          ),
        ),
      );

      // 3) Concurrent replay fails with Invalid token while original upload succeeds.
      final prepConcurrent = await controller.handlePrepareUpload(
        buildPreparePayload(),
      );
      final concSid = prepConcurrent['sessionId'] as String;
      final concTok = prepConcurrent['files']['file-1'] as String;
      final slowStream = StreamController<Uint8List>();

      final firstUpload = controller.handleFileUpload(
        concSid,
        'file-1',
        concTok,
        _FakeUploadRequest(body: slowStream.stream),
      );
      final concurrentReplay = controller.handleFileUpload(
        concSid,
        'file-1',
        concTok,
        _FakeUploadRequest(),
      );

      await expectLater(
        concurrentReplay,
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Invalid token'),
          ),
        ),
      );

      slowStream.add(Uint8List.fromList([1, 2, 3, 4]));
      await slowStream.close();
      final result = await firstUpload;
      expect(result['size'], 4);
      expect(
        controller.getSession(concSid)!.status,
        SessionStatus.finished,
      );
    });

    test('enforces deterministic session expiry via nowProvider', () async {
      var fakeNow = DateTime(2026, 1, 1, 12, 0, 0);
      final controller = ReceiveController(
        onApprovalNeeded: (_, __, ___) async => true,
        onFileReceived: cleanupReceivedFile,
        nowProvider: () => fakeNow,
      );
      addTearDown(controller.dispose);

      // Within 2-minute timeout succeeds.
      final prepValid = await controller.handlePrepareUpload(
        buildPreparePayload(),
      );
      fakeNow = fakeNow.add(const Duration(minutes: 2));
      final validRes = await controller.handleFileUpload(
        prepValid['sessionId'] as String,
        'file-1',
        prepValid['files']['file-1'] as String,
        _FakeUploadRequest(),
      );
      expect(validRes['size'], 4);

      // Strictly past 2-minute timeout fails with Session expired and removes session.
      final prepExpired = await controller.handlePrepareUpload(
        buildPreparePayload(),
      );
      final expiredSid = prepExpired['sessionId'] as String;
      fakeNow = fakeNow.add(const Duration(minutes: 2, seconds: 1));
      await expectLater(
        controller.handleFileUpload(
          expiredSid,
          'file-1',
          prepExpired['files']['file-1'] as String,
          _FakeUploadRequest(),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Session expired'),
          ),
        ),
      );
      expect(controller.getSession(expiredSid), isNull);
    });

    test('rejects path traversal and enforces safe extension whitelist',
        () async {
      final controller = ReceiveController(
        onApprovalNeeded: (_, __, ___) async => true,
        onFileReceived: cleanupReceivedFile,
      );
      addTearDown(controller.dispose);

      for (final badName in [
        '../evil.zip',
        'a/b.zip',
        r'a\b.zip',
        'bad\x00.zip',
        '',
      ]) {
        final prep = await controller.handlePrepareUpload(
          buildPreparePayload(
            files: {
              'file-1': {
                'id': 'file-1',
                'fileName': badName,
                'size': 4,
                'fileType': 'application/zip',
              },
            },
          ),
        );
        await expectLater(
          controller.handleFileUpload(
            prep['sessionId'] as String,
            'file-1',
            prep['files']['file-1'] as String,
            _FakeUploadRequest(),
          ),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'message',
              contains('Invalid file name'),
            ),
          ),
          reason: 'Expected Invalid file name for "$badName"',
        );
      }

      for (final blockedName in [
        'payload.exe',
        'app.apk',
        'page.html',
        'vector.svg',
        'script.js',
        'no_extension',
        '.zip',
      ]) {
        final prep = await controller.handlePrepareUpload(
          buildPreparePayload(
            files: {
              'file-1': {
                'id': 'file-1',
                'fileName': blockedName,
                'size': 4,
                'fileType': 'application/octet-stream',
              },
            },
          ),
        );
        await expectLater(
          controller.handleFileUpload(
            prep['sessionId'] as String,
            'file-1',
            prep['files']['file-1'] as String,
            _FakeUploadRequest(),
          ),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'message',
              contains('Blocked file type'),
            ),
          ),
          reason: 'Expected Blocked file type for "$blockedName"',
        );
      }

      for (final allowedName in ['backup.zip', 'photo.jpg', 'clip.mp4']) {
        final prep = await controller.handlePrepareUpload(
          buildPreparePayload(
            files: {
              'file-1': {
                'id': 'file-1',
                'fileName': allowedName,
                'size': 4,
                'fileType': 'application/octet-stream',
              },
            },
          ),
        );
        final res = await controller.handleFileUpload(
          prep['sessionId'] as String,
          'file-1',
          prep['files']['file-1'] as String,
          _FakeUploadRequest(),
        );
        expect(res['size'], 4, reason: 'Expected $allowedName to succeed');
      }
    });

    test(
        'sequential failure then success on remaining file finalizes session as finishedWithErrors',
        () async {
      final controller = ReceiveController(
        onApprovalNeeded: (_, __, ___) async => true,
        onFileReceived: cleanupReceivedFile,
      );
      addTearDown(controller.dispose);

      final prep = await controller.handlePrepareUpload(
        buildPreparePayload(
          files: {
            'file-1': {
              'id': 'file-1',
              'fileName': 'one.txt',
              'size': 4,
              'fileType': 'text/plain',
            },
            'file-2': {
              'id': 'file-2',
              'fileName': 'two.txt',
              'size': 4,
              'fileType': 'text/plain',
            },
          },
        ),
      );
      final sid = prep['sessionId'] as String;
      final tok1 = prep['files']['file-1'] as String;
      final tok2 = prep['files']['file-2'] as String;

      await expectLater(
        controller.handleFileUpload(
          sid,
          'file-1',
          tok1,
          _FakeUploadRequest(body: const Stream<Uint8List>.empty()),
        ),
        throwsException,
      );
      expect(controller.getSession(sid)!.status, SessionStatus.sending);
      expect(controller.getSession(sid)!.failedFileIds, {'file-1'});

      final res2 = await controller.handleFileUpload(
        sid,
        'file-2',
        tok2,
        _FakeUploadRequest(),
      );
      expect(res2['size'], 4);
      final settled = controller.getSession(sid)!;
      expect(settled.status, SessionStatus.finishedWithErrors);
      expect(settled.completedFileIds, {'file-2'});
      expect(settled.failedFileIds, {'file-1'});
    });

    test(
        'concurrent multi-file failure does not abort sibling streaming upload',
        () async {
      final receivedPaths = <String>[];
      final controller = ReceiveController(
        onApprovalNeeded: (_, __, ___) async => true,
        onFileReceived: (path) {
          receivedPaths.add(path);
          cleanupReceivedFile(path);
        },
      );
      addTearDown(controller.dispose);

      final prep = await controller.handlePrepareUpload(
        buildPreparePayload(
          files: {
            'file-1': {
              'id': 'file-1',
              'fileName': 'fail.txt',
              'size': 4,
              'fileType': 'text/plain',
            },
            'file-2': {
              'id': 'file-2',
              'fileName': 'ok.txt',
              'size': 4,
              'fileType': 'text/plain',
            },
          },
        ),
      );
      final sid = prep['sessionId'] as String;
      final tok1 = prep['files']['file-1'] as String;
      final tok2 = prep['files']['file-2'] as String;

      final stream1 = StreamController<Uint8List>();
      final stream2 = StreamController<Uint8List>();

      final upload1 = controller.handleFileUpload(
        sid,
        'file-1',
        tok1,
        _FakeUploadRequest(body: stream1.stream),
      );
      final upload2 = controller.handleFileUpload(
        sid,
        'file-2',
        tok2,
        _FakeUploadRequest(body: stream2.stream),
      );

      // Both tokens are now consumed and both uploads are streaming.
      stream2.add(Uint8List.fromList([1, 2]));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.getSession(sid)!.fileTokens, isEmpty);

      // Fail upload1 while upload2 is still mid-stream.
      stream1.addError(const SocketException('simulated disconnect'));
      await stream1.close();
      await expectLater(upload1, throwsException);

      // Session MUST remain sending so sibling upload2 is not aborted!
      expect(controller.getSession(sid)!.status, SessionStatus.sending);
      expect(controller.getSession(sid)!.failedFileIds, {'file-1'});

      // Complete upload2 cleanly.
      stream2.add(Uint8List.fromList([3, 4]));
      await stream2.close();
      final res2 = await upload2;
      expect(res2['size'], 4);

      final finalSession = controller.getSession(sid)!;
      expect(finalSession.status, SessionStatus.finishedWithErrors);
      expect(finalSession.completedFileIds, {'file-2'});
      expect(finalSession.failedFileIds, {'file-1'});
      expect(receivedPaths, hasLength(1));
      expect(
        p.basename(File(receivedPaths.single).parent.path),
        startsWith('thoughtecho_recv_'),
      );
    });
  });

  group('LocalSendProvider & Windows Path / Retry Recovery', () {
    test(
        'extractFileName strips Windows backslash and POSIX directory prefixes',
        () {
      expect(
        LocalSendProvider.extractFileName(
          r'C:\Temp\thoughtecho_backup_123.zip',
        ),
        'thoughtecho_backup_123.zip',
      );
      expect(
        LocalSendProvider.extractFileName(r'\\server\share\notes.json'),
        'notes.json',
      );
      expect(
        LocalSendProvider.extractFileName('/tmp/thoughtecho_backup_123.zip'),
        'thoughtecho_backup_123.zip',
      );
    });

    test(
        'startSession forwards localPort and recovers from consumed-token disconnect via re-prepare and re-approval',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final originalOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = originalOverrides);

      final tempDir = await Directory.systemTemp.createTemp('ls_retry_test_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final sourceFile = File(p.join(tempDir.path, 'backup_payload.zip'));
      await sourceFile.writeAsBytes(List<int>.generate(64, (i) => i));

      final receivedFiles = <String>[];
      final receivedSenderPorts = <int?>[];
      var approvalCalls = 0;
      var uploadHttpAttempts = 0;

      final controller = ReceiveController(
        onSenderInfoReceived: (_, __, port, ___) {
          receivedSenderPorts.add(port);
        },
        onApprovalNeeded: (_, __, ___) async {
          approvalCalls++;
          return true;
        },
        onFileReceived: (path) {
          receivedFiles.add(path);
          addTearDown(() async {
            final f = File(path);
            if (await f.parent.exists()) {
              await f.parent.delete(recursive: true);
            }
          });
        },
      );
      addTearDown(controller.dispose);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((HttpRequest request) async {
        final path = request.uri.path;
        if (path == '/api/localsend/v2/info') {
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(controller.handleInfoRequest()));
          await request.response.close();
          return;
        }
        if (path == '/api/localsend/v2/prepare-upload') {
          final raw = await utf8.decoder.bind(request).join();
          final payload = jsonDecode(raw) as Map<String, dynamic>;
          final res = await controller.handlePrepareUpload(
            payload,
            remoteIp: request.connectionInfo?.remoteAddress.address,
            remotePort: request.connectionInfo?.remotePort,
          );
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(res));
          await request.response.close();
          return;
        }
        if (path == '/api/localsend/v2/upload') {
          uploadHttpAttempts++;
          final sid = request.uri.queryParameters['sessionId']!;
          final fid = request.uri.queryParameters['fileId']!;
          final tok = request.uri.queryParameters['token']!;
          if (uploadHttpAttempts == 1) {
            // Simulate token consumed then connection dropped mid-stream.
            await request.drain<void>();
            try {
              await controller.handleFileUpload(
                sid,
                fid,
                tok,
                _FakeUploadRequest(body: const Stream<Uint8List>.empty()),
              );
            } catch (_) {}
            request.response.statusCode = HttpStatus.internalServerError;
            request.response.write(jsonEncode({'error': 'simulated drop'}));
            await request.response.close();
            return;
          }
          final res = await controller.handleFileUpload(sid, fid, tok, request);
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(res));
          await request.response.close();
          return;
        }
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final provider = LocalSendProvider(
        localPort: 53321,
        retryBaseDelay: const Duration(milliseconds: 10),
      );
      addTearDown(provider.dispose);

      final target = Device(
        signalingId: null,
        ip: '127.0.0.1',
        version: '2.1',
        port: server.port,
        https: false,
        fingerprint: 'receiver-fp',
        alias: 'Receiver',
        deviceModel: 'Model',
        deviceType: DeviceType.desktop,
        download: true,
        discoveryMethods: const {},
      );

      final progressReports = <int>[];
      final sid = await provider.startSession(
        target: target,
        files: [sourceFile],
        onProgress: (sent, _) => progressReports.add(sent),
      );

      for (int idx = 1; idx < progressReports.length; idx++) {
        expect(progressReports[idx],
            greaterThanOrEqualTo(progressReports[idx - 1]));
      }
      expect(approvalCalls, 2);
      expect(uploadHttpAttempts, 2);
      expect(receivedSenderPorts, [53321, 53321]);
      expect(receivedFiles, hasLength(1));
      expect(await File(receivedFiles.single).length(), 64);
      expect(provider.getSession(sid)!.status, SessionStatus.finished);
    });

    test(
        'startSession stops retrying immediately when re-prepare is rejected by receiver',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final originalOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = originalOverrides);

      final tempDir = await Directory.systemTemp.createTemp('ls_reject_test_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final sourceFile = File(p.join(tempDir.path, 'backup_payload.zip'));
      await sourceFile.writeAsBytes(List<int>.generate(16, (i) => i));

      var approvalCalls = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((HttpRequest request) async {
        final path = request.uri.path;
        if (path == '/api/localsend/v2/info') {
          request.response.statusCode = HttpStatus.ok;
          request.response.write(jsonEncode({'alias': 'Peer'}));
          await request.response.close();
          return;
        }
        if (path == '/api/localsend/v2/prepare-upload') {
          await request.drain<void>();
          approvalCalls++;
          if (approvalCalls == 1) {
            request.response.statusCode = HttpStatus.ok;
            request.response.write(
              jsonEncode({
                'sessionId': 'remote-s1',
                'files': {'file_0': 'tok-1'},
              }),
            );
          } else {
            request.response.statusCode = HttpStatus.internalServerError;
            request.response.write(jsonEncode({'error': 'Exception: 接收端已拒绝'}));
          }
          await request.response.close();
          return;
        }
        if (path == '/api/localsend/v2/upload') {
          await request.drain<void>();
          request.response.statusCode = HttpStatus.internalServerError;
          request.response.write(jsonEncode({'error': 'transient error'}));
          await request.response.close();
          return;
        }
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final provider = LocalSendProvider(
        retryBaseDelay: const Duration(milliseconds: 10),
      );
      addTearDown(provider.dispose);

      final target = Device(
        signalingId: null,
        ip: '127.0.0.1',
        version: '2.1',
        port: server.port,
        https: false,
        fingerprint: 'receiver-fp',
        alias: 'Receiver',
        deviceModel: 'Model',
        deviceType: DeviceType.desktop,
        download: true,
        discoveryMethods: const {},
      );

      await expectLater(
        provider.startSession(target: target, files: [sourceFile]),
        throwsException,
      );
      expect(approvalCalls, 2);
    });
  });

  group('LocalSend session mutex, IP reservation, and source IP binding', () {
    HttpClient createBoundClient(String sourceIp) {
      final client = HttpClient();
      client.connectionFactory = (
        Uri uri,
        String? proxyHost,
        int? proxyPort,
      ) {
        return Socket.startConnect(
          uri.host,
          uri.port,
          sourceAddress: InternetAddress(sourceIp),
        );
      };
      return client;
    }

    Future<(String trustedHost, String untrustedSourceIp)> resolveDistinctIps(
      int port,
    ) async {
      try {
        final probe = await Socket.connect(
          '127.0.0.1',
          port,
          sourceAddress: InternetAddress('127.0.0.2'),
          timeout: const Duration(seconds: 1),
        );
        await probe.close();
        return ('127.0.0.1', '127.0.0.2');
      } catch (_) {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
        );
        for (final iface in interfaces) {
          for (final addr in iface.addresses) {
            if (!addr.isLoopback) {
              return (addr.address, addr.address);
            }
          }
        }
        return ('127.0.0.1', '127.0.0.2');
      }
    }

    Future<(int, Map<String, dynamic>)> postJson(
      HttpClient client,
      Uri uri,
      Map<String, dynamic> payload,
    ) async {
      final req = await client.postUrl(uri);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(payload));
      final resp = await req.close();
      final text = await utf8.decoder.bind(resp).join();
      final body = text.isEmpty
          ? <String, dynamic>{}
          : (jsonDecode(text) as Map<String, dynamic>);
      return (resp.statusCode, body);
    }

    test(
      'concurrent prepare-upload, send-request, and sync-intent during waiting approval return 409 without issuing tokens or mutating callbacks',
      () async {
        final originalOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = originalOverrides);

        final approvalGate = Completer<bool>();
        final approvalEntered = Completer<String>();
        final senderFingerprints = <String?>[];
        final createdAliases = <String?>[];
        final approvalSessions = <String>[];

        final server = LocalSendServer();
        await server.start(
          port: 0,
          bindAddress: InternetAddress.anyIPv4,
          onSenderInfoReceived: (sid, ip, port, fp) {
            senderFingerprints.add(fp);
          },
          onReceiveSessionCreated: (sid, totalBytes, alias) {
            createdAliases.add(alias);
          },
          onApprovalNeeded: (sid, totalBytes, alias) {
            approvalSessions.add(sid);
            if (!approvalEntered.isCompleted) {
              approvalEntered.complete(sid);
            }
            return approvalGate.future;
          },
        );
        addTearDown(() async {
          if (!approvalGate.isCompleted) {
            approvalGate.complete(false);
          }
          await server.stop();
        });

        final port = server.port;
        final (_, untrustedIp) = await resolveDistinctIps(port);
        final trustedClient = createBoundClient('127.0.0.1');
        final untrustedClient = createBoundClient(untrustedIp);
        addTearDown(() {
          trustedClient.close(force: true);
          untrustedClient.close(force: true);
        });

        final legitFuture = postJson(
          trustedClient,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v2/prepare-upload'),
          {
            'info': {
              'alias': 'TrustedA',
              'fingerprint': 'fp-trusted-a',
              'port': 53317,
            },
            'files': {
              'f1': {
                'id': 'f1',
                'fileName': 'legit.zip',
                'size': 32,
                'fileType': 'application/zip',
              },
            },
          },
        );

        final activeSid = await approvalEntered.future;

        // Concurrent v2 prepare-upload from untrusted IP -> 409 Conflict
        final (prepStatus, prepBody) = await postJson(
          untrustedClient,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v2/prepare-upload'),
          {
            'info': {
              'alias': 'TrustedA',
              'fingerprint': 'fp-attacker-b',
              'port': 53317,
            },
            'files': {
              'evil': {
                'id': 'evil',
                'fileName': 'evil.zip',
                'size': 32,
                'fileType': 'application/zip',
              },
            },
          },
        );
        expect(prepStatus, HttpStatus.conflict);
        expect(prepBody['sessionId'], isNull);
        expect(prepBody['files'], isNull);

        // Concurrent v1 send-request -> 409 Conflict
        final (v1Status, v1Body) = await postJson(
          untrustedClient,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v1/send-request'),
          {
            'info': {'alias': 'AttackerV1', 'fingerprint': 'fp-v1'},
            'files': {
              'evil_v1': {
                'id': 'evil_v1',
                'fileName': 'evil_v1.zip',
                'size': 16,
              },
            },
          },
        );
        expect(v1Status, HttpStatus.conflict);
        expect(v1Body['sessionId'], isNull);
        expect(v1Body['files'], isNull);

        // Concurrent sync-intent -> 409 Conflict
        final (intentStatus, intentBody) = await postJson(
          untrustedClient,
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
          {
            'intentId': 'evil-intent',
            'alias': 'AttackerIntent',
            'fingerprint': 'fp-intent',
          },
        );
        expect(intentStatus, HttpStatus.conflict);
        expect(intentBody['approved'], isNot(isTrue));

        // Verify intruder never triggered sender info, session creation, or approval
        expect(senderFingerprints, ['fp-trusted-a']);
        expect(createdAliases, ['TrustedA']);
        expect(approvalSessions, [activeSid]);

        approvalGate.complete(true);
        final (legitStatus, legitBody) = await legitFuture;
        expect(legitStatus, HttpStatus.ok);
        expect(legitBody['sessionId'], activeSid);
        expect(legitBody['files'], isA<Map<String, dynamic>>());
      },
    );

    test(
      'post-sync-intent peer IP reservation blocks other IPs with 409, blocks cross-IP cancel with 403, releases on same-IP cancel or timeout, and preserves file-level approval',
      () async {
        final originalOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = originalOverrides);

        var fakeNow = DateTime.utc(2026, 12, 5, 12, 0, 0);
        var approvalCalls = 0;

        final server = LocalSendServer(
          nowProvider: () => fakeNow,
          intentReservationTimeout: const Duration(seconds: 30),
        );
        await server.start(
          port: 0,
          bindAddress: InternetAddress.anyIPv4,
          onReceiveSessionCreated: (sid, totalBytes, alias) {},
          onApprovalNeeded: (sid, totalBytes, alias) async {
            approvalCalls++;
            return true;
          },
        );
        addTearDown(server.stop);

        final port = server.port;
        final (_, untrustedIp) = await resolveDistinctIps(port);
        if (untrustedIp == '127.0.0.1') {
          return;
        }
        final trustedClient = createBoundClient('127.0.0.1');
        final untrustedClient = createBoundClient(untrustedIp);
        addTearDown(() {
          trustedClient.close(force: true);
          untrustedClient.close(force: true);
        });

        // 1. Trusted IP gets sync-intent approved -> reserves 127.0.0.1
        final (intentOk, intentResp) = await postJson(
          trustedClient,
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
          {'intentId': 'intent-1', 'alias': 'TrustedPeer'},
        );
        expect(intentOk, HttpStatus.ok);
        expect(intentResp['approved'], isTrue);
        expect(approvalCalls, 1);

        // 2. Other IP gets 409 on prepare-upload and sync-intent, and 403 on sync-intent/cancel
        final (otherPrepStatus, otherPrepBody) = await postJson(
          untrustedClient,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v2/prepare-upload'),
          {
            'info': {'alias': 'Intruder'},
            'files': {
              'f': {
                'id': 'f',
                'fileName': 'x.zip',
                'size': 8,
                'fileType': 'application/zip',
              },
            },
          },
        );
        expect(otherPrepStatus, HttpStatus.conflict);
        expect(otherPrepBody['files'], isNull);

        final (otherIntentStatus, _) = await postJson(
          untrustedClient,
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
          {'intentId': 'intent-intruder', 'alias': 'Intruder'},
        );
        expect(otherIntentStatus, HttpStatus.conflict);

        final (crossCancelStatus, _) = await postJson(
          untrustedClient,
          Uri.parse(
            'http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent/cancel',
          ),
          {'intentId': 'intent-1'},
        );
        expect(crossCancelStatus, HttpStatus.forbidden);

        // 3. Same-IP prepare-upload succeeds AND still runs onApprovalNeeded
        final (samePrepStatus, samePrepBody) = await postJson(
          trustedClient,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v2/prepare-upload'),
          {
            'info': {'alias': 'TrustedPeer'},
            'files': {
              'f1': {
                'id': 'f1',
                'fileName': 'ok.zip',
                'size': 4,
                'fileType': 'application/zip',
              },
            },
          },
        );
        expect(samePrepStatus, HttpStatus.ok);
        expect(approvalCalls, 2);

        // Cancel that session cleanly from trustedClient
        final sid1 = samePrepBody['sessionId'] as String;
        final cancelReq = await trustedClient.postUrl(
          Uri.parse(
            'http://127.0.0.1:$port/api/localsend/v2/cancel?sessionId=$sid1',
          ),
        );
        final cancelResp = await cancelReq.close();
        await cancelResp.drain<void>();
        expect(cancelResp.statusCode, HttpStatus.ok);

        // 4. Re-reserve via sync-intent, verify same-IP cancel clears reservation, then verify timeout clears reservation
        final (intent2Status, _) = await postJson(
          trustedClient,
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
          {'intentId': 'intent-2', 'alias': 'TrustedPeer'},
        );
        expect(intent2Status, HttpStatus.ok);

        final (sameCancelStatus, _) = await postJson(
          trustedClient,
          Uri.parse(
            'http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent/cancel',
          ),
          {'intentId': 'intent-2'},
        );
        expect(sameCancelStatus, HttpStatus.ok);

        // Re-reserve via intent-3, then advance clock past 30s timeout
        final (intent3Status, _) = await postJson(
          trustedClient,
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
          {'intentId': 'intent-3', 'alias': 'TrustedPeer'},
        );
        expect(intent3Status, HttpStatus.ok);

        fakeNow = fakeNow.add(const Duration(seconds: 31));
        final (afterTimeoutStatus, afterTimeoutBody) = await postJson(
          untrustedClient,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v2/prepare-upload'),
          {
            'info': {'alias': 'LegitSecondPeer'},
            'files': {
              'f2': {
                'id': 'f2',
                'fileName': 'peer2.zip',
                'size': 4,
                'fileType': 'application/zip',
              },
            },
          },
        );
        expect(afterTimeoutStatus, HttpStatus.ok);
        expect(afterTimeoutBody['sessionId'], isNotNull);
      },
    );

    test(
      'upload (/v2/upload, /v1/send) and /v2/cancel reject mismatched source IP with 403 without consuming single-use fileTokens',
      () async {
        final originalOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = originalOverrides);

        final receivedSessionFiles = <(String, String)>[];
        final server = LocalSendServer();
        await server.start(
          port: 0,
          bindAddress: InternetAddress.anyIPv4,
          onApprovalNeeded: (_, __, ___) async => true,
          onSessionFileReceived: (sid, path) {
            receivedSessionFiles.add((sid, path));
            addTearDown(() async {
              final f = File(path);
              if (await f.parent.exists()) {
                await f.parent.delete(recursive: true);
              }
            });
          },
        );
        addTearDown(server.stop);

        final port = server.port;
        final (_, untrustedIp) = await resolveDistinctIps(port);
        if (untrustedIp == '127.0.0.1') {
          return;
        }
        final trustedClient = createBoundClient('127.0.0.1');
        final untrustedClient = createBoundClient(untrustedIp);
        addTearDown(() {
          trustedClient.close(force: true);
          untrustedClient.close(force: true);
        });

        final (prepStatus, prepBody) = await postJson(
          trustedClient,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v2/prepare-upload'),
          {
            'info': {'alias': 'OwnerDevice', 'fingerprint': 'fp-owner'},
            'files': {
              'f1': {
                'id': 'f1',
                'fileName': 'sync.zip',
                'size': 4,
                'fileType': 'application/zip',
              },
            },
          },
        );
        expect(prepStatus, HttpStatus.ok);
        final sid = prepBody['sessionId'] as String;
        final tok = (prepBody['files'] as Map<String, dynamic>)['f1'] as String;

        // Cross-IP v2 upload attempt -> 403 Forbidden, token NOT consumed
        final v2AttackReq = await untrustedClient.postUrl(
          Uri.parse(
            'http://127.0.0.1:$port/api/localsend/v2/upload'
            '?sessionId=$sid&fileId=f1&token=$tok',
          ),
        );
        v2AttackReq.add(const [6, 6, 6, 6]);
        final v2AttackResp = await v2AttackReq.close();
        await v2AttackResp.drain<void>();
        expect(v2AttackResp.statusCode, HttpStatus.forbidden);

        // Cross-IP v1 send attempt -> 403 Forbidden, token STILL NOT consumed
        final v1AttackReq = await untrustedClient.postUrl(
          Uri.parse(
            'http://127.0.0.1:$port/api/localsend/v1/send'
            '?sessionId=$sid&fileId=f1&token=$tok',
          ),
        );
        v1AttackReq.add(const [7, 7, 7, 7]);
        final v1AttackResp = await v1AttackReq.close();
        await v1AttackResp.drain<void>();
        expect(v1AttackResp.statusCode, HttpStatus.forbidden);

        // Cross-IP v2 cancel attempt -> 403 Forbidden, session stays alive
        final cancelAttackReq = await untrustedClient.postUrl(
          Uri.parse(
            'http://127.0.0.1:$port/api/localsend/v2/cancel?sessionId=$sid',
          ),
        );
        final cancelAttackResp = await cancelAttackReq.close();
        await cancelAttackResp.drain<void>();
        expect(cancelAttackResp.statusCode, HttpStatus.forbidden);
        expect(server.receiveController.getSession(sid)!.status,
            SessionStatus.sending);

        // Legitimate owner IP now uploads with original single-use token -> 200 OK
        final legitUploadReq = await trustedClient.postUrl(
          Uri.parse(
            'http://127.0.0.1:$port/api/localsend/v2/upload'
            '?sessionId=$sid&fileId=f1&token=$tok',
          ),
        );
        legitUploadReq.add(const [1, 2, 3, 4]);
        final legitUploadResp = await legitUploadReq.close();
        await legitUploadResp.drain<void>();
        expect(legitUploadResp.statusCode, HttpStatus.ok);
        expect(receivedSessionFiles, hasLength(1));
        expect(receivedSessionFiles.single.$1, sid);
      },
    );

    test(
      '/v2/cancel and /v1/cancel invoke onApprovalCancelled only while waiting and onSessionFailed otherwise',
      () async {
        final originalOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = originalOverrides);

        final approvalCancelledIds = <String>[];
        final sessionFailedIds = <String>[];
        Completer<bool>? pendingApprovalGate;
        final waitingEntered = Completer<String>();

        final server = LocalSendServer();
        await server.start(
          port: 0,
          bindAddress: InternetAddress.loopbackIPv4,
          onApprovalCancelled: approvalCancelledIds.add,
          onSessionFailed: sessionFailedIds.add,
          onApprovalNeeded: (sid, _, __) {
            final gate = pendingApprovalGate;
            if (gate != null) {
              if (!waitingEntered.isCompleted) {
                waitingEntered.complete(sid);
              }
              return gate.future;
            }
            return Future.value(true);
          },
        );
        addTearDown(() async {
          final gate = pendingApprovalGate;
          if (gate != null && !gate.isCompleted) {
            gate.complete(false);
          }
          await server.stop();
        });

        final client = createBoundClient('127.0.0.1');
        addTearDown(() => client.close(force: true));
        final port = server.port;

        // 1) Session in waiting status -> /v2/cancel triggers onApprovalCancelled
        pendingApprovalGate = Completer<bool>();
        final waitingPrepFuture = postJson(
          client,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v2/prepare-upload'),
          {
            'info': {'alias': 'WaitingSender', 'fingerprint': 'fp-wait'},
            'files': {
              'f1': {
                'id': 'f1',
                'fileName': 'wait.zip',
                'size': 4,
                'fileType': 'application/zip',
              },
            },
          },
        );
        final waitingSid = await waitingEntered.future;
        final (cancelWaitStatus, _) = await postJson(
          client,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v2/cancel'),
          {'sessionId': waitingSid},
        );
        expect(cancelWaitStatus, HttpStatus.ok);
        expect(approvalCancelledIds, [waitingSid]);
        expect(sessionFailedIds, isEmpty);
        pendingApprovalGate.complete(false);
        await waitingPrepFuture;

        // 2) Already-approved session (sending) -> /v1/cancel triggers onSessionFailed, NOT onApprovalCancelled
        pendingApprovalGate = null;
        final (approvedStatus, approvedBody) = await postJson(
          client,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v2/prepare-upload'),
          {
            'info': {'alias': 'ApprovedSender', 'fingerprint': 'fp-ok'},
            'files': {
              'f1': {
                'id': 'f1',
                'fileName': 'ok.zip',
                'size': 4,
                'fileType': 'application/zip',
              },
            },
          },
        );
        expect(approvedStatus, HttpStatus.ok);
        final sendingSid = approvedBody['sessionId'] as String;

        final (cancelSendingStatus, _) = await postJson(
          client,
          Uri.parse('http://127.0.0.1:$port/api/localsend/v1/cancel'),
          {'sessionId': sendingSid},
        );
        expect(cancelSendingStatus, HttpStatus.ok);
        expect(approvalCancelledIds, [waitingSid]);
        expect(sessionFailedIds, [sendingSid]);
      },
    );

    test(
      'sync-intent in-flight guard allows same-peer retry supersede and expires stale intents while rejecting other peers with 409',
      () async {
        final originalOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = originalOverrides);

        var fakeNow = DateTime.utc(2026, 12, 5, 14, 0, 0);
        final approvalWaiters = <String, Completer<bool>>{};
        final supersededIntents = <String>[];

        final server = LocalSendServer(
          nowProvider: () => fakeNow,
          intentApprovalTimeout: const Duration(seconds: 45),
        );
        await server.start(
          port: 0,
          bindAddress: InternetAddress.anyIPv4,
          onReceiveSessionCreated: (_, __, ___) {},
          onIntentSuperseded: (intentId) {
            supersededIntents.add(intentId);
            final waiter = approvalWaiters.remove(intentId);
            if (waiter != null && !waiter.isCompleted) {
              waiter.complete(false);
            }
          },
          onApprovalNeeded: (sid, _, __) {
            final completer = Completer<bool>();
            approvalWaiters[sid] = completer;
            return completer.future;
          },
        );
        addTearDown(() async {
          for (final w in approvalWaiters.values) {
            if (!w.isCompleted) w.complete(false);
          }
          await server.stop();
        });

        final port = server.port;
        final (_, otherIp) = await resolveDistinctIps(port);
        final peerAClient = createBoundClient('127.0.0.1');
        final peerBClient = createBoundClient(otherIp);
        addTearDown(() {
          peerAClient.close(force: true);
          peerBClient.close(force: true);
        });

        // 1) Peer A starts intent-1 (stays pending in onApprovalNeeded)
        final intent1Future = postJson(
          peerAClient,
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
          {
            'intentId': 'intent-peer-a-1',
            'alias': 'PeerA',
            'fingerprint': 'fp-peer-a',
          },
        );
        while (!approvalWaiters.containsKey('intent-peer-a-1')) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }

        // 2) Different peer B (different fingerprint/IP) is rejected with 409 Conflict
        final (peerBStatus, _) = await postJson(
          peerBClient,
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
          {
            'intentId': 'intent-peer-b',
            'alias': 'PeerB',
            'fingerprint': 'fp-peer-b',
          },
        );
        expect(peerBStatus, HttpStatus.conflict);

        // 3) Same peer A retries with intent-2 -> supersedes intent-1 without 409
        final intent2Future = postJson(
          peerAClient,
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
          {
            'intentId': 'intent-peer-a-2',
            'alias': 'PeerA',
            'fingerprint': 'fp-peer-a',
          },
        );
        while (!approvalWaiters.containsKey('intent-peer-a-2')) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(supersededIntents, ['intent-peer-a-1']);
        final (intent1Status, intent1Body) = await intent1Future;
        expect(intent1Status, HttpStatus.ok);
        expect(intent1Body['approved'], isFalse);

        // 4) Advance clock past intentApprovalTimeout -> stale intent-2 expires so Peer B can proceed
        fakeNow = fakeNow.add(const Duration(seconds: 46));
        final peerBAfterExpiryFuture = postJson(
          peerBClient,
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
          {
            'intentId': 'intent-peer-b-after-expiry',
            'alias': 'PeerB',
            'fingerprint': 'fp-peer-b',
          },
        );
        while (!approvalWaiters.containsKey('intent-peer-b-after-expiry')) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(supersededIntents, ['intent-peer-a-1', 'intent-peer-a-2']);
        await intent2Future;

        approvalWaiters.remove('intent-peer-b-after-expiry')!.complete(true);
        final (peerBOkStatus, peerBOkBody) = await peerBAfterExpiryFuture;
        expect(peerBOkStatus, HttpStatus.ok);
        expect(peerBOkBody['approved'], isTrue);
      },
    );
  });
}
