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
        expect(
          index.sameTimeOfDay(slotTime).map((n) => n.id).toList(),
          equals(
              filterSameTimeOfDay(notes, slotTime).map((n) => n.id).toList()),
        );
      }
    });
  });
}
