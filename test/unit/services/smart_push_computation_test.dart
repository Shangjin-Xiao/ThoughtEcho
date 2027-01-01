library;

import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/services/smart_push_computation.dart';

Quote _quote({
  required String id,
  required DateTime date,
  String? location,
  String? weather,
  List<String> tagIds = const [],
}) {
  return Quote(
    id: id,
    content: 'note-$id',
    date: date.toIso8601String(),
    location: location,
    weather: weather,
    tagIds: tagIds,
  );
}

void main() {
  group('smart push typed candidate helpers', () {
    final now = DateTime(2026, 3, 13, 9, 0);

    test('buildTypedCandidates keeps strongest match reason and filters tags',
        () {
      final yearAgo = _quote(
        id: 'year',
        date: DateTime(2025, 3, 13, 9, 0),
        location: '中国,上海市,上海市,浦东新区',
        tagIds: const ['keep'],
      );
      final random = _quote(
        id: 'random',
        date: DateTime(2026, 2, 20, 9, 0),
        tagIds: const ['drop'],
      );

      final typed = buildTypedCandidates(
        notes: [yearAgo, random],
        now: now,
        enabledPastNoteTypes: const {
          PastNoteType.yearAgoToday,
          PastNoteType.randomMemory,
        },
        recentPushedIds: const {},
        random: Random(1),
        requiredTagIds: const ['keep'],
      );

      expect(typed, hasLength(1));
      expect(typed.first.note.id, 'year');
      expect(typed.first.contentType, 'yearAgoToday');
      expect(typed.first.title, '📅 1年前的今天');
    });

    test('tag filtering keeps a type when another matching note exists', () {
      final matching = _quote(
        id: 'match',
        date: DateTime(2025, 3, 13, 9, 0),
        tagIds: const ['keep'],
      );
      final nonMatching = _quote(
        id: 'drop',
        date: DateTime(2025, 3, 13, 9, 1),
        tagIds: const ['drop'],
      );

      final typed = buildTypedCandidates(
        notes: [matching, nonMatching],
        now: now,
        enabledPastNoteTypes: const {PastNoteType.yearAgoToday},
        recentPushedIds: const {},
        random: Random(0),
        requiredTagIds: const ['keep'],
      );

      expect(typed, hasLength(1));
      expect(typed.single.note.id, 'match');
    });

    test(
        'same weather respects explicit weather filters even with current weather',
        () {
      final rainy = _quote(
        id: 'rain',
        date: DateTime(2026, 3, 1, 9, 0),
        weather: '大雨',
      );
      final sunny = _quote(
        id: 'sun',
        date: DateTime(2026, 3, 2, 9, 0),
        weather: '晴',
      );

      final typed = buildTypedCandidates(
        notes: [rainy, sunny],
        now: now,
        enabledPastNoteTypes: const {PastNoteType.sameWeather},
        recentPushedIds: const {},
        random: Random(2),
        currentWeather: '晴',
        weatherFilters: const {WeatherFilterType.rain},
      );

      expect(typed, hasLength(1));
      expect(typed.first.note.id, 'rain');
      expect(typed.first.contentType, 'sameWeather');
    });

    test('same location and same weather exclude notes from today', () {
      final sameDayLocation = _quote(
        id: 'today-location',
        date: DateTime(2026, 3, 13, 8, 0),
        location: '中国,上海市,上海市,浦东新区',
      );
      final olderLocation = _quote(
        id: 'old-location',
        date: DateTime(2026, 3, 10, 8, 0),
        location: '中国,上海市,上海市,浦东新区',
      );
      final sameDayWeather = _quote(
        id: 'today-weather',
        date: DateTime(2026, 3, 13, 7, 0),
        weather: '晴',
      );
      final olderWeather = _quote(
        id: 'old-weather',
        date: DateTime(2026, 3, 10, 7, 0),
        weather: '晴',
      );

      final locationCandidates = buildTypedCandidates(
        notes: [sameDayLocation, olderLocation],
        now: now,
        enabledPastNoteTypes: const {PastNoteType.sameLocation},
        recentPushedIds: const {},
        random: Random(3),
        currentLocation: '中国,上海市,上海市,浦东新区',
      );
      final weatherCandidates = buildTypedCandidates(
        notes: [sameDayWeather, olderWeather],
        now: now,
        enabledPastNoteTypes: const {PastNoteType.sameWeather},
        recentPushedIds: const {},
        random: Random(4),
        currentWeather: '晴',
      );

      expect(locationCandidates.single.note.id, 'old-location');
      expect(weatherCandidates.single.note.id, 'old-weather');
    });

    test('smart filter skips today-pushed notes when another match exists', () {
      final yearAgo = _quote(
        id: 'year',
        date: DateTime(2025, 3, 13, 9, 0),
      );
      final olderYearAgo = _quote(
        id: 'older-year',
        date: DateTime(2024, 3, 13, 9, 0),
      );

      final result = runSmartPushFilters(
        SmartPushFilterInput(
          candidates: [yearAgo, olderYearAgo],
          now: now,
          recentlyPushedIds: const {},
          todayPushedIds: const {'year'},
        ),
      );

      expect(result.selectedYearAgo?.id, 'older-year');
    });

    test('custom typed candidates keep existing unweighted priorities', () {
      final favoredMonthAgo = Quote(
        id: 'favored',
        content: 'note-favored',
        date: DateTime(2026, 2, 13, 9, 0).toIso8601String(),
        favoriteCount: 99,
      );
      final yearAgo = _quote(
        id: 'year',
        date: DateTime(2025, 3, 13, 9, 0),
      );

      final typed = buildTypedCandidates(
        notes: [favoredMonthAgo, yearAgo],
        now: now,
        enabledPastNoteTypes: const {
          PastNoteType.yearAgoToday,
          PastNoteType.monthAgoToday,
        },
        recentPushedIds: const {},
        random: Random(7),
      );

      expect(typed.first.note.id, 'year');
      expect(typed.first.priority, 100);
    });

    test('strict exclusion returns no note instead of repeating same-day push',
        () {
      final onlyCandidate = _quote(
        id: 'year',
        date: DateTime(2025, 3, 13, 9, 0),
      );

      final selected = selectSmartPushNote(
        [onlyCandidate],
        const {},
        Random(6),
        strictExcludedIds: const {'year'},
      );

      expect(selected, isNull);
    });

    test('candidate score includes favorite count and content engagement', () {
      final plain = _quote(
        id: 'plain',
        date: DateTime(2026, 2, 13, 9, 0),
      );
      final favored = Quote(
        id: 'favored',
        content: 'note-favored',
        date: DateTime(2026, 2, 13, 9, 0).toIso8601String(),
        favoriteCount: 8,
      );

      final plainScore = scoreSmartPushCandidate(
        basePriority: 75,
        note: plain,
        contentTypeScore: 0.5,
      );
      final favoredScore = scoreSmartPushCandidate(
        basePriority: 70,
        note: favored,
        contentTypeScore: 0.8,
      );

      expect(favoredScore, greaterThan(plainScore));
    });

    test(
        'SmartPushCandidateIndex matches legacy buildTypedCandidates, filterRandomMemory, and filterSameTimeOfDay with identical RNG consumption across multi-day slots',
        () {
      final notes = <Quote>[
        for (var i = 0; i < 180; i++)
          Quote(
            id: 'note-$i',
            content: '测试笔记内容 $i ${i % 5 == 0 ? "长文本段落" * 8 : ""}',
            date: DateTime(
              2024 + (i % 3),
              (i % 12) + 1,
              (i % 28) + 1,
              (i * 3) % 24,
              (i * 11) % 60,
            ).toIso8601String(),
            location: i % 3 == 0
                ? '中国,示例省,示例市,示例区'
                : (i % 3 == 1 ? '中国,示例省,示例市,对照区' : null),
            weather: switch (i % 4) {
              0 => '小雨',
              1 => '晴',
              2 => '多云',
              _ => null,
            },
            tagIds: i.isEven ? const ['tag-a'] : const ['tag-b'],
            favoriteCount: i % 7,
          ),
        // Explicit historical fixtures for yearAgoToday (March 13-15 in 2024/2025)
        Quote(
          id: 'year-ago-13',
          content: '去年今日 3 月 13 日历史笔记',
          date: DateTime(2024, 3, 13, 8, 15).toIso8601String(),
          location: '中国,示例省,示例市,示例区',
          weather: '小雨',
          tagIds: const ['tag-a'],
        ),
        Quote(
          id: 'year-ago-14',
          content: '去年今日 3 月 14 日历史笔记',
          date: DateTime(2025, 3, 14, 14, 15).toIso8601String(),
          location: '中国,示例省,示例市,示例区',
          weather: '小雨',
          tagIds: const ['tag-a'],
        ),
        Quote(
          id: 'year-ago-15',
          content: '去年今日 3 月 15 日历史笔记',
          date: DateTime(2024, 3, 15, 20, 15).toIso8601String(),
          location: '中国,示例省,示例市,示例区',
          weather: '小雨',
          tagIds: const ['tag-a'],
        ),
        // Explicit historical fixtures for sameTimeOfDay (within 30 min of 08:15, 14:15, 20:15)
        // plus same-day & out-of-window exclusion controls
        Quote(
          id: 'same-time-0815',
          content: '同时间段 08:10 历史笔记',
          date: DateTime(2025, 5, 1, 8, 10).toIso8601String(),
          tagIds: const ['tag-a'],
        ),
        Quote(
          id: 'same-time-1415',
          content: '同时间段 14:20 历史笔记',
          date: DateTime(2025, 5, 2, 14, 20).toIso8601String(),
          tagIds: const ['tag-a'],
        ),
        Quote(
          id: 'same-time-2015',
          content: '同时间段 20:05 历史笔记',
          date: DateTime(2025, 5, 3, 20, 5).toIso8601String(),
          tagIds: const ['tag-a'],
        ),
        Quote(
          id: 'same-day-0815',
          content: '当天同时刻排除对照笔记',
          date: DateTime(2026, 3, 13, 8, 15).toIso8601String(),
          tagIds: const ['tag-a'],
        ),
        Quote(
          id: 'out-of-window-0930',
          content: '超窗排除对照笔记',
          date: DateTime(2025, 5, 4, 9, 30).toIso8601String(),
          tagIds: const ['tag-a'],
        ),
      ];

      const weatherFilters = <WeatherFilterType>{WeatherFilterType.rain};
      const currentLocation = '中国,示例省,示例市,示例区';
      const currentWeather = '小雨';
      const enabledTypes = <PastNoteType>{
        PastNoteType.yearAgoToday,
        PastNoteType.monthAgoToday,
        PastNoteType.weekAgoToday,
        PastNoteType.sameLocation,
        PastNoteType.sameWeather,
      };
      const scores = <String, double>{
        'yearAgoToday': 0.9,
        'monthAgoToday': 0.7,
        'weekAgoToday': 0.6,
        'sameLocation': 0.8,
        'sameWeather': 0.75,
      };

      final index = SmartPushCandidateIndex(
        notes: notes,
        currentLocation: currentLocation,
        currentWeather: currentWeather,
        weatherFilters: weatherFilters,
      );

      var matchedYearAgoSlots = 0;
      var matchedSameTimeSlots = 0;

      for (var slotOffset = 0; slotOffset < 9; slotOffset++) {
        final slotTime = DateTime(
          2026,
          3,
          13 + (slotOffset ~/ 3),
          8 + (slotOffset % 3) * 6,
          15,
        );
        final recent = <String>{'note-${slotOffset * 2}'};
        final strictExcluded = <String>{'note-${slotOffset * 2 + 1}'};

        final rngLegacy = Random(1000 + slotOffset);
        final rngIndexed = Random(1000 + slotOffset);

        final legacyCandidates = buildTypedCandidates(
          notes: notes,
          now: slotTime,
          enabledPastNoteTypes: enabledTypes,
          recentPushedIds: recent,
          random: rngLegacy,
          strictExcludedIds: strictExcluded,
          requiredTagIds: const ['tag-a'],
          currentLocation: currentLocation,
          currentWeather: currentWeather,
          weatherFilters: weatherFilters,
          smartContentTypeScores: scores,
        );
        final indexedCandidates = index.buildTypedCandidates(
          now: slotTime,
          enabledPastNoteTypes: enabledTypes,
          recentPushedIds: recent,
          random: rngIndexed,
          strictExcludedIds: strictExcluded,
          requiredTagIds: const ['tag-a'],
          smartContentTypeScores: scores,
        );

        expect(
          indexedCandidates
              .map((c) =>
                  '${c.note.id}:${c.contentType}:${c.title}:${c.priority}')
              .toList(),
          equals(
            legacyCandidates
                .map(
                  (c) =>
                      '${c.note.id}:${c.contentType}:${c.title}:${c.priority}',
                )
                .toList(),
          ),
        );
        // RNG stream position must also remain identical after selection
        expect(rngIndexed.nextInt(1 << 30), equals(rngLegacy.nextInt(1 << 30)));

        expect(
          index
              .randomMemory(slotTime, Random(5000 + slotOffset))
              .map((n) => n.id)
              .toList(),
          equals(
            filterRandomMemory(notes, slotTime, Random(5000 + slotOffset))
                .map((n) => n.id)
                .toList(),
          ),
        );
        final yearAgoIds =
            index.yearAgoToday(slotTime).map((n) => n.id).toList();
        expect(
          yearAgoIds,
          equals(filterYearAgoToday(notes, slotTime).map((n) => n.id).toList()),
        );
        if (yearAgoIds.contains('year-ago-${slotTime.day}')) {
          matchedYearAgoSlots++;
        }

        final sameTimeIds =
            index.sameTimeOfDay(slotTime).map((n) => n.id).toList();
        expect(
          sameTimeIds,
          equals(
              filterSameTimeOfDay(notes, slotTime).map((n) => n.id).toList()),
        );
        final expectedTimeId = switch (slotTime.hour) {
          8 => 'same-time-0815',
          14 => 'same-time-1415',
          _ => 'same-time-2015',
        };
        expect(sameTimeIds, contains(expectedTimeId));
        expect(sameTimeIds, isNot(contains('out-of-window-0930')));
        if (slotTime.year == 2026 &&
            slotTime.month == 3 &&
            slotTime.day == 13) {
          expect(sameTimeIds, isNot(contains('same-day-0815')));
        }
        matchedSameTimeSlots++;
      }

      expect(matchedYearAgoSlots, equals(9));
      expect(matchedSameTimeSlots, equals(9));
    });

    test(
        'SmartPushCandidateIndex skips eager location/weather indexing when disabled and lazily builds if queried',
        () {
      final notes = <Quote>[
        Quote(
          id: 'loc-1',
          content: '同地点同天气',
          date: DateTime(2025, 3, 13, 9).toIso8601String(),
          location: '中国,示例省,示例市,示例区',
          weather: '小雨',
          tagIds: const ['tag-a'],
        ),
        Quote(
          id: 'year-1',
          content: '去年今日',
          date: DateTime(2025, 3, 13, 10).toIso8601String(),
          location: '中国,示例省,示例市,其他区',
          weather: '晴',
          tagIds: const ['tag-a'],
        ),
      ];
      final now = DateTime(2026, 3, 13, 8);
      final index = SmartPushCandidateIndex(
        notes: notes,
        currentLocation: '中国,示例省,示例市,示例区',
        currentWeather: '小雨',
        weatherFilters: const {WeatherFilterType.rain},
        indexLocation: false,
        indexWeather: false,
      );

      final dateOnly = index.buildTypedCandidates(
        now: now,
        enabledPastNoteTypes: const {PastNoteType.yearAgoToday},
        recentPushedIds: const {},
        random: Random(42),
      );
      expect(
        index.yearAgoToday(now).map((n) => n.id),
        equals(['loc-1', 'year-1']),
      );
      expect(dateOnly.single.note.id, anyOf('loc-1', 'year-1'));

      expect(index.countSameLocationNotes(now), equals(1));
      expect(
        index.sameLocationNotes(now).map((n) => n.id),
        equals(['loc-1']),
      );
      expect(
        index.sameWeatherNotes(now).map((n) => n.id),
        equals(['loc-1']),
      );
    });

    test(
        'runSmartPushFilters evaluates all 6 dimensions in a single pass and respects todayPushedIds',
        () {
      final notes = <Quote>[
        _quote(
          id: 'year-1',
          date: DateTime(2025, 3, 13, 9, 0),
        ),
        _quote(
          id: 'month-1',
          date: DateTime(2026, 2, 13, 9, 0),
        ),
        _quote(
          id: 'week-1',
          date: DateTime(2026, 3, 6, 9, 0),
        ),
        _quote(
          id: 'time-1',
          date: DateTime(2026, 1, 5, 9, 10),
        ),
        _quote(
          id: 'loc-pushed-today',
          date: DateTime(2025, 11, 2, 14, 0),
          location: '中国,示例省,示例市,示例区',
        ),
        _quote(
          id: 'loc-eligible',
          date: DateTime(2025, 11, 3, 14, 0),
          location: '中国,示例省,示例市,示例区',
        ),
        _quote(
          id: 'loc-today-excluded',
          date: DateTime(2026, 3, 13, 8, 0),
          location: '中国,示例省,示例市,示例区',
        ),
        _quote(
          id: 'weather-rain',
          date: DateTime(2025, 10, 4, 15, 0),
          weather: '小雨',
        ),
        _quote(
          id: 'weather-sun',
          date: DateTime(2025, 10, 5, 15, 0),
          weather: '晴',
        ),
      ];

      final result = runSmartPushFilters(
        SmartPushFilterInput(
          candidates: notes,
          now: now,
          recentlyPushedIds: const {},
          todayPushedIds: const {'loc-pushed-today'},
          currentLocation: '中国,示例省,示例市,示例区',
          currentWeather: '晴',
          weatherFilters: const {WeatherFilterType.rain},
        ),
      );

      expect(result.yearAgoQuotes.map((n) => n.id), equals(['year-1']));
      // monthAgoToday 统一排除同月跨年周年笔记（year-1 为去年 3 月 13 日，不应混入往月今日）
      expect(result.monthAgoQuotes.map((n) => n.id), equals(['month-1']));
      expect(result.weekAgoQuotes.map((n) => n.id), equals(['week-1']));
      expect(result.sameTimeQuotes.map((n) => n.id), contains('time-1'));
      expect(
        result.sameLocationQuotes.map((n) => n.id),
        equals(['loc-pushed-today', 'loc-eligible']),
      );
      expect(result.selectedSameLocation?.id, equals('loc-eligible'));
      expect(
          result.sameWeatherQuotes.map((n) => n.id), equals(['weather-rain']));
      expect(result.selectedSameWeather?.id, equals('weather-rain'));
    });

    test(
      'fixes canonical weather matching for drizzle/thunderstorm/snow_grains and cross-midnight sameTimeOfDay',
      () {
        expect(weatherMatches('drizzle', 'drizzle'), isTrue);
        expect(weatherMatches('drizzle', 'rain'), isTrue);
        expect(weatherMatches('thunderstorm', 'rain_shower'), isTrue);
        expect(weatherMatches('thunderstorm_heavy', 'thunderstorm'), isTrue);
        expect(weatherMatches('snow_grains', 'snow'), isTrue);
        expect(weatherMatches('partly_cloudy', 'cloudy'), isTrue);
        expect(weatherMatches('drizzle', 'clear'), isFalse);

        final midnightNow = DateTime(2026, 3, 13, 0, 10);
        final lateNightNote = _quote(
          id: 'late-night-2350',
          date: DateTime(2026, 2, 10, 23, 50),
        );
        final earlyMorningNote = _quote(
          id: 'early-0025',
          date: DateTime(2026, 2, 11, 0, 25),
        );
        final farNote = _quote(
          id: 'far-1200',
          date: DateTime(2026, 2, 12, 12, 0),
        );

        final matched = filterSameTimeOfDay(
          [lateNightNote, earlyMorningNote, farNote],
          midnightNow,
        );
        expect(
          matched.map((q) => q.id).toList(),
          equals(['late-night-2350', 'early-0025']),
        );

        final index = SmartPushCandidateIndex(
          notes: [lateNightNote, earlyMorningNote, farNote],
        );
        expect(
          index.sameTimeOfDay(midnightNow).map((q) => q.id).toList(),
          equals(['late-night-2350', 'early-0025']),
        );
      },
    );

    test(
      'buildTypedCandidates caps sameLocation priority at 50 for small DB even when note is old',
      () {
        final oldRare = _quote(
          id: 'old-rare-small-db',
          date: now.subtract(const Duration(days: 60)),
          location: '中国,示例省,示例市,远行区',
        );
        final smallDbNotes = <Quote>[
          oldRare,
          for (var i = 0; i < 10; i++)
            _quote(
              id: 'home-small-$i',
              date: now.subtract(Duration(days: 20 + i)),
              location: '中国,示例省,示例市,常驻区',
            ),
        ];

        final typed = buildTypedCandidates(
          notes: smallDbNotes,
          now: now,
          enabledPastNoteTypes: const {PastNoteType.sameLocation},
          recentPushedIds: const {},
          random: Random(9),
          currentLocation: '中国,示例省,示例市,远行区',
        );
        expect(typed, hasLength(1));
        expect(typed.single.note.id, 'old-rare-small-db');
        expect(typed.single.priority, lessThanOrEqualTo(50));
      },
    );

    test(
      'buildTypedCandidates caps sameLocation priority at 50 for recent notes even in large DB',
      () {
        final recentRare = _quote(
          id: 'recent-rare-large-db',
          date: now.subtract(const Duration(days: 5)),
          location: '中国,示例省,示例市,远行区',
        );
        final largeDbNotes = <Quote>[
          recentRare,
          for (var i = 0; i < 25; i++)
            _quote(
              id: 'home-large-$i',
              date: now.subtract(Duration(days: 20 + i)),
              location: '中国,示例省,示例市,常驻区',
            ),
        ];

        final typed = buildTypedCandidates(
          notes: largeDbNotes,
          now: now,
          enabledPastNoteTypes: const {PastNoteType.sameLocation},
          recentPushedIds: const {},
          random: Random(9),
          currentLocation: '中国,示例省,示例市,远行区',
        );
        expect(typed, hasLength(1));
        expect(typed.single.note.id, 'recent-rare-large-db');
        expect(typed.single.priority, lessThanOrEqualTo(50));
      },
    );
  });
}
