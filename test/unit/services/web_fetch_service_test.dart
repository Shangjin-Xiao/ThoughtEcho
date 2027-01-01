import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:html2md/html2md.dart' as html2md;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:thoughtecho/services/web_fetch_service.dart';

void main() {
  group('WebFetchService', () {
    late WebFetchService service;

    setUp(() {
      service = WebFetchService();
    });

    group('Redirect response bodies', () {
      for (final scenario in [
        for (final status in [301, 302, 303, 307, 308])
          (status: status, location: '/article', error: null),
        (status: 302, location: null, error: '缺少 Location'),
        (status: 302, location: '   ', error: '缺少 Location'),
        (
          status: 302,
          location: 'http://127.0.0.1/private',
          error: '安全限制',
        ),
      ]) {
        test('${scenario.status} ${scenario.location} skips gzip decoding',
            () async {
          var compressedBytesRead = 0;
          var cancelled = false;
          final redirectBody = StreamController<List<int>>(
            onCancel: () => cancelled = true,
          );
          // Model the native client's lazy gzip decoding of a large body.
          redirectBody.add(gzip.encode(List<int>.filled(4 * 1024 * 1024, 65)));
          unawaited(redirectBody.close());
          final requestedUrls = <Uri>[];
          final client = MockClient.streaming((request, body) async {
            await body.toBytes();
            requestedUrls.add(request.url);
            if (request.url.path == '/start') {
              return http.StreamedResponse(
                redirectBody.stream.map((chunk) {
                  compressedBytesRead += chunk.length;
                  return chunk;
                }).transform(gzip.decoder),
                scenario.status,
                headers: {
                  if (scenario.location != null) 'location': scenario.location!,
                  'content-encoding': 'gzip',
                },
              );
            }
            return http.StreamedResponse(
              Stream.value(utf8.encode('<p>Fetched article</p>')),
              200,
              headers: {'content-type': 'text/html; charset=utf-8'},
            );
          });
          addTearDown(client.close);

          final result = http.runWithClient(
            () => service.fetchText('http://203.0.113.1/start'),
            () => client,
          );
          if (scenario.error == null) {
            expect(await result, 'Fetched article');
            expect(requestedUrls, [
              Uri.parse('http://203.0.113.1/start'),
              Uri.parse('http://203.0.113.1/article'),
            ]);
          } else {
            await expectLater(
                result,
                throwsA(predicate<Object>(
                  (error) => error.toString().contains(scenario.error!),
                )));
            expect(requestedUrls, hasLength(1));
          }
          expect(cancelled, isTrue);
          expect(compressedBytesRead, 0,
              reason: 'Unused redirect bodies must not reach the gzip decoder');
        });
      }
    });

    group('SSRF Protection', () {
      final blockedUrls = [
        'http://localhost:8080',
        'https://127.0.0.1/admin',
        'http://10.0.0.1/metadata',
        'https://192.168.1.1/config',
        'http://172.16.0.1/',
        'http://169.254.169.254/latest/meta-data',
        'http://0.0.0.0/',
        'http://100.64.0.1/',
        'http://[::1]/',
        'http://[::]/',
        'http://[fe80::1]/',
        'http://[::ffff:192.168.1.1]/',
        'http://224.0.0.1/',
        'http://[ff02::1]/',
      ];

      for (final url in blockedUrls) {
        test('fetchText throws Exception for $url', () async {
          expect(
            () => service.fetchText(url),
            throwsA(isA<Exception>().having(
              (e) => e.toString(),
              'message',
              contains('安全限制：不允许访问本地或私有网络地址'),
            )),
          );
        });

        test('extractMetadata throws Exception for $url', () async {
          expect(
            () => service.extractMetadata(url),
            throwsA(isA<Exception>().having(
              (e) => e.toString(),
              'message',
              contains('安全限制：不允许访问本地或私有网络地址'),
            )),
          );
        });

        test('isUrlAccessible returns false for $url', () async {
          final isAccessible = await service.isUrlAccessible(url);
          expect(isAccessible, isFalse);
        });
      }

      test('preserves markdown structure and caches successful fetches',
          () async {
        var requestCount = 0;
        const markdown = '# 用户手册\n\n## 6. 设备同步\n\n- 局域网同步\n- WebDAV\n';
        final client = MockClient.streaming((request, body) async {
          await body.toBytes();
          requestCount++;
          return http.StreamedResponse(
            Stream.value(utf8.encode(markdown)),
            200,
            headers: {'content-type': 'text/plain; charset=utf-8'},
          );
        });
        addTearDown(client.close);

        final first = await http.runWithClient(
          () => service.fetchText('http://203.0.113.1/USER_MANUAL.md'),
          () => client,
        );
        final second = await http.runWithClient(
          () => service.fetchText('http://203.0.113.1/USER_MANUAL.md'),
          () => client,
        );

        expect(first, contains('## 6. 设备同步'));
        expect(first, contains('- 局域网同步'));
        expect(second, equals(first));
        expect(requestCount, equals(1));
      });

      test('throws Exception for non-http/https url', () async {
        expect(
          () => service.fetchText('ftp://example.com'),
          throwsA(isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('URL 格式无效'),
          )),
        );
      });
    });

    group('HTML Conversion & Decoding', () {
      test(
        'strips all 7 noise tags and matches legacy double-parse Markdown output verbatim',
        () async {
          const sampleHtml = '''
<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <title>示例文章标题</title>
  <style>.hidden { display: none; } body { color: #222; }</style>
  <script>window.__tracking = "SCRIPT_NOISE_TOKEN";</script>
</head>
<body>
  <header>
    <div class="brand">HEADER_NOISE_TOKEN</div>
    <nav>
      <a href="/home">NAV_NOISE_TOKEN</a>
      <a href="/about">NAV_LINK_TWO</a>
    </nav>
  </header>
  <main>
    <h1>核心技术文档</h1>
    <p>第一段包含   多个空格   以及 <a href="https://example.com/guide">参考链接</a> 与 <strong>加粗重点</strong>。</p>
    <h2>功能特性列表</h2>
    <ul>
      <li>支持 Markdown 标题层级</li>
      <li>保留列表与代码块结构</li>
    </ul>
    <ol>
      <li>第一步：抓取字节流</li>
      <li>第二步：后台 Isolate 解析</li>
    </ol>
    <blockquote>
      <p>这是一段引用文本。</p>
    </blockquote>
    <pre><code>final answer = 42;\nprint(answer);</code></pre>
    <img src="https://example.com/banner.png" alt="IMG_NOISE_TOKEN" />
    <noscript>NOSCRIPT_NOISE_TOKEN</noscript>
    <iframe src="https://example.com/embed">IFRAME_NOISE_TOKEN</iframe>
  </main>
  <footer>
    <p>FOOTER_NOISE_TOKEN</p>
  </footer>
</body>
</html>
''';

          // 基线逻辑：先 7 轮 querySelectorAll 移除噪声并序列化 outerHtml，再交由 html2md 二次解析
          final legacyDoc = html_parser.parse(sampleHtml);
          for (final tag in const [
            'script',
            'style',
            'noscript',
            'nav',
            'footer',
            'header',
            'iframe',
          ]) {
            legacyDoc.querySelectorAll(tag).forEach((e) => e.remove());
          }
          final legacyMarkdown = html2md
              .convert(
                legacyDoc.outerHtml,
                styleOptions: {'headingStyle': 'atx'},
                ignore: ['img'],
              )
              .replaceAll(RegExp(r'\n{3,}'), '\n\n')
              .replaceAll(RegExp(r' +'), ' ')
              .trim();

          final client = MockClient.streaming((request, body) async {
            await body.toBytes();
            return http.StreamedResponse(
              Stream.value(utf8.encode(sampleHtml)),
              200,
              headers: {'content-type': 'text/html; charset=utf-8'},
            );
          });
          addTearDown(client.close);

          final result = await http.runWithClient(
            () => service.fetchText('http://203.0.113.1/rich-article.html'),
            () => client,
          );

          expect(result, equals(legacyMarkdown));
          expect(result, contains('# 核心技术文档'));
          expect(result, contains('## 功能特性列表'));
          expect(result, contains('[参考链接](https://example.com/guide)'));
          expect(result, contains('final answer = 42;'));
          for (final noiseToken in const [
            'SCRIPT_NOISE_TOKEN',
            'HEADER_NOISE_TOKEN',
            'NAV_NOISE_TOKEN',
            'NOSCRIPT_NOISE_TOKEN',
            'IFRAME_NOISE_TOKEN',
            'FOOTER_NOISE_TOKEN',
            'IMG_NOISE_TOKEN',
            'display: none',
          ]) {
            expect(result, isNot(contains(noiseToken)));
          }
        },
      );

      test('decodes non-UTF-8 charset responses using declared charset',
          () async {
        final latin1Bytes = latin1.encode(
          '<html><body><h1>Caf\u00e9</h1><p>Na\u00efve r\u00e9sum\u00e9</p></body></html>',
        );
        final client = MockClient.streaming((request, body) async {
          await body.toBytes();
          return http.StreamedResponse(
            Stream.value(latin1Bytes),
            200,
            headers: {'content-type': 'text/html; charset=iso-8859-1'},
          );
        });
        addTearDown(client.close);

        final result = await http.runWithClient(
          () => service.fetchText('http://203.0.113.1/latin1.html'),
          () => client,
        );

        expect(result, contains('# Caf\u00e9'));
        expect(result, contains('Na\u00efve r\u00e9sum\u00e9'));
      });

      test('tolerates malformed UTF-8 bytes when charset is omitted', () async {
        final malformedBytes = <int>[
          ...utf8.encode('<p>Hello '),
          0xFF,
          0xFE,
          ...utf8.encode(' World</p>'),
        ];
        final client = MockClient.streaming((request, body) async {
          await body.toBytes();
          return http.StreamedResponse(
            Stream.value(malformedBytes),
            200,
            headers: {'content-type': 'text/html'},
          );
        });
        addTearDown(client.close);

        final result = await http.runWithClient(
          () => service.fetchText('http://203.0.113.1/malformed.html'),
          () => client,
        );

        expect(result, contains('Hello'));
        expect(result, contains('World'));
      });

      test('handles empty response bodies without failing or caching',
          () async {
        var requestCount = 0;
        final client = MockClient.streaming((request, body) async {
          await body.toBytes();
          requestCount++;
          return http.StreamedResponse(
            const Stream<List<int>>.empty(),
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        });
        addTearDown(client.close);

        final first = await http.runWithClient(
          () => service.fetchText('http://203.0.113.1/empty.html'),
          () => client,
        );
        final second = await http.runWithClient(
          () => service.fetchText('http://203.0.113.1/empty.html'),
          () => client,
        );

        expect(first, isEmpty);
        expect(second, isEmpty);
        expect(requestCount, equals(2));
      });
    });

    group('Size Limit Boundary (2 MiB)', () {
      const twoMiB = 2 * 1024 * 1024;

      test('accepts response at exact 2 MiB boundary', () async {
        final payload = Uint8List(twoMiB)..fillRange(0, twoMiB, 0x61); // 'a'
        final client = MockClient.streaming((request, body) async {
          await body.toBytes();
          return http.StreamedResponse(
            Stream.value(payload),
            200,
            contentLength: payload.length,
            headers: {'content-type': 'text/plain; charset=utf-8'},
          );
        });
        addTearDown(client.close);

        final result = await http.runWithClient(
          () => service.fetchText('http://203.0.113.1/exact-2mb.txt'),
          () => client,
        );

        expect(result.length, equals(twoMiB));
      });

      test('rejects response exceeding 2 MiB via content-length header',
          () async {
        final client = MockClient.streaming((request, body) async {
          await body.toBytes();
          return http.StreamedResponse(
            const Stream<List<int>>.empty(),
            200,
            contentLength: twoMiB + 1,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        });
        addTearDown(client.close);

        await expectLater(
          http.runWithClient(
            () => service.fetchText('http://203.0.113.1/too-big-header.html'),
            () => client,
          ),
          throwsA(isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('网页内容超出大小限制 (最大 2MB)'),
          )),
        );
      });

      test('rejects chunked response exceeding 2 MiB during streaming',
          () async {
        final chunk = Uint8List(512 * 1024)..fillRange(0, 512 * 1024, 0x62);
        final client = MockClient.streaming((request, body) async {
          await body.toBytes();
          return http.StreamedResponse(
            Stream.fromIterable([chunk, chunk, chunk, chunk, Uint8List(1)]),
            200,
            headers: {'content-type': 'text/plain; charset=utf-8'},
          );
        });
        addTearDown(client.close);

        await expectLater(
          http.runWithClient(
            () => service.fetchText('http://203.0.113.1/too-big-stream.txt'),
            () => client,
          ),
          throwsA(isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('网页内容超出大小限制 (最大 2MB)'),
          )),
        );
      });
    });

    group('extractMetadata', () {
      test('extracts title, description, and og:image in background isolate',
          () async {
        const html = '''
<!DOCTYPE html>
<html>
<head>
  <title>文档标题</title>
  <meta name="description" content="页面摘要描述" />
  <meta property="og:image" content="https://example.com/cover.png" />
</head>
<body><p>正文内容</p></body>
</html>
''';
        final client = MockClient.streaming((request, body) async {
          await body.toBytes();
          return http.StreamedResponse(
            Stream.value(utf8.encode(html)),
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        });
        addTearDown(client.close);

        const url = 'http://203.0.113.1/meta.html';
        final meta = await http.runWithClient(
          () => service.extractMetadata(url),
          () => client,
        );

        expect(
            meta,
            equals({
              'title': '文档标题',
              'description': '页面摘要描述',
              'image': 'https://example.com/cover.png',
              'url': url,
            }));
      });

      test('falls back to OpenGraph tags and handles empty body', () async {
        const ogHtml = '''
<!DOCTYPE html>
<html>
<head>
  <meta property="og:title" content="OG 标题" />
  <meta property="og:description" content="OG 描述" />
</head>
<body></body>
</html>
''';
        final client = MockClient.streaming((request, body) async {
          await body.toBytes();
          if (request.url.path == '/empty-meta') {
            return http.StreamedResponse(
              const Stream<List<int>>.empty(),
              200,
              headers: {'content-type': 'text/html; charset=utf-8'},
            );
          }
          return http.StreamedResponse(
            Stream.value(utf8.encode(ogHtml)),
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        });
        addTearDown(client.close);

        final ogMeta = await http.runWithClient(
          () => service.extractMetadata('http://203.0.113.1/og-meta'),
          () => client,
        );
        expect(ogMeta['title'], equals('OG 标题'));
        expect(ogMeta['description'], equals('OG 描述'));
        expect(ogMeta['image'], isNull);

        final title = await http.runWithClient(
          () => service.getPageTitle('http://203.0.113.1/og-meta'),
          () => client,
        );
        expect(title, equals('OG 标题'));

        final emptyMeta = await http.runWithClient(
          () => service.extractMetadata('http://203.0.113.1/empty-meta'),
          () => client,
        );
        expect(
            emptyMeta,
            equals({
              'title': null,
              'description': null,
              'image': null,
              'url': 'http://203.0.113.1/empty-meta',
            }));
      });
    });

    group('Main Isolate Non-Blocking Regression', () {
      test(
        'keeps main isolate event loop responsive while converting ~1.2 MiB rich HTML',
        () async {
          // 预热后台 Isolate 通道，避免首次启动抖动干扰主线程阻塞测量
          final warmupClient = MockClient.streaming((request, body) async {
            await body.toBytes();
            return http.StreamedResponse(
              Stream.value(utf8.encode('<h1>Warmup</h1><p>ready</p>')),
              200,
              headers: {'content-type': 'text/html; charset=utf-8'},
            );
          });
          addTearDown(warmupClient.close);
          await http.runWithClient(
            () => service.fetchText('http://203.0.113.1/warmup.html'),
            () => warmupClient,
          );

          // 构造约 1.2 MiB 的合成富 HTML 页面（含大量脚本/样式噪声与 120 个富结构段落）
          final sb = StringBuffer()
            ..writeln('<!DOCTYPE html><html><head><title>Large Page</title>')
            ..writeln(
                '<style>${'.unused-rule { margin: 8px; padding: 4px; }\n' * 9000}</style>')
            ..writeln(
                '<script>${'var __bundlePayload = "ignored_js_blob_data";\n' * 9000}</script>')
            ..writeln('</head><body>')
            ..writeln('<header><nav><a href="/nav">NAV_ITEM</a></nav></header>')
            ..writeln('<main><h1>Large Synthetic Article</h1>');
          final longParagraph =
              'Structured prose content for isolate offload regression test. ' *
                  40;
          for (var i = 1; i <= 120; i++) {
            sb.writeln('''
<section>
  <h2>Section $i</h2>
  <p>$longParagraph <a href="https://example.com/s/$i">Link $i</a></p>
  <ul>
    <li>Point $i.1</li>
    <li>Point $i.2</li>
  </ul>
  <pre><code>final step$i = $i + 1;</code></pre>
  <script>window.__inline_$i = "noise";</script>
  <noscript>No script $i</noscript>
  <iframe src="https://example.com/frame/$i">frame</iframe>
</section>''');
          }
          sb
            ..writeln('</main><footer><p>Footer Notice</p></footer>')
            ..writeln('</body></html>');

          final payload = Uint8List.fromList(utf8.encode(sb.toString()));
          expect(payload.length, greaterThan(1024 * 1024));
          expect(payload.length, lessThan(2 * 1024 * 1024));

          final chunks = <Uint8List>[];
          const chunkSize = 64 * 1024;
          for (var i = 0; i < payload.length; i += chunkSize) {
            final end = (i + chunkSize < payload.length)
                ? i + chunkSize
                : payload.length;
            chunks.add(Uint8List.sublistView(payload, i, end));
          }

          final client = MockClient.streaming((request, body) async {
            await body.toBytes();
            return http.StreamedResponse(
              Stream.fromIterable(chunks),
              200,
              contentLength: payload.length,
              headers: {'content-type': 'text/html; charset=utf-8'},
            );
          });
          addTearDown(client.close);

          final tickStopwatch = Stopwatch()..start();
          var lastTickUs = 0;
          var maxTickGapUs = 0;
          var tickCount = 0;
          final timer = Timer.periodic(const Duration(milliseconds: 5), (_) {
            final nowUs = tickStopwatch.elapsedMicroseconds;
            final gapUs = nowUs - lastTickUs;
            if (gapUs > maxTickGapUs) {
              maxTickGapUs = gapUs;
            }
            lastTickUs = nowUs;
            tickCount++;
          });

          final fetchStopwatch = Stopwatch()..start();
          final result = await http.runWithClient(
            () => service.fetchText('http://203.0.113.1/large-rich.html'),
            () => client,
          );
          fetchStopwatch.stop();
          final finalGapUs = tickStopwatch.elapsedMicroseconds - lastTickUs;
          if (finalGapUs > maxTickGapUs) {
            maxTickGapUs = finalGapUs;
          }
          timer.cancel();

          final maxTickLagMs =
              (maxTickGapUs / 1000.0 - 5.0).clamp(0.0, double.infinity);

          expect(result, contains('# Large Synthetic Article'));
          expect(result, contains('## Section 120'));
          expect(result, isNot(contains('ignored_js_blob_data')));
          expect(result, isNot(contains('NAV_ITEM')));
          expect(result, isNot(contains('Footer Notice')));
          // 主 Isolate 在后台解析期间必须持续响应事件循环定时器，不得出现长时间同步阻塞
          expect(
            tickCount,
            greaterThanOrEqualTo(5),
            reason:
                'Expected main isolate timer ticks during ${fetchStopwatch.elapsedMilliseconds}ms fetchText, got $tickCount',
          );
          expect(
            maxTickLagMs,
            lessThan(50.0),
            reason:
                'Main isolate event loop stalled for ${maxTickLagMs.toStringAsFixed(1)}ms during ${fetchStopwatch.elapsedMilliseconds}ms fetchText',
          );
        },
      );
    });
  });
}
