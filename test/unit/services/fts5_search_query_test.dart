import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/services/database/fts5_search_query.dart';

void main() {
  group('Fts5SearchQuery.buildMatchExpression', () {
    test('returns null for null, empty, NUL, or < 3 rune queries', () {
      expect(Fts5SearchQuery.buildMatchExpression(null), isNull);
      expect(Fts5SearchQuery.buildMatchExpression(''), isNull);
      expect(Fts5SearchQuery.buildMatchExpression('中'), isNull);
      expect(Fts5SearchQuery.buildMatchExpression('中文'), isNull);
      expect(Fts5SearchQuery.buildMatchExpression('ab'), isNull);
      // 单个 emoji 占 2 个 UTF-16 code unit，但只有 1 个 Unicode 码点，必须回退
      expect(Fts5SearchQuery.buildMatchExpression('🎉'), isNull);
      expect(Fts5SearchQuery.buildMatchExpression('🎉🎊'), isNull);
      expect(Fts5SearchQuery.buildMatchExpression('abc\u0000def'), isNull);
    });

    test('returns null when wildcard-split literal segments are all < 3 runes',
        () {
      expect(Fts5SearchQuery.buildMatchExpression('a_b'), isNull);
      expect(Fts5SearchQuery.buildMatchExpression('ab%cd'), isNull);
      expect(Fts5SearchQuery.buildMatchExpression('%%%___'), isNull);
    });

    test('builds safe quoted trigram expressions for >= 3 rune queries', () {
      expect(
        Fts5SearchQuery.buildMatchExpression('公园散步'),
        equals('"公园散步"'),
      );
      expect(
        Fts5SearchQuery.buildMatchExpression('Flutter'),
        equals('"Flutter"'),
      );
      expect(
        Fts5SearchQuery.buildMatchExpression('🎉🎊🎈'),
        equals('"🎉🎊🎈"'),
      );
    });

    test('escapes double quotes and preserves FTS5 special tokens safely', () {
      expect(
        Fts5SearchQuery.buildMatchExpression('say "hello"'),
        equals('"say ""hello"""'),
      );
      expect(
        Fts5SearchQuery.buildMatchExpression('a:b OR c* -d'),
        equals('"a:b OR c* -d"'),
      );
    });

    test('splits on LIKE wildcards % and _ keeping >= 3 rune literal segments',
        () {
      expect(
        Fts5SearchQuery.buildMatchExpression('foo%bar'),
        equals('"foo" AND "bar"'),
      );
      expect(
        Fts5SearchQuery.buildMatchExpression('ab_cdef'),
        equals('"cdef"'),
      );
      expect(
        Fts5SearchQuery.buildMatchExpression(
          'media/images/photo_2026_01.jpg',
          column: 'content',
        ),
        equals(
          'content : "media/images/photo" AND content : "2026" AND content : "01.jpg"',
        ),
      );
    });

    test('rejects unsafe column names', () {
      expect(
        () => Fts5SearchQuery.buildMatchExpression(
          'hello',
          column: 'content; DROP TABLE quotes',
        ),
        throwsArgumentError,
      );
    });
  });
}
