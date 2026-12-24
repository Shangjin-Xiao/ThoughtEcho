import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/explore_page.dart';

/// 基线全量过滤 + 稳定排序 + take(3)，用于校验单遍 Top-3 选择算法的严格等价性。
List<Quote> _baselineTopFavorites(List<Quote> quotes) {
  final list = quotes.where((q) => q.favoriteCount > 0).toList()
    ..sort((a, b) => b.favoriteCount.compareTo(a.favoriteCount));
  return list.take(3).toList();
}

/// 基线 _getActiveDays 实现，用于校验单遍日期归并的严格等价性。
int _baselineActiveDays(List<Quote> quotes) {
  final dates = quotes.map((quote) {
    final date = DateTime.parse(quote.date);
    return DateTime(date.year, date.month, date.day);
  }).toSet();
  return dates.length;
}

void main() {
  group('ExplorePeriodStatsSnapshot.compute', () {
    test('returns empty snapshot for empty quote list', () {
      final snapshot = ExplorePeriodStatsSnapshot.compute(const []);

      expect(snapshot.totalWordCount, 0);
      expect(snapshot.avgWords, 0);
      expect(snapshot.activeDays, 0);
      expect(snapshot.topFavorites, isEmpty);
      expect(snapshot.recentNotes, isEmpty);
      expect(snapshot.contentFingerprint, 0);
      expect(snapshot.mostDayPeriod, isNull);
      expect(snapshot.mostWeather, isNull);
      expect(snapshot.topTagId, isNull);
      expect(snapshot.notesPreview, isNull);
    });

    test('topFavorites matches full sort take(3) when fewer than 3 favorites',
        () {
      final quotes = [
        Quote(
          id: 'q1',
          content: 'a',
          date: '2026-08-10T09:00:00',
          favoriteCount: 0,
        ),
        Quote(
          id: 'q2',
          content: 'bb',
          date: '2026-08-10T10:00:00',
          favoriteCount: 2,
        ),
        Quote(
          id: 'q3',
          content: 'ccc',
          date: '2026-08-11T10:00:00',
          favoriteCount: 5,
        ),
      ];

      final snapshot = ExplorePeriodStatsSnapshot.compute(quotes);
      expect(
        snapshot.topFavorites.map((q) => q.id).toList(),
        _baselineTopFavorites(quotes).map((q) => q.id).toList(),
      );
      expect(snapshot.topFavorites.map((q) => q.id).toList(), ['q3', 'q2']);
    });

    test(
        'topFavorites preserves stable relative order on ties across >3 quotes',
        () {
      final quotes = [
        Quote(
          id: 'a_2',
          content: 'n1',
          date: '2026-08-01T08:00:00',
          favoriteCount: 2,
        ),
        Quote(
          id: 'b_2',
          content: 'n2',
          date: '2026-08-01T09:00:00',
          favoriteCount: 2,
        ),
        Quote(
          id: 'c_5',
          content: 'n3',
          date: '2026-08-01T10:00:00',
          favoriteCount: 5,
        ),
        Quote(
          id: 'd_2',
          content: 'n4',
          date: '2026-08-01T11:00:00',
          favoriteCount: 2,
        ),
        Quote(
          id: 'e_5',
          content: 'n5',
          date: '2026-08-01T12:00:00',
          favoriteCount: 5,
        ),
        Quote(
          id: 'f_5',
          content: 'n6',
          date: '2026-08-01T13:00:00',
          favoriteCount: 5,
        ),
        Quote(
          id: 'g_5',
          content: 'n7',
          date: '2026-08-01T14:00:00',
          favoriteCount: 5,
        ),
        Quote(
          id: 'h_0',
          content: 'n8',
          date: '2026-08-01T15:00:00',
          favoriteCount: 0,
        ),
      ];

      final snapshot = ExplorePeriodStatsSnapshot.compute(quotes);
      final baseline = _baselineTopFavorites(quotes);

      expect(
        snapshot.topFavorites.map((q) => q.id).toList(),
        baseline.map((q) => q.id).toList(),
      );
      expect(
        snapshot.topFavorites.map((q) => q.id).toList(),
        ['c_5', 'e_5', 'f_5'],
      );
    });

    test('topFavorites preserves stability when ties sit at rank 2 and 3', () {
      final quotes = [
        Quote(
          id: 't1',
          content: '1',
          date: '2026-08-01T08:00:00',
          favoriteCount: 3,
        ),
        Quote(
          id: 't2',
          content: '2',
          date: '2026-08-01T09:00:00',
          favoriteCount: 3,
        ),
        Quote(
          id: 't3',
          content: '3',
          date: '2026-08-01T10:00:00',
          favoriteCount: 3,
        ),
        Quote(
          id: 'top',
          content: '4',
          date: '2026-08-01T11:00:00',
          favoriteCount: 9,
        ),
      ];

      final snapshot = ExplorePeriodStatsSnapshot.compute(quotes);
      expect(
        snapshot.topFavorites.map((q) => q.id).toList(),
        _baselineTopFavorites(quotes).map((q) => q.id).toList(),
      );
      expect(
        snapshot.topFavorites.map((q) => q.id).toList(),
        ['top', 't1', 't2'],
      );
    });

    test('activeDays matches baseline DateTime.parse with timezone offsets',
        () {
      final quotes = [
        Quote(id: '1', content: 'a', date: '2026-08-01T23:30:00+02:00'),
        Quote(id: '2', content: 'b', date: '2026-08-01T21:30:00Z'),
        Quote(id: '3', content: 'c', date: '2026-08-02T01:00:00-05:00'),
        Quote(id: '4', content: 'd', date: '2026-08-03T12:00:00'),
        Quote(id: '5', content: 'e', date: '2026-08-03T18:45:00'),
      ];

      final snapshot = ExplorePeriodStatsSnapshot.compute(quotes);
      expect(snapshot.activeDays, _baselineActiveDays(quotes));
    });

    test(
        'pre-parses recentNotes dates, word counts, highlights, and notesPreview in one pass',
        () {
      final longContent = '很长的笔记正文\n' * 15;
      final quotes = [
        Quote(
          id: 'q1',
          content: longContent,
          date: '2026-08-10T08:15:00',
          lastModified: '2026-08-10T09:30:00',
          dayPeriod: 'morning',
          weather: 'clear',
          tagIds: const ['tag_a', 'tag_b'],
          favoriteCount: 1,
        ),
        Quote(
          id: 'q2',
          content: '第二条笔记',
          date: '2026-08-10T14:00:00',
          lastModified: 'invalid-date',
          dayPeriod: 'morning',
          weather: 'clear',
          tagIds: const ['tag_b'],
          favoriteCount: 4,
        ),
        Quote(
          id: 'q3',
          content: '第三条笔记',
          date: '2026-08-11T20:00:00',
          dayPeriod: 'night',
          weather: 'rain',
          tagIds: const ['tag_b'],
          favoriteCount: 2,
        ),
        Quote(
          id: 'q4',
          content: '第四条笔记',
          date: '2026-08-12T21:00:00',
          favoriteCount: 0,
        ),
      ];

      final snapshot = ExplorePeriodStatsSnapshot.compute(quotes);
      final expectedWords =
          quotes.fold<int>(0, (sum, q) => sum + q.content.length);

      expect(snapshot.totalWordCount, expectedWords);
      expect(snapshot.avgWords, (expectedWords / quotes.length).round());
      expect(snapshot.activeDays, 3);
      expect(snapshot.mostDayPeriod, 'morning');
      expect(snapshot.mostWeather, 'sunny');
      expect(snapshot.topTagId, 'tag_b');

      // recentNotes 只缓存前 3 条并预解析创建/修改时间
      expect(snapshot.recentNotes, hasLength(3));
      expect(snapshot.recentNotes[0].quote.id, 'q1');
      expect(snapshot.recentNotes[0].createdAt, DateTime(2026, 8, 10, 8, 15));
      expect(
        snapshot.recentNotes[0].lastModifiedAt,
        DateTime(2026, 8, 10, 9, 30),
      );
      expect(snapshot.recentNotes[1].lastModifiedAt, isNull);
      expect(snapshot.recentNotes[2].lastModifiedAt, isNull);

      // notesPreview 最多 5 条，长文本截断 80 字加省略号且替换换行
      expect(snapshot.notesPreview, isNotNull);
      final lines = snapshot.notesPreview!.split('\n');
      expect(lines, hasLength(4));
      expect(lines.first, endsWith('…'));
      expect(lines.first.length, 2 + 80 + 1); // '- ' + 80 chars + '…'

      // contentFingerprint 与顺序无关（XOR）
      final reversedSnapshot =
          ExplorePeriodStatsSnapshot.compute(quotes.reversed.toList());
      expect(reversedSnapshot.contentFingerprint, snapshot.contentFingerprint);
    });
  });
}
