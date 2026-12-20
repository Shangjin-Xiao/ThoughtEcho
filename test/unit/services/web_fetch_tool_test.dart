import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/services/agent_tool.dart';
import 'package:thoughtecho/services/agent_tools/truncating_agent_tool.dart';
import 'package:thoughtecho/services/agent_tools/web_fetch_tool.dart';
import 'package:thoughtecho/services/web_fetch_service.dart';

class _FakeWebFetchService extends WebFetchService {
  _FakeWebFetchService(this.body);

  final String body;
  int fetchCount = 0;

  @override
  Future<String> fetchText(String url) async {
    fetchCount++;
    return body;
  }
}

void main() {
  group('WebFetchTool', () {
    test('rejects localhost before fetching', () async {
      final tool = WebFetchTool(WebFetchService());

      final result = await tool.execute(
        ToolCall(
          id: 'web_fetch_localhost',
          name: 'web_fetch',
          arguments: const {'url': 'http://localhost:8080/private'},
        ),
      );

      expect(result.isError, isTrue);
      expect(result.content, contains('安全限制'));
    });

    test('paginates long manual end-to-end with offset continuation', () async {
      final sampleUrl = 'https://203.0.113.1/USER_MANUAL.md';
      final section1 = '## 1. 快速入门\n${'基础说明。\n' * 1800}';
      final section6 = '## 6. 设备同步\n支持局域网同步与 WebDAV 同步。\n';
      final section7 = '## 7. 备份与恢复\n支持导出完整 ZIP 备份包并按需恢复。\n';
      final fullManual = '$section1\n$section6\n$section7';

      final fakeService = _FakeWebFetchService(fullManual);
      final tool = TruncatingAgentTool(
        WebFetchTool(fakeService),
        maxChars: 16000,
      );

      final offsetRegex = RegExp(r'offset=(\d+)');
      var offset = 0;
      final chunks = <String>[];
      var safety = 0;
      while (safety < 10) {
        safety++;
        final result = await tool.execute(
          ToolCall(
            id: 'page_$safety',
            name: 'web_fetch',
            arguments: {'url': sampleUrl, 'offset': offset},
          ),
        );
        expect(result.isError, isFalse);
        expect(result.content, isNot(contains(toolOutputTruncationNotice)));
        chunks.add(result.content);
        final match = offsetRegex.firstMatch(result.content);
        if (match == null) break;
        final nextOffset = int.parse(match.group(1)!);
        expect(nextOffset, greaterThan(offset));
        offset = nextOffset;
      }

      final combined = chunks.join('\n');
      expect(chunks.length, greaterThan(1));
      expect(combined, contains('## 1. 快速入门'));
      expect(combined, contains('## 6. 设备同步'));
      expect(combined, contains('## 7. 备份与恢复'));
      expect(chunks.last, contains('已读完'));
    });

    test(
      'query finds late sections directly without scanning from start',
      () async {
        final prefix = '## 1. 入门\n${'示例段落内容。\n' * 2500}';
        const target = '## 7. 备份与恢复\n支持完整备份与增量恢复。\n';
        final tool = WebFetchTool(_FakeWebFetchService('$prefix\n$target'));

        final result = await tool.execute(
          ToolCall(
            id: 'web_fetch_query',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/USER_MANUAL.md',
              'query': '备份与恢复',
            },
          ),
        );

        expect(result.isError, isFalse);
        expect(result.content, contains('## 7. 备份与恢复'));
        expect(result.content, contains('支持完整备份与增量恢复'));
        expect(result.content, contains('命中 1 段'));
      },
    );

    test(
      'returns friendly notice when offset exceeds document length',
      () async {
        final tool = WebFetchTool(_FakeWebFetchService('短内容'));

        final result = await tool.execute(
          ToolCall(
            id: 'web_fetch_eof',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/USER_MANUAL.md',
              'offset': 999,
            },
          ),
        );

        expect(result.isError, isFalse);
        expect(result.content, contains('超出文档总长度'));
      },
    );

    test(
      'does not split UTF-16 surrogate pairs at pagination boundary',
      () async {
        final text = '${'A' * 499}😀${'B' * 200}';
        final tool = WebFetchTool(_FakeWebFetchService(text));

        final first = await tool.execute(
          ToolCall(
            id: 'emoji_1',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/emoji.txt',
              'max_chars': 500,
            },
          ),
        );
        expect(first.isError, isFalse);
        final offsetMatch = RegExp(r'offset=(\d+)').firstMatch(first.content);
        expect(offsetMatch, isNotNull);
        final nextOffset = int.parse(offsetMatch!.group(1)!);

        final second = await tool.execute(
          ToolCall(
            id: 'emoji_2',
            name: 'web_fetch',
            arguments: {
              'url': 'https://203.0.113.1/emoji.txt',
              'offset': nextOffset,
              'max_chars': 500,
            },
          ),
        );
        expect(second.isError, isFalse);
        expect(second.content, contains('😀'));
        expect(
          first.content.codeUnits
              .where((u) => u >= 0xD800 && u <= 0xDBFF)
              .length,
          equals(
            first.content.codeUnits
                .where((u) => u >= 0xDC00 && u <= 0xDFFF)
                .length,
          ),
        );
      },
    );

    test(
        'outline returns markdown headings with line numbers and skips code fences',
        () async {
      const doc = '''# 用户手册
说明文本
```bash
# 这是注释不是标题
```
## 1. 快速入门
第一段
### 1.1 安装
第二段
~~~markdown
## 代码块里的伪标题
~~~
## 2. 同步与备份
同步说明''';
      final tool = WebFetchTool(_FakeWebFetchService(doc));

      final result = await tool.execute(
        ToolCall(
          id: 'outline_1',
          name: 'web_fetch',
          arguments: const {
            'url': 'https://203.0.113.1/USER_MANUAL.md',
            'outline': true,
          },
        ),
      );

      expect(result.isError, isFalse);
      expect(result.content, contains('1: # 用户手册'));
      expect(result.content, contains('6: ## 1. 快速入门'));
      expect(result.content, contains('8: ### 1.1 安装'));
      expect(result.content, contains('13: ## 2. 同步与备份'));
      expect(result.content, isNot(contains('这是注释不是标题')));
      expect(result.content, isNot(contains('代码块里的伪标题')));
      expect(result.content, contains('共 4 个标题'));
    });

    test(
      'outline returns friendly notice when document has no headings',
      () async {
        final tool = WebFetchTool(_FakeWebFetchService('第一行\n第二行\n第三行'));

        final result = await tool.execute(
          ToolCall(
            id: 'outline_empty',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/plain.txt',
              'outline': true,
            },
          ),
        );

        expect(result.isError, isFalse);
        expect(result.content, contains('未检测到 Markdown 标题大纲'));
      },
    );

    test(
      'start_line and end_line return numbered slice with continuation hint',
      () async {
        final doc = List.generate(10, (i) => 'line-${i + 1}').join('\r\n');
        final tool = WebFetchTool(_FakeWebFetchService(doc));

        final result = await tool.execute(
          ToolCall(
            id: 'lines_1',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/USER_MANUAL.md',
              'start_line': 3,
              'end_line': 5,
            },
          ),
        );

        expect(result.isError, isFalse);
        expect(result.content, contains('3: line-3\n4: line-4\n5: line-5'));
        expect(result.content, isNot(contains('2: line-2')));
        expect(result.content, isNot(contains('6: line-6')));
        expect(result.content, contains('start_line=6'));
      },
    );

    test(
      'line slice enforces max_chars and reports invalid or out-of-range lines',
      () async {
        final longDoc = List.generate(
          30,
          (i) => 'row ${i + 1}: ${'内容' * 20}',
        ).join('\n');
        final tool = WebFetchTool(_FakeWebFetchService(longDoc));

        final capped = await tool.execute(
          ToolCall(
            id: 'lines_cap',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/USER_MANUAL.md',
              'start_line': 1,
              'max_chars': 500,
            },
          ),
        );
        expect(capped.isError, isFalse);
        expect(capped.content, contains('受 max_chars=500 限制'));
        expect(capped.content, contains('如需续读，请传入 start_line='));

        final singleHugeLine = '${'A' * 496}😀${'B' * 100}';
        final singleLineTool = WebFetchTool(
          _FakeWebFetchService(singleHugeLine),
        );
        final truncated = await singleLineTool.execute(
          ToolCall(
            id: 'lines_single_huge',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/huge.txt',
              'start_line': 1,
              'max_chars': 500,
            },
          ),
        );
        expect(truncated.isError, isFalse);
        expect(truncated.content, contains('单行超出 max_chars=500 已截断'));
        expect(
          truncated.content.codeUnits
              .where((u) => u >= 0xD800 && u <= 0xDBFF)
              .length,
          equals(
            truncated.content.codeUnits
                .where((u) => u >= 0xDC00 && u <= 0xDFFF)
                .length,
          ),
        );

        final invalid = await tool.execute(
          ToolCall(
            id: 'lines_invalid',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/USER_MANUAL.md',
              'start_line': 5,
              'end_line': 2,
            },
          ),
        );
        expect(invalid.isError, isTrue);
        expect(invalid.content, contains('end_line'));

        final oob = await tool.execute(
          ToolCall(
            id: 'lines_oob',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/USER_MANUAL.md',
              'start_line': 999,
            },
          ),
        );
        expect(oob.isError, isFalse);
        expect(oob.content, contains('超出文档总行数'));
      },
    );

    test(
      'outline handles leading indentation, literal hashes, and nested fences',
      () async {
        const doc = '# C#\n'
            '  ## Installation\n'
            '   ### C# #\n'
            '    #### Indented code\n'
            '## Title ###\n'
            '````markdown\n'
            '```\n'
            '# Fake heading inside 4-backtick block\n'
            '```\n'
            '```` trailing text is not a close\n'
            '## Still inside fence\n'
            '````  \n'
            '~~~yaml\n'
            '````\n'
            '# Inside tilde fence\n'
            '~~~\n'
            '## After fences\n';
        final tool = WebFetchTool(_FakeWebFetchService(doc));

        final result = await tool.execute(
          ToolCall(
            id: 'outline_edge_cases',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/edge.md',
              'outline': true,
            },
          ),
        );

        expect(result.isError, isFalse);
        expect(result.content, contains('1: # C#'));
        expect(result.content, contains('2: ## Installation'));
        expect(result.content, contains('3: ### C#'));
        expect(result.content, isNot(contains('3: ### C# #')));
        expect(result.content, isNot(contains('4: #### Indented code')));
        expect(result.content, contains('5: ## Title'));
        expect(result.content, isNot(contains('5: ## Title ###')));
        expect(result.content, isNot(contains('Fake heading')));
        expect(result.content, isNot(contains('Still inside fence')));
        expect(result.content, isNot(contains('Inside tilde fence')));
        expect(result.content, contains('17: ## After fences'));
      },
    );

    test(
      'rejects malformed or fractional start_line and end_line values',
      () async {
        final tool = WebFetchTool(_FakeWebFetchService('a\nb\nc'));

        final badStart = await tool.execute(
          ToolCall(
            id: 'bad_start',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/doc.txt',
              'start_line': '12a',
            },
          ),
        );
        expect(badStart.isError, isTrue);
        expect(badStart.content, contains('start_line'));

        final fracEnd = await tool.execute(
          ToolCall(
            id: 'frac_end',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/doc.txt',
              'start_line': 1,
              'end_line': 1.5,
            },
          ),
        );
        expect(fracEnd.isError, isTrue);
        expect(fracEnd.content, contains('end_line'));

        final boolStart = await tool.execute(
          ToolCall(
            id: 'bool_start',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/doc.txt',
              'start_line': true,
            },
          ),
        );
        expect(boolStart.isError, isTrue);
        expect(boolStart.content, contains('start_line'));

        final wholeDouble = await tool.execute(
          ToolCall(
            id: 'whole_double',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/doc.txt',
              'start_line': 2.0,
              'end_line': 2.0,
            },
          ),
        );
        expect(wholeDouble.isError, isFalse);
        expect(wholeDouble.content, contains('2: b'));
      },
    );

    test(
      'partial first line reports offset continuation instead of skipping line',
      () async {
        final doc = '${'A' * 600}\nsecond-line';
        final tool = WebFetchTool(_FakeWebFetchService(doc));

        final first = await tool.execute(
          ToolCall(
            id: 'partial_line_1',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/long-line.txt',
              'start_line': 1,
              'max_chars': 500,
            },
          ),
        );

        expect(first.isError, isFalse);
        expect(first.content, contains('单行超出 max_chars=500 已截断'));
        expect(first.content, contains('offset=497'));
        expect(first.content, isNot(contains('start_line=2')));

        final second = await tool.execute(
          ToolCall(
            id: 'partial_line_2',
            name: 'web_fetch',
            arguments: const {
              'url': 'https://203.0.113.1/long-line.txt',
              'offset': 497,
              'max_chars': 500,
            },
          ),
        );

        expect(second.isError, isFalse);
        expect(second.content, contains('${'A' * 103}\nsecond-line'));
      },
    );
  });
}
