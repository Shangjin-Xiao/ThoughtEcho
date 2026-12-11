import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/quote_model.dart';

void main() {
  group('Quote parsedDate & parsedLastModified tests', () {
    test('parsedDate parses ISO date and caches the DateTime instance', () {
      final quote = Quote(
        id: 'quote-1',
        content: 'Test content',
        date: '2026-05-20T10:30:00.000Z',
      );

      final firstCall = quote.parsedDate;
      final secondCall = quote.parsedDate;

      expect(firstCall, DateTime.parse('2026-05-20T10:30:00.000Z'));
      expect(identical(firstCall, secondCall), isTrue,
          reason: 'parsedDate must return the cached instance');
    });

    test('parsedLastModified returns null when lastModified is null', () {
      final quote = Quote(
        id: 'quote-2',
        content: 'Test content',
        date: '2026-05-20T10:30:00.000Z',
        lastModified: null,
      );

      expect(quote.parsedLastModified, isNull);
    });

    test('parsedLastModified parses date and caches the DateTime instance', () {
      final quote = Quote(
        id: 'quote-3',
        content: 'Test content',
        date: '2026-05-20T10:30:00.000Z',
        lastModified: '2026-05-21T15:45:00.000Z',
      );

      final firstCall = quote.parsedLastModified;
      final secondCall = quote.parsedLastModified;

      expect(firstCall, isNotNull);
      expect(firstCall, DateTime.parse('2026-05-21T15:45:00.000Z'));
      expect(identical(firstCall, secondCall), isTrue,
          reason: 'parsedLastModified must return the cached instance');
    });

    test('parsedLastModified returns null for invalid date strings', () {
      final quote = Quote(
        id: 'quote-4',
        content: 'Test content',
        date: '2026-05-20T10:30:00.000Z',
        lastModified: 'invalid-date-string',
      );

      expect(quote.parsedLastModified, isNull);
    });

    test(
        'Quote.fromJson populates parsed date cache so first tryParsedDate and parsedDate avoid re-parsing',
        () {
      Quote.resetDebugDateParseCountForTest();

      final quote = Quote.fromJson({
        'id': 'quote-from-json-1',
        'content': 'Deserialized note',
        'date': '2026-05-20T10:30:00.000Z',
        'future_ext_flag': true,
      });

      expect(quote.hasCachedParsedDateForTest, isTrue);
      expect(quote.extAttributes, equals({'future_ext_flag': true}));
      expect(Quote.debugDateParseCountForTest, equals(1));

      final tried = quote.tryParsedDate;
      final parsed = quote.parsedDate;

      expect(tried, DateTime.parse('2026-05-20T10:30:00.000Z'));
      expect(identical(tried, parsed), isTrue);
      expect(
        Quote.debugDateParseCountForTest,
        equals(1),
        reason:
            'Quote.fromJson must reuse the validated DateTime without re-parsing on first access',
      );
    });

    test('Quote.fromJson still throws ArgumentError for invalid dates', () {
      expect(
        () => Quote.fromJson({
          'id': 'quote-invalid-1',
          'content': 'Invalid date note',
          'date': 'not-a-valid-date',
        }),
        throwsArgumentError,
      );
    });

    test('Quote.validated caches parsed date and rejects invalid dates', () {
      Quote.resetDebugDateParseCountForTest();

      final quote = Quote.validated(
        id: 'quote-validated-1',
        content: 'Validated note',
        date: '2026-05-20T10:30:00.000Z',
        extAttributes: const {'future_ext_key': 'v22'},
      );

      expect(quote.hasCachedParsedDateForTest, isTrue);
      expect(quote.extAttributes, equals({'future_ext_key': 'v22'}));
      expect(quote.tryParsedDate, DateTime.parse('2026-05-20T10:30:00.000Z'));
      expect(Quote.debugDateParseCountForTest, equals(1));

      expect(
        () => Quote.validated(
          id: 'quote-validated-invalid',
          content: 'Invalid validated note',
          date: 'bad-date',
        ),
        throwsArgumentError,
      );
    });

    test(
        '5000 Quote.fromJson + tryParsedDate calls perform exactly 5000 parses',
        () {
      Quote.resetDebugDateParseCountForTest();
      const count = 5000;
      final quotes = List<Quote>.generate(
        count,
        (i) => Quote.fromJson({
          'id': 'batch-$i',
          'content': 'Batch note $i',
          'date': DateTime(2025, (i % 12) + 1, (i % 28) + 1, i % 24)
              .toIso8601String(),
        }),
      );

      for (final quote in quotes) {
        expect(quote.tryParsedDate, isNotNull);
      }

      expect(
        Quote.debugDateParseCountForTest,
        equals(count),
        reason:
            'Deserializing and reading tryParsedDate across 5,000 notes must parse each date once (5,000 total, not 10,000)',
      );
    });
  });
}
