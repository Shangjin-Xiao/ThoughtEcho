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

    test('query finds late sections directly without scanning from start',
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
    });

    test('returns friendly notice when offset exceeds document length',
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
    });

    test('does not split UTF-16 surrogate pairs at pagination boundary',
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
        first.content.codeUnits.where((u) => u >= 0xD800 && u <= 0xDBFF).length,
        equals(
          first.content.codeUnits
              .where((u) => u >= 0xDC00 && u <= 0xDFFF)
              .length,
        ),
      );
    });
  });
}
