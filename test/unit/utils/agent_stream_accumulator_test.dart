import 'package:flutter_test/flutter_test.dart';
import 'package:openai_dart/openai_dart.dart' as openai;
import 'package:thoughtecho/utils/agent_stream_accumulator.dart';

openai.ChatStreamEvent _streamEventFromDelta({
  String? content,
  List<Map<String, dynamic>>? toolCalls,
  String? finishReason,
}) {
  return openai.ChatStreamEvent.fromJson({
    'id': 'chatcmpl-test',
    'object': 'chat.completion.chunk',
    'created': 1700000000,
    'model': 'gemini-4-hydrogen',
    'choices': [
      {
        'index': 0,
        'delta': {
          if (content != null) 'content': content,
          if (toolCalls != null) 'tool_calls': toolCalls,
        },
        if (finishReason != null) 'finish_reason': finishReason,
      },
    ],
  });
}

void main() {
  group('AgentChatStreamAccumulator', () {
    test(
      'accumulates standard OpenAI single and multi-index tool_call chunks',
      () {
        final accumulator = AgentChatStreamAccumulator();

        accumulator.add(
          _streamEventFromDelta(
            content: '先查一下笔记，',
            toolCalls: [
              {
                'index': 0,
                'id': 'call_1',
                'type': 'function',
                'function': {'name': 'search_notes', 'arguments': ''},
              },
            ],
          ),
        );
        accumulator.add(
          _streamEventFromDelta(
            toolCalls: [
              {
                'index': 0,
                'function': {'arguments': '{"query":"'},
              },
            ],
          ),
        );
        accumulator.add(
          _streamEventFromDelta(
            toolCalls: [
              {
                'index': 1,
                'id': 'call_2',
                'type': 'function',
                'function': {'name': 'recall', 'arguments': '{"topic":'},
              },
            ],
          ),
        );
        accumulator.add(
          _streamEventFromDelta(
            content: '请稍等。',
            toolCalls: [
              {
                'index': 0,
                'function': {'arguments': 'coffee"}'},
              },
              {
                'index': 1,
                'function': {'arguments': '"reading"}'},
              },
            ],
            finishReason: 'tool_calls',
          ),
        );

        expect(accumulator.content, '先查一下笔记，请稍等。');
        expect(accumulator.hasToolCalls, isTrue);
        expect(accumulator.toolCalls, hasLength(2));

        expect(accumulator.toolCalls[0].id, 'call_1');
        expect(accumulator.toolCalls[0].function.name, 'search_notes');
        expect(accumulator.toolCalls[0].function.argumentsMap, {
          'query': 'coffee',
        });

        expect(accumulator.toolCalls[1].id, 'call_2');
        expect(accumulator.toolCalls[1].function.name, 'recall');
        expect(accumulator.toolCalls[1].function.argumentsMap, {
          'topic': 'reading',
        });
      },
    );

    test(
        'splits Google OpenAI-compatible parallel tool_calls sharing index 0 by distinct id (one-shot args)',
        () {
      final accumulator = AgentChatStreamAccumulator();

      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'id': 'call_gemini_1',
              'type': 'function',
              'function': {
                'name': 'search_notes',
                'arguments':
                    '{"limit":20,"offset":0,"date_start":"2026-01-01","date_end":"2026-12-31"}',
              },
            },
          ],
        ),
      );
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'id': 'call_gemini_2',
              'type': 'function',
              'function': {
                'name': 'search_notes',
                'arguments': '{"limit":10,"offset":20,"query":"reflection"}',
              },
            },
          ],
          finishReason: 'tool_calls',
        ),
      );

      expect(accumulator.toolCalls, hasLength(2));

      expect(accumulator.toolCalls[0].id, 'call_gemini_1');
      expect(accumulator.toolCalls[0].function.name, 'search_notes');
      expect(accumulator.toolCalls[0].function.argumentsMap, {
        'limit': 20,
        'offset': 0,
        'date_start': '2026-01-01',
        'date_end': '2026-12-31',
      });

      expect(accumulator.toolCalls[1].id, 'call_gemini_2');
      expect(accumulator.toolCalls[1].function.name, 'search_notes');
      expect(accumulator.toolCalls[1].function.argumentsMap, {
        'limit': 10,
        'offset': 20,
        'query': 'reflection',
      });
    });

    test(
        'routes id-less continuation fragments to the most recently active slot for index 0',
        () {
      final accumulator = AgentChatStreamAccumulator();

      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'id': 'call_g1',
              'type': 'function',
              'function': {
                'name': 'search_notes',
                'arguments': '{"limit":20,"offset":',
              },
            },
          ],
        ),
      );
      // 续片省略 id，仍应追加到 call_g1
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'function': {'arguments': '0}'},
            },
          ],
        ),
      );
      // 第二个并行调用同样报 index: 0，但带有新 id
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'id': 'call_g2',
              'type': 'function',
              'function': {'name': 'get_note', 'arguments': '{"id":'},
            },
          ],
        ),
      );
      // 续片省略 id，应追加到最近活跃的 call_g2，而不是 call_g1
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'function': {'arguments': '"note_42"}'},
            },
          ],
          finishReason: 'tool_calls',
        ),
      );

      expect(accumulator.toolCalls, hasLength(2));
      expect(accumulator.toolCalls[0].id, 'call_g1');
      expect(accumulator.toolCalls[0].function.argumentsMap, {
        'limit': 20,
        'offset': 0,
      });
      expect(accumulator.toolCalls[1].id, 'call_g2');
      expect(accumulator.toolCalls[1].function.name, 'get_note');
      expect(accumulator.toolCalls[1].function.argumentsMap, {'id': 'note_42'});
    });

    test(
        'splits parallel tool_calls in a single chunk even when both report index 0',
        () {
      final accumulator = AgentChatStreamAccumulator();

      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'id': 'call_a',
              'type': 'function',
              'function': {'name': 'search_notes', 'arguments': '{"limit":5}'},
            },
            {
              'index': 0,
              'id': 'call_b',
              'type': 'function',
              'function': {'name': 'recall', 'arguments': '{"topic":"goals"}'},
            },
          ],
          finishReason: 'tool_calls',
        ),
      );

      expect(accumulator.toolCalls, hasLength(2));
      expect(accumulator.toolCalls[0].id, 'call_a');
      expect(accumulator.toolCalls[0].function.argumentsMap, {'limit': 5});
      expect(accumulator.toolCalls[1].id, 'call_b');
      expect(accumulator.toolCalls[1].function.argumentsMap, {
        'topic': 'goals',
      });
    });

    test(
        'splits consecutive index-0 calls when id is omitted and new name or { args follow complete JSON',
        () {
      final accumulator = AgentChatStreamAccumulator();

      // 省略 index 与 id 的第一个工具调用
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'function': {
                'name': 'search_notes',
                'arguments': '{"limit":20,"offset":0}',
              },
            },
          ],
        ),
      );
      // 省略 index 与 id 的第二个不同工具名调用
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'function': {'name': 'recall', 'arguments': '{"topic":"habits"}'},
            },
          ],
        ),
      );
      // 省略 index 与 id 的第三个相同工具名调用（前一个已是完整 JSON 且新片以 { 开头）
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'function': {'name': 'recall', 'arguments': '{"topic":'},
            },
          ],
        ),
      );
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'function': {'arguments': '"journal"}'},
            },
          ],
          finishReason: 'tool_calls',
        ),
      );

      expect(accumulator.toolCalls, hasLength(3));
      expect(accumulator.toolCalls.map((tc) => tc.id), [
        'call_stream_0',
        'call_stream_1',
        'call_stream_2',
      ]);

      expect(accumulator.toolCalls[0].function.name, 'search_notes');
      expect(accumulator.toolCalls[0].function.argumentsMap, {
        'limit': 20,
        'offset': 0,
      });

      expect(accumulator.toolCalls[1].function.name, 'recall');
      expect(accumulator.toolCalls[1].function.argumentsMap, {
        'topic': 'habits',
      });

      expect(accumulator.toolCalls[2].function.name, 'recall');
      expect(accumulator.toolCalls[2].function.argumentsMap, {
        'topic': 'journal',
      });
    });

    test(
        'does not split a single id-less tool_call when function name is repeated on each fragment',
        () {
      final accumulator = AgentChatStreamAccumulator();

      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'function': {'name': 'search_notes', 'arguments': '{"limit":'},
            },
          ],
        ),
      );
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'function': {'name': 'search_notes', 'arguments': '20}'},
            },
          ],
          finishReason: 'tool_calls',
        ),
      );

      expect(accumulator.toolCalls, hasLength(1));
      expect(accumulator.toolCalls.single.function.name, 'search_notes');
      expect(accumulator.toolCalls.single.function.argumentsMap, {'limit': 20});
    });

    test(
      'handles empty id continuation chunks and late-arriving id cleanly',
      () {
        final accumulator = AgentChatStreamAccumulator();

        accumulator.add(
          _streamEventFromDelta(
            toolCalls: [
              {
                'index': 0,
                'function': {'name': 'search_notes', 'arguments': '{"query":'},
              },
            ],
          ),
        );
        accumulator.add(
          _streamEventFromDelta(
            toolCalls: [
              {
                'index': 0,
                'id': 'call_late_1',
                'function': {'arguments': '"focus"}'},
              },
            ],
          ),
        );
        accumulator.add(
          _streamEventFromDelta(
            toolCalls: [
              {
                'index': 0,
                'id': '',
                'function': {'arguments': '  '},
              },
            ],
            finishReason: 'tool_calls',
          ),
        );

        expect(accumulator.toolCalls, hasLength(1));
        expect(accumulator.toolCalls.single.id, 'call_late_1');
        expect(accumulator.toolCalls.single.function.argumentsMap, {
          'query': 'focus',
        });
      },
    );

    test(
        'keeps same-id slot intact across chunked function names and complete-JSON boundaries',
        () {
      final accumulator = AgentChatStreamAccumulator();

      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'id': 'call_same_1',
              'type': 'function',
              'function': {'name': 'search_', 'arguments': '{"query":"focus"}'},
            },
          ],
        ),
      );
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'id': 'call_same_1',
              'function': {'name': 'notes', 'arguments': '{"extra":1}'},
            },
          ],
        ),
      );
      accumulator.add(
        _streamEventFromDelta(
          toolCalls: [
            {
              'index': 0,
              'id': 'call_same_1',
              'function': {'name': 'search_notes'},
            },
          ],
          finishReason: 'tool_calls',
        ),
      );

      expect(accumulator.toolCalls, hasLength(1));
      expect(accumulator.toolCalls.single.id, 'call_same_1');
      expect(accumulator.toolCalls.single.function.name, 'search_notes');
      expect(
        accumulator.toolCalls.single.function.arguments,
        '{"query":"focus"}{"extra":1}',
      );
    });

    test(
      'attaches late-arriving id with empty arguments after complete JSON',
      () {
        final accumulator = AgentChatStreamAccumulator();

        accumulator.add(
          _streamEventFromDelta(
            toolCalls: [
              {
                'index': 0,
                'function': {
                  'name': 'search_notes',
                  'arguments': '{"query":"focus"}',
                },
              },
            ],
          ),
        );
        accumulator.add(
          _streamEventFromDelta(
            toolCalls: [
              {
                'index': 0,
                'id': 'call_late_empty',
                'function': {'name': 'search_notes', 'arguments': ''},
              },
            ],
            finishReason: 'tool_calls',
          ),
        );

        expect(accumulator.toolCalls, hasLength(1));
        expect(accumulator.toolCalls.single.id, 'call_late_empty');
        expect(accumulator.toolCalls.single.function.name, 'search_notes');
        expect(accumulator.toolCalls.single.function.argumentsMap, {
          'query': 'focus',
        });
      },
    );

    test(
      'orders tool calls by ascending index with creation order tie-breaker',
      () {
        final accumulator = AgentChatStreamAccumulator();

        accumulator.add(
          _streamEventFromDelta(
            toolCalls: [
              {
                'index': 1,
                'id': 'call_idx1',
                'type': 'function',
                'function': {
                  'name': 'recall',
                  'arguments': '{"topic":"second"}',
                },
              },
            ],
          ),
        );
        accumulator.add(
          _streamEventFromDelta(
            toolCalls: [
              {
                'index': 0,
                'id': 'call_idx0_a',
                'type': 'function',
                'function': {
                  'name': 'search_notes',
                  'arguments': '{"query":"first_a"}',
                },
              },
            ],
          ),
        );
        accumulator.add(
          _streamEventFromDelta(
            toolCalls: [
              {
                'index': 0,
                'id': 'call_idx0_b',
                'type': 'function',
                'function': {
                  'name': 'search_notes',
                  'arguments': '{"query":"first_b"}',
                },
              },
            ],
            finishReason: 'tool_calls',
          ),
        );

        expect(accumulator.toolCalls.map((tc) => tc.id).toList(), [
          'call_idx0_a',
          'call_idx0_b',
          'call_idx1',
        ]);
        expect(
          accumulator.toolCalls.map((tc) => tc.function.argumentsMap).toList(),
          [
            {'query': 'first_a'},
            {'query': 'first_b'},
            {'topic': 'second'},
          ],
        );
      },
    );
  });
}
