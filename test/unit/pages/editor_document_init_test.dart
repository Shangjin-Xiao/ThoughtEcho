import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/pages/note_full_editor_page.dart';

void main() {
  group('NoteFullEditorPage.parseAndValidateDeltaJson', () {
    test('合法 List Delta 仅执行一次解码并原样返回操作列表', () {
      final deltaJson = jsonEncode([
        {'insert': '第一段正文'},
        {
          'insert': '加粗内容',
          'attributes': {'bold': true},
        },
        {'insert': '\n'},
      ]);

      int decodeCalls = 0;
      final result = NoteFullEditorPage.parseAndValidateDeltaJson(
        deltaJson,
        decoder: (source) {
          decodeCalls += 1;
          return jsonDecode(source);
        },
      );

      expect(decodeCalls, 1);
      expect(result, isA<List<dynamic>>());
      expect((result as List<dynamic>).length, 3);
      expect(result.first['insert'], '第一段正文');
    });

    test('支持包含 retain 与 delete 的合法 Delta 操作节点', () {
      final deltaJson = jsonEncode([
        {'retain': 5},
        {'delete': 2},
        {'insert': '补丁\n'},
      ]);

      int decodeCalls = 0;
      final result = NoteFullEditorPage.parseAndValidateDeltaJson(
        deltaJson,
        decoder: (source) {
          decodeCalls += 1;
          return jsonDecode(source);
        },
      );

      expect(decodeCalls, 1);
      expect(result, isA<List<dynamic>>());
      expect((result as List<dynamic>).length, 3);
    });

    test('空字符串与纯空白字符串直接抛出 FormatException 且不调用解码器', () {
      int decodeCalls = 0;
      dynamic countingDecoder(String source) {
        decodeCalls += 1;
        return jsonDecode(source);
      }

      for (final blank in ['', '   ', '\n\t  ']) {
        expect(
          () => NoteFullEditorPage.parseAndValidateDeltaJson(
            blank,
            decoder: countingDecoder,
          ),
          throwsA(isA<FormatException>()),
        );
      }
      expect(decodeCalls, 0);
    });

    test('非法 JSON 仅调用一次解码器并抛出 FormatException', () {
      int decodeCalls = 0;
      expect(
        () => NoteFullEditorPage.parseAndValidateDeltaJson(
          '[{"insert": "未闭合',
          decoder: (source) {
            decodeCalls += 1;
            return jsonDecode(source);
          },
        ),
        throwsA(isA<FormatException>()),
      );
      expect(decodeCalls, 1);
    });

    test('缺失 insert/retain/delete 的畸形操作节点抛出 FormatException', () {
      final malformedDelta = jsonEncode([
        {'insert': '正常节点\n'},
        {
          'attributes': {'bold': true},
        },
      ]);

      int decodeCalls = 0;
      expect(
        () => NoteFullEditorPage.parseAndValidateDeltaJson(
          malformedDelta,
          decoder: (source) {
            decodeCalls += 1;
            return jsonDecode(source);
          },
        ),
        throwsA(isA<FormatException>()),
      );
      expect(decodeCalls, 1);
    });

    test('数组元素非 Map 或顶层非 List/Map 抛出 FormatException', () {
      for (final invalid in ['[123]', '["text"]', '123', 'true', '"str"']) {
        expect(
          () => NoteFullEditorPage.parseAndValidateDeltaJson(invalid),
          throwsA(isA<FormatException>()),
        );
      }
    });

    test('顶层 Map 包装格式保持既有 ops 校验判定', () {
      final wrappedOps = jsonEncode({
        'ops': [
          {'insert': '历史包装数据\n'},
        ],
      });

      int decodeCalls = 0;
      final parsed = NoteFullEditorPage.parseAndValidateDeltaJson(
        wrappedOps,
        decoder: (source) {
          decodeCalls += 1;
          return jsonDecode(source);
        },
      );
      expect(decodeCalls, 1);
      expect(parsed, isA<Map<String, dynamic>>());
      expect((parsed as Map<String, dynamic>)['ops'], isA<List<dynamic>>());

      expect(
        () => NoteFullEditorPage.parseAndValidateDeltaJson('{"ops": "bad"}'),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => NoteFullEditorPage.parseAndValidateDeltaJson('{"other": []}'),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('NoteFullEditorPage.selectRichTextInitStrategy', () {
    test('阈值常量对齐 256K 后台 Isolate 与 10M 分段加载', () {
      expect(NoteFullEditorPage.isolateDecodeCharThreshold, 256 * 1024);
      expect(NoteFullEditorPage.chunkedLoadCharThreshold, 10 * 1024 * 1024);
    });

    test('256K 阈值以下且内存压力低于 2 时走主线程直解', () {
      expect(
        NoteFullEditorPage.selectRichTextInitStrategy(
          contentLength: 1024,
          memoryPressure: 0,
        ),
        RichTextInitStrategy.direct,
      );
      expect(
        NoteFullEditorPage.selectRichTextInitStrategy(
          contentLength: NoteFullEditorPage.isolateDecodeCharThreshold,
          memoryPressure: 1,
        ),
        RichTextInitStrategy.direct,
      );
    });

    test('超过 256K 阈值或内存压力达到 2 时分流至后台 Isolate', () {
      expect(
        NoteFullEditorPage.selectRichTextInitStrategy(
          contentLength: NoteFullEditorPage.isolateDecodeCharThreshold + 1,
          memoryPressure: 1,
        ),
        RichTextInitStrategy.isolate,
      );
      expect(
        NoteFullEditorPage.selectRichTextInitStrategy(
          contentLength: 512 * 1024,
          memoryPressure: 0,
        ),
        RichTextInitStrategy.isolate,
      );
      expect(
        NoteFullEditorPage.selectRichTextInitStrategy(
          contentLength: NoteFullEditorPage.chunkedLoadCharThreshold,
          memoryPressure: 1,
        ),
        RichTextInitStrategy.isolate,
      );
      expect(
        NoteFullEditorPage.selectRichTextInitStrategy(
          contentLength: 100,
          memoryPressure: 2,
        ),
        RichTextInitStrategy.isolate,
      );
    });

    test('超过 10M 阈值保持分段加载，内存压力 >= 3 保持纯文本回退', () {
      expect(
        NoteFullEditorPage.selectRichTextInitStrategy(
          contentLength: NoteFullEditorPage.chunkedLoadCharThreshold + 1,
          memoryPressure: 1,
        ),
        RichTextInitStrategy.chunked,
      );
      expect(
        NoteFullEditorPage.selectRichTextInitStrategy(
          contentLength: 100,
          memoryPressure: 3,
        ),
        RichTextInitStrategy.plainTextFallback,
      );
      expect(
        NoteFullEditorPage.selectRichTextInitStrategy(
          contentLength: NoteFullEditorPage.chunkedLoadCharThreshold + 1,
          memoryPressure: 3,
        ),
        RichTextInitStrategy.plainTextFallback,
      );
    });
  });
}
