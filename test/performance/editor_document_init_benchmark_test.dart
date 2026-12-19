import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/pages/note_full_editor_page.dart';

String _buildChineseDeltaPayload(int targetChars) {
  const segment = '这是一段用于评估富文本编辑器主线程解码耗时的中文基准样本，包含常见标点与多段落样式属性。';
  final ops = <Map<String, dynamic>>[];
  int approxChars = 2;
  int index = 0;
  while (approxChars < targetChars) {
    final op = <String, dynamic>{
      'insert': segment,
      if (index % 3 == 0) 'attributes': {'bold': true},
    };
    ops.add(op);
    ops.add({'insert': '\n'});
    approxChars += segment.length + (index % 3 == 0 ? 52 : 26);
    index += 1;
  }
  return jsonEncode(ops);
}

bool _legacyIsValidDeltaFormat(String deltaContent) {
  if (deltaContent.trim().isEmpty) return false;
  final decoded = jsonDecode(deltaContent);
  return decoded is List || decoded is Map;
}

bool _legacyIsValidDeltaJson(dynamic deltaJson) {
  if (deltaJson is List) {
    for (final op in deltaJson) {
      if (op is! Map<String, dynamic>) return false;
      if (!op.containsKey('insert') &&
          !op.containsKey('retain') &&
          !op.containsKey('delete')) {
        return false;
      }
    }
    return true;
  } else if (deltaJson is Map<String, dynamic>) {
    return deltaJson.containsKey('ops') && deltaJson['ops'] is List;
  }
  return false;
}

dynamic _legacyMainThreadDoubleDecode(String deltaContent) {
  if (!_legacyIsValidDeltaFormat(deltaContent)) {
    throw const FormatException('Delta格式无效');
  }
  final decoded = jsonDecode(deltaContent);
  if (!_legacyIsValidDeltaJson(decoded)) {
    throw const FormatException('Delta JSON结构无效');
  }
  return decoded;
}

double _percentile(List<double> sorted, double p) {
  if (sorted.isEmpty) return 0;
  final idx = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
  return sorted[idx];
}

void main() {
  group('Editor document init decode benchmark', () {
    test('compare main-thread blocking time across 100K-1900K samples', () {
      const sampleTargets = <int>[
        100 * 1024,
        250 * 1024,
        500 * 1024,
        1000 * 1024,
        1900 * 1024,
      ];
      const warmupRuns = 2;
      const measuredRuns = 9;

      for (final target in sampleTargets) {
        final payload = _buildChineseDeltaPayload(target);
        final strategy = NoteFullEditorPage.selectRichTextInitStrategy(
          contentLength: payload.length,
          memoryPressure: 1,
        );

        // Warmup
        for (int i = 0; i < warmupRuns; i++) {
          _legacyMainThreadDoubleDecode(payload);
          NoteFullEditorPage.parseAndValidateDeltaJson(payload);
        }

        final legacyMainThreadMs = <double>[];
        final singleDecodeMs = <double>[];
        final newMainThreadBlockingMs = <double>[];

        for (int i = 0; i < measuredRuns; i++) {
          // 重构前：<= 2M 字符全部在主线程执行双重 jsonDecode
          final legacySw = Stopwatch()..start();
          final legacyParsed = _legacyMainThreadDoubleDecode(payload);
          legacySw.stop();
          expect(legacyParsed, isA<List<dynamic>>());
          legacyMainThreadMs.add(legacySw.elapsedMicroseconds / 1000.0);

          // 单次解码校验本身耗时（主线程或后台 Isolate 执行）
          final singleSw = Stopwatch()..start();
          final singleParsed = NoteFullEditorPage.parseAndValidateDeltaJson(
            payload,
          );
          singleSw.stop();
          expect(singleParsed, isA<List<dynamic>>());
          final singleMs = singleSw.elapsedMicroseconds / 1000.0;
          singleDecodeMs.add(singleMs);

          // 重构后主线程阻塞耗时：<= 256K 走单次直解，> 256K 分流至后台 Isolate（主线程解码阻塞为 0）
          newMainThreadBlockingMs.add(
            strategy == RichTextInitStrategy.direct ? singleMs : 0.0,
          );
        }

        legacyMainThreadMs.sort();
        singleDecodeMs.sort();
        newMainThreadBlockingMs.sort();

        final legacyP50 = _percentile(legacyMainThreadMs, 0.50);
        final legacyP95 = _percentile(legacyMainThreadMs, 0.95);
        final singleP50 = _percentile(singleDecodeMs, 0.50);
        final singleP95 = _percentile(singleDecodeMs, 0.95);
        final newMainP50 = _percentile(newMainThreadBlockingMs, 0.50);
        final reductionPct = legacyP50 > 0
            ? ((legacyP50 - newMainP50) / legacyP50 * 100.0)
            : 0.0;

        debugPrint(
          '[EditorDecodeBench] chars=${payload.length} '
          'strategy=${strategy.name} '
          'legacyMain(p50=${legacyP50.toStringAsFixed(2)}ms, p95=${legacyP95.toStringAsFixed(2)}ms) '
          'singleDecode(p50=${singleP50.toStringAsFixed(2)}ms, p95=${singleP95.toStringAsFixed(2)}ms) '
          'newMainBlock(p50=${newMainP50.toStringAsFixed(2)}ms, reduction=${reductionPct.toStringAsFixed(1)}%)',
        );

        expect(singleP50, lessThan(legacyP50));
        if (payload.length > NoteFullEditorPage.isolateDecodeCharThreshold) {
          expect(strategy, RichTextInitStrategy.isolate);
          expect(newMainP50, 0.0);
        } else {
          expect(strategy, RichTextInitStrategy.direct);
        }
      }
    });
  });
}
