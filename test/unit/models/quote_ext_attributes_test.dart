import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/quote_model.dart';

void main() {
  group('Quote extAttributes 扩展属性容器与安全防线测试', () {
    Map<String, dynamic> baseJson() => <String, dynamic>{
          'id': 'quote-ext-1',
          'content': '示例跨版本笔记正文',
          'date': '2026-12-01T08:00:00.000Z',
          'last_modified': '2026-12-01T08:00:00.000Z',
        };

    test('fromJson 自动捕获未知顶层字段与 ext_attributes 列，toJson 完整透传且原生字段优先', () {
      final input = <String, dynamic>{
        ...baseJson(),
        'reading_progress': 0.85,
        'emotion_score': 92,
        'future_nested': {
          'mode': 'immersive',
          'checkpoints': [1, 2, 3],
          'optional_note': null,
        },
        'ext_attributes': jsonEncode({
          'archived_flag': true,
          // 即使 ext_attributes 误夹带原生键，也绝不允许覆盖强类型原生字段
          'content': '恶意覆盖正文',
          'reading_progress': 0.1,
        }),
      };

      final quote = Quote.fromJson(input);

      expect(quote.content, equals('示例跨版本笔记正文'));
      expect(quote.extAttributes, isNotNull);
      // 顶层未知键覆盖 ext_attributes 同名旧值
      expect(quote.extAttributes!['reading_progress'], equals(0.85));
      expect(quote.extAttributes!['emotion_score'], equals(92));
      expect(quote.extAttributes!['archived_flag'], isTrue);
      expect(
        quote.extAttributes!['future_nested'],
        equals({
          'mode': 'immersive',
          'checkpoints': [1, 2, 3],
          'optional_note': null,
        }),
      );
      expect(quote.extAttributes!.containsKey('content'), isFalse);

      final exported = quote.toJson();
      expect(exported['content'], equals('示例跨版本笔记正文'));
      expect(exported['reading_progress'], equals(0.85));
      expect(exported['emotion_score'], equals(92));
      expect(exported['archived_flag'], isTrue);
      expect(exported.containsKey('ext_attributes'), isFalse);

      // 修改导出 Map 不影响不可变的 extAttributes
      (exported['future_nested'] as Map)['mode'] = 'mutated';
      expect(
        (quote.extAttributes!['future_nested'] as Map)['mode'],
        equals('immersive'),
      );
    });

    test('extAttributes 及内部嵌套集合均为只读不可变', () {
      final quote = Quote(
        id: 'quote-immut-1',
        content: '不可变校验',
        date: '2026-12-01T08:00:00.000Z',
        extAttributes: {
          'nested_map': {'a': 1},
          'nested_list': [1, 2],
        },
      );

      expect(
        () => quote.extAttributes!['new_key'] = 'v',
        throwsUnsupportedError,
      );
      expect(
        () => (quote.extAttributes!['nested_map'] as Map)['b'] = 2,
        throwsUnsupportedError,
      );
      expect(
        () => (quote.extAttributes!['nested_list'] as List).add(3),
        throwsUnsupportedError,
      );
    });

    test('toDatabaseMap 仅输出物理列并将 extAttributes 序列化至 ext_attributes 列', () {
      final quote = Quote(
        id: 'quote-db-1',
        content: '数据库映射测试',
        date: '2026-12-01T08:00:00.000Z',
        extAttributes: {'future_v99_tag': 'gold', 'rank': 3},
      );

      final dbMap = quote.toDatabaseMap();
      expect(dbMap.containsKey('future_v99_tag'), isFalse);
      expect(dbMap.containsKey('rank'), isFalse);
      expect(dbMap['ext_attributes'], isA<String>());

      final roundTripped = Quote.fromJson(dbMap);
      expect(roundTripped.extAttributes, equals(quote.extAttributes));
      expect(roundTripped.hasSameContentAs(quote), isTrue);
    });

    test('copyWith 默认保留 extAttributes，显式传 null 可清空', () {
      final original = Quote(
        id: 'quote-copy-1',
        content: '原文',
        date: '2026-12-01T08:00:00.000Z',
        extAttributes: {'future_key': 'keep-me'},
      );

      final edited = original.copyWith(content: '修改后的正文');
      expect(edited.content, equals('修改后的正文'));
      expect(edited.extAttributes, equals({'future_key': 'keep-me'}));

      final cleared = original.copyWith(extAttributes: null);
      expect(cleared.extAttributes, isNull);
    });

    test('内部备份快照列不会被误捕获进 extAttributes', () {
      final quote = Quote.fromJson({
        ...baseJson(),
        'weather_backup': '晴',
        'day_period_backup': '上午',
        'sentiment_backup': 'thoughtful',
      });

      expect(quote.extAttributes, isNull);
    });

    test('64KB 大小上限边界校验：上限内保留，超限安全降级为 null 不崩溃', () {
      // 略低于 64KB
      final withinLimit = 'a' * (60 * 1024);
      final okQuote = Quote(
        id: 'quote-size-ok',
        content: '正常大小',
        date: '2026-12-01T08:00:00.000Z',
        extAttributes: {'payload': withinLimit},
      );
      expect(okQuote.extAttributes, isNotNull);
      expect(okQuote.extAttributes!['payload'], equals(withinLimit));

      // 超过 64KB
      final overLimit = 'a' * (Quote.maxExtAttributesBytes + 100);
      final degradedQuote = Quote(
        id: 'quote-size-over',
        content: '超限降级',
        date: '2026-12-01T08:00:00.000Z',
        extAttributes: {'payload': overLimit},
      );
      expect(degradedQuote.extAttributes, isNull);

      // 数据库列中的超限 JSON 字符串同样安全降级
      final fromOversizedColumn = Quote.fromJson({
        ...baseJson(),
        'ext_attributes': jsonEncode({'payload': overLimit}),
      });
      expect(fromOversizedColumn.extAttributes, isNull);
    });

    test('损坏 JSON、非 JSON 兼容值、循环引用与超深嵌套均安全降级不崩溃', () {
      // 1. 损坏 JSON 字符串
      final corrupted = Quote.fromJson({
        ...baseJson(),
        'ext_attributes': '{broken json',
      });
      expect(corrupted.extAttributes, isNull);

      // 2. 非法值被安全剔除，合法键仍保留
      final cyclicMap = <String, dynamic>{};
      cyclicMap['self'] = cyclicMap;

      Map<String, dynamic> deepNested = {'leaf': 1};
      for (var i = 0; i < Quote.maxExtAttributesDepth + 2; i++) {
        deepNested = {'level_$i': deepNested};
      }

      final sanitized = Quote(
        id: 'quote-invalid-vals',
        content: '防御测试',
        date: '2026-12-01T08:00:00.000Z',
        extAttributes: {
          'valid_key': 'ok',
          'nan_val': double.nan,
          'inf_val': double.infinity,
          'datetime_obj': DateTime.utc(2026),
          'non_string_key_map': {1: 'bad'},
          'cyclic': cyclicMap,
          'too_deep': deepNested,
        },
      );
      expect(sanitized.extAttributes, equals({'valid_key': 'ok'}));
    });
  });
}
