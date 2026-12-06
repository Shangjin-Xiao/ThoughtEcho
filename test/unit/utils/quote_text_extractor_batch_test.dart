import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/utils/quote_text_extractor.dart';

void main() {
  group('QuoteTextExtractor.formatBatchForCopy', () {
    test(
        'joins formatted quotes with separator and skips empty and media-only entries',
        () {
      final mediaOnlyDelta = jsonEncode([
        {
          'insert': {'image': '/media/photo_01.jpg'},
        },
        {'insert': '\n'},
      ]);
      final quotes = [
        Quote(
          id: '1',
          content: '第一条思考',
          sourceAuthor: '鲁迅',
          sourceWork: '朝花夕拾',
          date: '2026-05-01T10:00:00Z',
        ),
        Quote(
          id: '2',
          content: '   ',
          date: '2026-05-02T10:00:00Z',
        ),
        Quote(
          id: '3',
          content: '\uFFFC',
          deltaContent: mediaOnlyDelta,
          date: '2026-05-02T12:00:00Z',
        ),
        Quote(
          id: '4',
          content: '第二条纯正文',
          date: '2026-05-03T10:00:00Z',
        ),
      ];

      final result = QuoteTextExtractor.formatBatchForCopyWithCount(quotes);
      expect(result.count, 2);
      expect(
        result.text,
        '第一条思考\n——鲁迅 《朝花夕拾》\n\n---\n\n第二条纯正文',
      );
      expect(QuoteTextExtractor.formatBatchForCopy(quotes), result.text);
    });

    test('returns empty string and zero count when all quotes have no text',
        () {
      final mediaOnlyDelta = jsonEncode([
        {
          'insert': {'image': '/media/photo_only.jpg'},
        },
        {'insert': '\n'},
      ]);
      final quotes = [
        Quote(
          id: '1',
          content: '',
          date: '2026-05-01T10:00:00Z',
        ),
        Quote(
          id: '2',
          content: '\uFFFC',
          deltaContent: mediaOnlyDelta,
          date: '2026-05-02T10:00:00Z',
        ),
      ];
      final result = QuoteTextExtractor.formatBatchForCopyWithCount(quotes);
      expect(result.count, 0);
      expect(result.text, isEmpty);
      expect(QuoteTextExtractor.formatBatchForCopy(quotes), isEmpty);
    });
  });
}
