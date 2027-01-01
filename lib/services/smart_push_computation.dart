import 'dart:math';

import '../models/quote_model.dart';
import '../models/smart_push_settings.dart';

/// Input data for smart push filter computation in an isolate.
class SmartPushFilterInput {
  final List<Quote> candidates;
  final DateTime now;
  final Set<String> recentlyPushedIds;
  final Set<String> todayPushedIds;
  final String? currentLocation;
  final String? currentWeather;
  final Set<WeatherFilterType> weatherFilters;

  SmartPushFilterInput({
    required this.candidates,
    required this.now,
    required this.recentlyPushedIds,
    this.todayPushedIds = const {},
    this.currentLocation,
    this.currentWeather,
    this.weatherFilters = const {},
  });
}

/// Result of smart push filter computation from an isolate.
class SmartPushFilterResult {
  final List<Quote> yearAgoQuotes;
  final List<Quote> sameTimeQuotes;
  final List<Quote> monthAgoQuotes;
  final List<Quote> weekAgoQuotes;
  final List<Quote> sameLocationQuotes;
  final List<Quote> sameWeatherQuotes;
  final List<Quote> randomQuotes;
  final Quote? selectedYearAgo;
  final Quote? selectedSameTime;
  final Quote? selectedMonthAgo;
  final Quote? selectedWeekAgo;
  final Quote? selectedSameLocation;
  final Quote? selectedSameWeather;
  final Quote? selectedRandom;

  SmartPushFilterResult({
    required this.yearAgoQuotes,
    required this.sameTimeQuotes,
    required this.monthAgoQuotes,
    required this.weekAgoQuotes,
    this.sameLocationQuotes = const [],
    this.sameWeatherQuotes = const [],
    required this.randomQuotes,
    this.selectedYearAgo,
    this.selectedSameTime,
    this.selectedMonthAgo,
    this.selectedWeekAgo,
    this.selectedSameLocation,
    this.selectedSameWeather,
    this.selectedRandom,
  });
}

class TypedSmartPushCandidate {
  final Quote note;
  final String contentType;
  final String title;
  final int priority;

  const TypedSmartPushCandidate({
    required this.note,
    required this.contentType,
    required this.title,
    required this.priority,
  });
}

/// Top-level function for compute() — runs all smart push filters in isolate
/// via a single-pass O(N) [SmartPushCandidateIndex].
SmartPushFilterResult runSmartPushFilters(SmartPushFilterInput input) {
  final random = Random();
  final hasLocationCriteria =
      input.currentLocation != null && input.currentLocation!.trim().isNotEmpty;
  final hasWeatherCriteria = input.weatherFilters.isNotEmpty ||
      (input.currentWeather != null && input.currentWeather!.isNotEmpty);

  final candidateIndex = SmartPushCandidateIndex(
    notes: input.candidates,
    currentLocation: input.currentLocation,
    currentWeather: input.currentWeather,
    weatherFilters: input.weatherFilters,
    indexLocation: hasLocationCriteria,
    indexWeather: hasWeatherCriteria,
  );

  final yearAgoQuotes = candidateIndex.yearAgoToday(input.now);
  final sameTimeQuotes = candidateIndex.sameTimeOfDay(input.now);
  final monthAgoQuotes = candidateIndex.monthAgoToday(input.now);
  final weekAgoQuotes = candidateIndex.weekAgoToday(input.now);
  final sameLocationQuotes = hasLocationCriteria
      ? candidateIndex.sameLocationNotes(input.now)
      : const <Quote>[];
  final sameWeatherQuotes = hasWeatherCriteria
      ? candidateIndex.sameWeatherNotes(input.now)
      : const <Quote>[];

  return SmartPushFilterResult(
    yearAgoQuotes: yearAgoQuotes,
    sameTimeQuotes: sameTimeQuotes,
    monthAgoQuotes: monthAgoQuotes,
    weekAgoQuotes: weekAgoQuotes,
    sameLocationQuotes: sameLocationQuotes,
    sameWeatherQuotes: sameWeatherQuotes,
    randomQuotes: const [],
    selectedYearAgo: selectUnpushedNote(
      yearAgoQuotes,
      input.recentlyPushedIds,
      random,
      strictExcludedIds: input.todayPushedIds,
    ),
    selectedSameTime: selectUnpushedNote(
      sameTimeQuotes,
      input.recentlyPushedIds,
      random,
      strictExcludedIds: input.todayPushedIds,
    ),
    selectedMonthAgo: selectUnpushedNote(
      monthAgoQuotes,
      input.recentlyPushedIds,
      random,
      strictExcludedIds: input.todayPushedIds,
    ),
    selectedWeekAgo: selectUnpushedNote(
      weekAgoQuotes,
      input.recentlyPushedIds,
      random,
      strictExcludedIds: input.todayPushedIds,
    ),
    selectedSameLocation: sameLocationQuotes.isNotEmpty
        ? selectUnpushedNote(
            sameLocationQuotes,
            input.recentlyPushedIds,
            random,
            strictExcludedIds: input.todayPushedIds,
          )
        : null,
    selectedSameWeather: sameWeatherQuotes.isNotEmpty
        ? selectUnpushedNote(
            sameWeatherQuotes,
            input.recentlyPushedIds,
            random,
            strictExcludedIds: input.todayPushedIds,
          )
        : null,
    selectedRandom: null,
  );
}

/// Filters quotes from same month/day but an earlier year.
List<Quote> filterYearAgoToday(List<Quote> notes, DateTime now) {
  return notes.where((note) {
    final noteDate = note.tryParsedDate;
    if (noteDate == null) return false;
    return noteDate.month == now.month &&
        noteDate.day == now.day &&
        noteDate.year < now.year;
  }).toList();
}

/// Filters quotes created within ±30 minutes of current time (circular 1440m), excluding today.
List<Quote> filterSameTimeOfDay(List<Quote> notes, DateTime now) {
  final currentMinutes = now.hour * 60 + now.minute;

  return notes.where((note) {
    final noteDate = note.tryParsedDate;
    if (noteDate == null) return false;
    final noteMinutes = noteDate.hour * 60 + noteDate.minute;
    final diff = circularMinuteDiff(currentMinutes, noteMinutes);
    return diff <= 30 &&
        !(noteDate.year == now.year &&
            noteDate.month == now.month &&
            noteDate.day == now.day);
  }).toList();
}

/// Filters quotes from same day in previous months (excluding same-month cross-year anniversaries).
List<Quote> filterMonthAgoToday(List<Quote> notes, DateTime now) {
  return notes.where((note) {
    final noteDate = note.tryParsedDate;
    if (noteDate == null) return false;
    if (noteDate.month == now.month) return false;
    return noteDate.day == now.day &&
        (noteDate.year < now.year ||
            (noteDate.year == now.year && noteDate.month < now.month));
  }).toList();
}

/// Filters quotes from exactly one week ago.
List<Quote> filterWeekAgoToday(List<Quote> notes, DateTime now) {
  final weekAgo = now.subtract(const Duration(days: 7));
  return notes.where((note) {
    final noteDate = note.tryParsedDate;
    if (noteDate == null) return false;
    return noteDate.year == weekAgo.year &&
        noteDate.month == weekAgo.month &&
        noteDate.day == weekAgo.day;
  }).toList();
}

/// Shuffles and returns up to 5 random quotes older than 7 days.
List<Quote> filterRandomMemory(
  List<Quote> notes,
  DateTime now,
  Random random,
) {
  final sevenDaysAgo = now.subtract(const Duration(days: 7));
  final filtered = notes.where((note) {
    final noteDate = note.tryParsedDate;
    if (noteDate == null) return false;
    return noteDate.isBefore(sevenDaysAgo);
  }).toList();

  filtered.shuffle(random);
  return filtered.take(5).toList();
}

/// Selects a note not recently pushed, or random if all were pushed.
Quote? selectUnpushedNote(
  List<Quote> candidates,
  Set<String> recentlyPushedIds,
  Random random, {
  Set<String> strictExcludedIds = const {},
}) {
  return selectSmartPushNote(
    candidates,
    recentlyPushedIds,
    random,
    strictExcludedIds: strictExcludedIds,
  );
}

/// Selects a smart-push note while strictly excluding notes that must not be
/// repeated in the current context, such as notes already pushed today.
Quote? selectSmartPushNote(
  List<Quote> candidates,
  Set<String> recentlyPushedIds,
  Random random, {
  Set<String> strictExcludedIds = const {},
}) {
  final eligible = candidates
      .where(
        (note) => note.id == null || !strictExcludedIds.contains(note.id),
      )
      .toList();

  final unpushed = eligible
      .where(
        (note) => note.id == null || !recentlyPushedIds.contains(note.id),
      )
      .toList();

  if (unpushed.isNotEmpty) {
    unpushed.shuffle(random);
    return unpushed.first;
  }

  if (eligible.isNotEmpty) {
    final shuffled = List<Quote>.from(eligible);
    shuffled.shuffle(random);
    return shuffled.first;
  }

  return null;
}

double scoreSmartPushCandidate({
  required int basePriority,
  required Quote note,
  double contentTypeScore = 0.5,
}) {
  final normalizedTypeScore = contentTypeScore.clamp(0.0, 1.0);
  final engagementBonus = (normalizedTypeScore - 0.5) * 20;
  final favoriteBonus = min(log(note.favoriteCount + 1) / ln2 * 4, 16);

  return basePriority + engagementBonus + favoriteBonus;
}

class _DatedQuote {
  final Quote note;
  final DateTime date;
  final int minuteOfDay;

  _DatedQuote(this.note, this.date)
      : minuteOfDay = date.hour * 60 + date.minute;

  bool isHistoricalOn(DateTime now) => !(date.year == now.year &&
      date.month == now.month &&
      date.day == now.day);
}

/// 单次 O(N) 预索引的智能推送候选池，供一次预调度周期内跨多日多槽位零重复解析查询。
///
/// 保持与逐槽位调用 [filterYearAgoToday] / [filterMonthAgoToday] / [filterWeekAgoToday] /
/// [filterSameLocationNotes] / [filterSameWeatherNotes] / [filterRandomMemory] /
/// [filterSameTimeOfDay] 完全一致的候选顺序与 [Random] 调用序列。
class SmartPushCandidateIndex {
  final int totalCount;
  final bool hasNullIdNote;
  final String? _currentLocation;
  final String? _currentWeather;
  final Set<WeatherFilterType> _weatherFilters;
  final List<_DatedQuote> _allDated = <_DatedQuote>[];
  final Map<int, List<_DatedQuote>> _byMonthDay = <int, List<_DatedQuote>>{};
  final Map<int, List<_DatedQuote>> _byDayOfMonth = <int, List<_DatedQuote>>{};
  final List<_DatedQuote> _matchingLocationDated = <_DatedQuote>[];
  final List<_DatedQuote> _matchingWeatherDated = <_DatedQuote>[];
  bool _locationIndexed = false;
  bool _weatherIndexed = false;

  SmartPushCandidateIndex({
    required List<Quote> notes,
    String? currentLocation,
    String? currentWeather,
    Set<WeatherFilterType> weatherFilters = const {},
    bool indexLocation = true,
    bool indexWeather = true,
  })  : totalCount = notes.length,
        hasNullIdNote = notes.any((n) => n.id == null),
        _currentLocation = currentLocation,
        _currentWeather = currentWeather,
        _weatherFilters = weatherFilters {
    final targetDistrictLower =
        indexLocation ? _resolveTargetDistrictLower(currentLocation) : null;
    final hasTargetDistrict =
        targetDistrictLower != null && targetDistrictLower.isNotEmpty;

    final hasWeatherTypeFilters = indexWeather && weatherFilters.isNotEmpty;
    final loweredWeatherKeywords = hasWeatherTypeFilters
        ? _buildLoweredWeatherKeywords(weatherFilters)
        : const <String>[];
    final currentWeatherLower = (indexWeather &&
            !hasWeatherTypeFilters &&
            currentWeather != null &&
            currentWeather.isNotEmpty)
        ? currentWeather.toLowerCase()
        : null;

    for (final note in notes) {
      final noteDate = note.tryParsedDate;
      if (noteDate == null) continue;

      final dated = _DatedQuote(note, noteDate);
      _allDated.add(dated);
      (_byMonthDay[noteDate.month * 32 + noteDate.day] ??= <_DatedQuote>[])
          .add(dated);
      (_byDayOfMonth[noteDate.day] ??= <_DatedQuote>[]).add(dated);

      if (hasTargetDistrict &&
          note.location != null &&
          note.location!.isNotEmpty) {
        if (extractNormalizedDistrict(note.location!) == targetDistrictLower) {
          _matchingLocationDated.add(dated);
        }
      }

      if (indexWeather) {
        _matchAndRecordWeather(
          dated,
          hasWeatherTypeFilters: hasWeatherTypeFilters,
          loweredWeatherKeywords: loweredWeatherKeywords,
          currentWeatherLower: currentWeatherLower,
        );
      }
    }
    _locationIndexed = indexLocation;
    _weatherIndexed = indexWeather;
  }

  static String? _resolveTargetDistrictLower(String? currentLocation) =>
      (currentLocation != null && currentLocation.trim().isNotEmpty)
          ? extractNormalizedDistrict(currentLocation)
          : null;

  static List<String> _buildLoweredWeatherKeywords(
    Set<WeatherFilterType> weatherFilters,
  ) =>
      <String>[
        for (final weatherType in weatherFilters)
          for (final keyword in getWeatherKeywords(weatherType))
            keyword.toLowerCase(),
      ];

  void _matchAndRecordWeather(
    _DatedQuote dated, {
    required bool hasWeatherTypeFilters,
    required List<String> loweredWeatherKeywords,
    required String? currentWeatherLower,
  }) {
    final rawWeather = dated.note.weather;
    if (rawWeather == null || rawWeather.isEmpty) return;
    final lowerWeather = rawWeather.toLowerCase();
    if (hasWeatherTypeFilters) {
      if (loweredWeatherKeywords.any(lowerWeather.contains)) {
        _matchingWeatherDated.add(dated);
      }
    } else if (currentWeatherLower != null &&
        weatherMatches(currentWeatherLower, lowerWeather)) {
      _matchingWeatherDated.add(dated);
    }
  }

  void _ensureLocationIndexed() {
    if (_locationIndexed) return;
    _locationIndexed = true;
    final targetDistrictLower = _resolveTargetDistrictLower(_currentLocation);
    if (targetDistrictLower == null || targetDistrictLower.isEmpty) return;
    for (final dated in _allDated) {
      final location = dated.note.location;
      if (location != null &&
          location.isNotEmpty &&
          extractNormalizedDistrict(location) == targetDistrictLower) {
        _matchingLocationDated.add(dated);
      }
    }
  }

  void _ensureWeatherIndexed() {
    if (_weatherIndexed) return;
    _weatherIndexed = true;
    final hasWeatherTypeFilters = _weatherFilters.isNotEmpty;
    final loweredWeatherKeywords = hasWeatherTypeFilters
        ? _buildLoweredWeatherKeywords(_weatherFilters)
        : const <String>[];
    final currentWeather = _currentWeather;
    final currentWeatherLower = (!hasWeatherTypeFilters &&
            currentWeather != null &&
            currentWeather.isNotEmpty)
        ? currentWeather.toLowerCase()
        : null;
    if (!hasWeatherTypeFilters && currentWeatherLower == null) return;
    for (final dated in _allDated) {
      _matchAndRecordWeather(
        dated,
        hasWeatherTypeFilters: hasWeatherTypeFilters,
        loweredWeatherKeywords: loweredWeatherKeywords,
        currentWeatherLower: currentWeatherLower,
      );
    }
  }

  List<Quote> yearAgoToday(DateTime now) {
    final bucket = _byMonthDay[now.month * 32 + now.day];
    if (bucket == null || bucket.isEmpty) return const <Quote>[];
    return <Quote>[
      for (final d in bucket)
        if (d.date.year < now.year) d.note,
    ];
  }

  List<Quote> monthAgoToday(DateTime now) {
    final bucket = _byDayOfMonth[now.day];
    if (bucket == null || bucket.isEmpty) return const <Quote>[];
    return <Quote>[
      for (final d in bucket)
        if (d.date.month != now.month &&
            (d.date.year < now.year ||
                (d.date.year == now.year && d.date.month < now.month)))
          d.note,
    ];
  }

  List<Quote> weekAgoToday(DateTime now) {
    final weekAgo = now.subtract(const Duration(days: 7));
    final bucket = _byMonthDay[weekAgo.month * 32 + weekAgo.day];
    if (bucket == null || bucket.isEmpty) return const <Quote>[];
    return <Quote>[
      for (final d in bucket)
        if (d.date.year == weekAgo.year) d.note,
    ];
  }

  int countSameLocationNotes(DateTime now) {
    _ensureLocationIndexed();
    if (_matchingLocationDated.isEmpty) return 0;
    var count = 0;
    for (final d in _matchingLocationDated) {
      if (d.isHistoricalOn(now)) count++;
    }
    return count;
  }

  List<Quote> sameLocationNotes(DateTime now) {
    _ensureLocationIndexed();
    if (_matchingLocationDated.isEmpty) return const <Quote>[];
    return <Quote>[
      for (final d in _matchingLocationDated)
        if (d.isHistoricalOn(now)) d.note,
    ];
  }

  List<Quote> sameWeatherNotes(DateTime now) {
    _ensureWeatherIndexed();
    if (_matchingWeatherDated.isEmpty) return const <Quote>[];
    return <Quote>[
      for (final d in _matchingWeatherDated)
        if (d.isHistoricalOn(now)) d.note,
    ];
  }

  List<Quote> randomMemory(DateTime now, Random random) {
    if (_allDated.isEmpty) return const <Quote>[];
    final sevenDaysAgo = now.subtract(const Duration(days: 7));
    final filtered = <Quote>[
      for (final d in _allDated)
        if (d.date.isBefore(sevenDaysAgo)) d.note,
    ];
    filtered.shuffle(random);
    return filtered.take(5).toList();
  }

  List<Quote> sameTimeOfDay(DateTime now) {
    if (_allDated.isEmpty) return const <Quote>[];
    final currentMinutes = now.hour * 60 + now.minute;
    return <Quote>[
      for (final d in _allDated)
        if (circularMinuteDiff(currentMinutes, d.minuteOfDay) <= 30 &&
            d.isHistoricalOn(now))
          d.note,
    ];
  }

  List<TypedSmartPushCandidate> buildTypedCandidates({
    required DateTime now,
    required Set<PastNoteType> enabledPastNoteTypes,
    required Set<String> recentPushedIds,
    required Random random,
    Set<String> strictExcludedIds = const {},
    List<String> requiredTagIds = const [],
    Map<String, double>? smartContentTypeScores,
  }) {
    final locationNotes =
        enabledPastNoteTypes.contains(PastNoteType.sameLocation)
            ? sameLocationNotes(now)
            : const <Quote>[];
    final weatherNotes = enabledPastNoteTypes.contains(PastNoteType.sameWeather)
        ? sameWeatherNotes(now)
        : const <Quote>[];

    return _assembleTypedCandidates(
      totalNoteCount: totalCount,
      now: now,
      enabledPastNoteTypes: enabledPastNoteTypes,
      recentPushedIds: recentPushedIds,
      random: random,
      strictExcludedIds: strictExcludedIds,
      requiredTagIds: requiredTagIds,
      smartContentTypeScores: smartContentTypeScores,
      yearAgoSource: () => yearAgoToday(now),
      monthAgoSource: () => monthAgoToday(now),
      weekAgoSource: () => weekAgoToday(now),
      locationSource: () => locationNotes,
      weatherSource: () => weatherNotes,
    );
  }
}

List<TypedSmartPushCandidate> buildTypedCandidates({
  required List<Quote> notes,
  required DateTime now,
  required Set<PastNoteType> enabledPastNoteTypes,
  required Set<String> recentPushedIds,
  required Random random,
  Set<String> strictExcludedIds = const {},
  List<String> requiredTagIds = const [],
  String? currentLocation,
  String? currentWeather,
  Set<WeatherFilterType> weatherFilters = const {},
  Map<String, double>? smartContentTypeScores,
}) {
  final candidateIndex = SmartPushCandidateIndex(
    notes: notes,
    currentLocation: currentLocation,
    currentWeather: currentWeather,
    weatherFilters: weatherFilters,
    indexLocation: enabledPastNoteTypes.contains(PastNoteType.sameLocation),
    indexWeather: enabledPastNoteTypes.contains(PastNoteType.sameWeather),
  );
  return candidateIndex.buildTypedCandidates(
    now: now,
    enabledPastNoteTypes: enabledPastNoteTypes,
    recentPushedIds: recentPushedIds,
    random: random,
    strictExcludedIds: strictExcludedIds,
    requiredTagIds: requiredTagIds,
    smartContentTypeScores: smartContentTypeScores,
  );
}

List<TypedSmartPushCandidate> _assembleTypedCandidates({
  required int totalNoteCount,
  required DateTime now,
  required Set<PastNoteType> enabledPastNoteTypes,
  required Set<String> recentPushedIds,
  required Random random,
  required Set<String> strictExcludedIds,
  required List<String> requiredTagIds,
  required Map<String, double>? smartContentTypeScores,
  required List<Quote> Function() yearAgoSource,
  required List<Quote> Function() monthAgoSource,
  required List<Quote> Function() weekAgoSource,
  required List<Quote> Function() locationSource,
  required List<Quote> Function() weatherSource,
}) {
  final candidatesById = <String, TypedSmartPushCandidate>{};

  double effectiveScore(String contentType, int basePriority, Quote note) {
    if (smartContentTypeScores == null) {
      return basePriority.toDouble();
    }
    return scoreSmartPushCandidate(
      basePriority: basePriority,
      note: note,
      contentTypeScore: smartContentTypeScores[contentType] ?? 0.5,
    );
  }

  void addCandidate(
    String contentType,
    List<Quote> source,
    String Function(Quote note) titleBuilder,
    int priority,
  ) {
    final eligibleSource = requiredTagIds.isEmpty
        ? source
        : source
            .where((note) => note.tagIds.any(requiredTagIds.contains))
            .toList();

    final selected = selectUnpushedNote(
      eligibleSource,
      recentPushedIds,
      random,
      strictExcludedIds: strictExcludedIds,
    );
    if (selected == null || selected.id == null) return;

    final existing = candidatesById[selected.id!];
    if (existing != null) {
      final existingScore = effectiveScore(
        existing.contentType,
        existing.priority,
        existing.note,
      );
      final candidateScore = effectiveScore(contentType, priority, selected);
      if (existingScore > candidateScore ||
          (existingScore == candidateScore && existing.priority >= priority)) {
        return;
      }
    }

    candidatesById[selected.id!] = TypedSmartPushCandidate(
      note: selected,
      contentType: contentType,
      title: titleBuilder(selected),
      priority: priority,
    );
  }

  if (enabledPastNoteTypes.contains(PastNoteType.yearAgoToday)) {
    addCandidate(
      'yearAgoToday',
      yearAgoSource(),
      (note) {
        final noteDate = note.tryParsedDate;
        final years = noteDate != null ? now.year - noteDate.year : 1;
        return '📅 $years年前的今天';
      },
      100,
    );
  }

  if (enabledPastNoteTypes.contains(PastNoteType.monthAgoToday)) {
    addCandidate(
      'monthAgoToday',
      monthAgoSource(),
      (note) {
        final noteDate = note.tryParsedDate;
        final monthsDiff = noteDate == null
            ? 1
            : (now.year - noteDate.year) * 12 + (now.month - noteDate.month);
        return monthsDiff > 0 ? '📅 $monthsDiff个月前的今天' : '📅 往月今日';
      },
      70, // 上调：月度回忆有仪式感
    );
  }

  if (enabledPastNoteTypes.contains(PastNoteType.weekAgoToday)) {
    addCandidate(
      'weekAgoToday',
      weekAgoSource(),
      (_) => pickWeekAgoTodayTitle(random),
      55, // 上调
    );
  }

  if (enabledPastNoteTypes.contains(PastNoteType.sameLocation)) {
    final locationNotes = locationSource();
    // 动态评分：该地点笔记占比越低（故地重游），priority 越高；
    // 与首页统一执行小库（>=20条）及笔记年龄（>=14天）保护，未达标封顶 50。
    final rawLocationPriority =
        calcLocationPriority(locationNotes.length, totalNoteCount);
    final eligibleSource = requiredTagIds.isEmpty
        ? locationNotes
        : locationNotes
            .where((note) => note.tagIds.any(requiredTagIds.contains))
            .toList();
    final selected = selectUnpushedNote(
      eligibleSource,
      recentPushedIds,
      random,
      strictExcludedIds: strictExcludedIds,
    );
    if (selected != null && selected.id != null) {
      final noteDate = selected.tryParsedDate;
      final ageDays = noteDate == null ? 0 : now.difference(noteDate).inDays;
      final canPromote =
          totalNoteCount >= kSmallDbMinNotesForLocationPromotion &&
              ageDays >= kMinNoteAgeDaysForLocationPromotion;
      final effectiveLocationPriority = canPromote
          ? rawLocationPriority
          : min(rawLocationPriority, kCappedLocationPriority);
      final existing = candidatesById[selected.id!];
      final shouldReplace = existing == null ||
          effectiveScore('sameLocation', effectiveLocationPriority, selected) >
              effectiveScore(
                existing.contentType,
                existing.priority,
                existing.note,
              ) ||
          (effectiveScore(
                    'sameLocation',
                    effectiveLocationPriority,
                    selected,
                  ) ==
                  effectiveScore(
                    existing.contentType,
                    existing.priority,
                    existing.note,
                  ) &&
              effectiveLocationPriority > existing.priority);
      if (shouldReplace) {
        candidatesById[selected.id!] = TypedSmartPushCandidate(
          note: selected,
          contentType: 'sameLocation',
          title: pickSameLocationTitle(random),
          priority: effectiveLocationPriority,
        );
      }
    }
  }

  if (enabledPastNoteTypes.contains(PastNoteType.sameWeather)) {
    addCandidate(
      'sameWeather',
      weatherSource(),
      (_) => '🌤️ 同样的天气',
      40, // 下调：触发率高但情境相关性弱
    );
  }

  final typedCandidates = candidatesById.values.toList()
    ..sort((a, b) {
      final scoreCmp = effectiveScore(
        b.contentType,
        b.priority,
        b.note,
      ).compareTo(
        effectiveScore(a.contentType, a.priority, a.note),
      );
      if (scoreCmp != 0) return scoreCmp;
      return b.priority.compareTo(a.priority);
    });
  return typedCandidates;
}

List<Quote> filterSameLocationNotes(
  List<Quote> notes,
  DateTime now,
  String? currentLocation,
) {
  if (currentLocation == null || currentLocation.trim().isEmpty) {
    return [];
  }

  final currentDistrictLower = extractNormalizedDistrict(currentLocation);
  if (currentDistrictLower == null || currentDistrictLower.isEmpty) {
    return [];
  }

  return notes.where((note) {
    if (!_isHistoricalNote(note, now)) return false;
    if (note.location == null || note.location!.isEmpty) return false;
    final noteDistrictLower = extractNormalizedDistrict(note.location!);
    return noteDistrictLower != null &&
        noteDistrictLower == currentDistrictLower;
  }).toList();
}

List<Quote> filterSameWeatherNotes(
  List<Quote> notes,
  DateTime now, {
  String? currentWeather,
  Set<WeatherFilterType> weatherFilters = const {},
}) {
  final filteredByWeatherType = weatherFilters.isNotEmpty
      ? () {
          final loweredKeywords = <String>[
            for (final weatherType in weatherFilters)
              for (final keyword in getWeatherKeywords(weatherType))
                keyword.toLowerCase(),
          ];
          return notes.where((note) {
            if (!_isHistoricalNote(note, now)) return false;
            if (note.weather == null || note.weather!.isEmpty) return false;
            final lowerWeather = note.weather!.toLowerCase();
            return loweredKeywords.any(lowerWeather.contains);
          }).toList();
        }()
      : null;

  if (filteredByWeatherType != null) {
    return filteredByWeatherType;
  }

  if (currentWeather == null || currentWeather.isEmpty) {
    return [];
  }

  final currentWeatherLower = currentWeather.toLowerCase();
  return notes.where((note) {
    if (!_isHistoricalNote(note, now)) return false;
    if (note.weather == null || note.weather!.isEmpty) return false;
    return weatherMatches(currentWeatherLower, note.weather!.toLowerCase());
  }).toList();
}

final RegExp _districtRegex = RegExp(r'([^省市县]+(?:区|县|市))');
const int _maxDistrictCacheEntries = 512;
final Map<String, String?> _districtCache = <String, String?>{};
final Map<String, String?> _normalizedDistrictCache = <String, String?>{};

String? _computeDistrictUncached(String location) {
  if (location.contains(',')) {
    final parts = location.split(',');
    if (parts.length >= 4 && parts[3].trim().isNotEmpty) {
      return parts[3].trim();
    }
    if (parts.length >= 3 && parts[2].trim().isNotEmpty) {
      return parts[2].trim();
    }
  }

  if (location.contains('·')) {
    final parts = location.split('·');
    if (parts.length >= 2) {
      return parts[1].trim();
    }
  }

  final districtMatch = _districtRegex.firstMatch(location);
  if (districtMatch != null) {
    return districtMatch.group(1);
  }

  return location;
}

String? extractDistrict(String location) {
  if (_districtCache.containsKey(location)) {
    return _districtCache[location];
  }
  final extracted = _computeDistrictUncached(location);
  if (_districtCache.length >= _maxDistrictCacheEntries) {
    _districtCache.remove(_districtCache.keys.first);
  }
  _districtCache[location] = extracted;
  return extracted;
}

String? extractNormalizedDistrict(String location) {
  if (_normalizedDistrictCache.containsKey(location)) {
    return _normalizedDistrictCache[location];
  }
  final normalized = extractDistrict(location)?.toLowerCase();
  if (_normalizedDistrictCache.length >= _maxDistrictCacheEntries) {
    _normalizedDistrictCache.remove(_normalizedDistrictCache.keys.first);
  }
  _normalizedDistrictCache[location] = normalized;
  return normalized;
}

/// 小库与近期笔记「故地重游」统一保护常量（首页卡组与智能推送共享）。
const int kSmallDbMinNotesForLocationPromotion = 20;
const int kMinNoteAgeDaysForLocationPromotion = 14;
const int kCappedLocationPriority = 50;

/// 1440 分钟环形差值，修复 `23:45` 与 `00:15` 跨午夜漏匹配问题。
int circularMinuteDiff(int m1, int m2) {
  final diff = (m1 - m2).abs();
  return diff <= 720 ? diff : 1440 - diff;
}

const Map<String, String> _canonicalWeatherGroupMap = <String, String>{
  'clear': 'clear',
  'sunny': 'clear',
  'partly_cloudy': 'cloudy',
  'cloudy': 'cloudy',
  'fog': 'fog',
  'haze': 'fog',
  'drizzle': 'rain',
  'freezing_rain': 'rain',
  'rain': 'rain',
  'rain_shower': 'rain',
  'thunderstorm': 'rain',
  'thunderstorm_heavy': 'rain',
  'snow': 'snow',
  'snow_grains': 'snow',
  'snow_shower': 'snow',
};

/// 将天气 key 或多语言文案规范化至 5 大核心天气分组（`clear`/`cloudy`/`rain`/`snow`/`fog`）。
String? canonicalWeatherGroup(String? rawWeather) {
  if (rawWeather == null) return null;
  final low = rawWeather.trim().toLowerCase();
  if (low.isEmpty || low == 'unknown' || low == 'error') return null;
  final exact = _canonicalWeatherGroupMap[low];
  if (exact != null) return exact;
  if (low.contains('rain') ||
      low.contains('drizzle') ||
      low.contains('thunderstorm') ||
      low.contains('shower') ||
      low.contains('雨') ||
      low.contains('雷')) {
    return 'rain';
  }
  if (low.contains('snow') || low.contains('雪')) {
    return 'snow';
  }
  if (low.contains('fog') ||
      low.contains('haze') ||
      low.contains('雾') ||
      low.contains('霾')) {
    return 'fog';
  }
  if (low.contains('cloud') ||
      low.contains('overcast') ||
      low.contains('阴') ||
      low.contains('云')) {
    return 'cloudy';
  }
  if (low.contains('clear') || low.contains('sun') || low.contains('晴')) {
    return 'clear';
  }
  return null;
}

List<String> getWeatherKeywords(WeatherFilterType type) {
  switch (type) {
    case WeatherFilterType.clear:
      return ['晴', 'clear', 'sunny', '阳光'];
    case WeatherFilterType.cloudy:
      return ['多云', 'partly_cloudy', 'cloudy', 'overcast', '少云', '阴', '云'];
    case WeatherFilterType.rain:
      return [
        '雨',
        'rain',
        'drizzle',
        'freezing_rain',
        'rain_shower',
        'thunderstorm',
        'thunderstorm_heavy',
        '毛毛雨',
        '冻雨',
        '阵雨',
        '小雨',
        '大雨',
        '雷雨',
        '雷暴雨',
      ];
    case WeatherFilterType.snow:
      return [
        '雪',
        'snow',
        'snow_grains',
        'snow_shower',
        '雪粒',
        '阵雪',
        '小雪',
        '大雪'
      ];
    case WeatherFilterType.fog:
      return ['雾', 'fog', '霾', 'haze'];
  }
}

bool weatherMatches(String current, String target) {
  final cGroup = canonicalWeatherGroup(current);
  final tGroup = canonicalWeatherGroup(target);
  if (cGroup != null && tGroup != null) {
    return cGroup == tGroup;
  }
  return false;
}

bool _isHistoricalNote(Quote note, DateTime now) {
  final noteDate = note.tryParsedDate;
  if (noteDate == null) return false;
  return !(noteDate.year == now.year &&
      noteDate.month == now.month &&
      noteDate.day == now.day);
}

/// yearAgoToday 标题候选池（随机轮换）
String pickYearAgoTodayTitle(Random random, int years) {
  final pool = [
    '那年今日 · $years年前',
    '时光信笺，$years年前的你',
  ];
  return pool[random.nextInt(pool.length)];
}

/// weekAgoToday 标题候选池（随机轮换）
String pickWeekAgoTodayTitle(Random random) {
  final pool = [
    '七日前，你说…',
    '📅 一周前的今天',
  ];
  return pool[random.nextInt(pool.length)];
}

/// sameTimeOfDay 标题生成（显示具体时间关联）
///
/// 根据笔记日期计算时间跨度，生成如 "2年前的此刻" 或 "183天前的此刻" 的标题。
String pickSameTimeOfDayTitle(Random random, DateTime noteDate, DateTime now) {
  final daysDiff = now.difference(noteDate).inDays;
  final yearsDiff = now.year - noteDate.year;
  final monthsDiff =
      (now.year - noteDate.year) * 12 + now.month - noteDate.month;

  // 优先显示年份（如果超过1年）
  if (yearsDiff >= 1 && monthsDiff >= 12) {
    final pool = [
      '⏰ $yearsDiff年前的此刻',
      '时光倒流$yearsDiff年，此刻你写下',
      '$yearsDiff年前的这个时候',
    ];
    return pool[random.nextInt(pool.length)];
  }

  // 其次显示月份（如果超过1个月）
  if (monthsDiff >= 1) {
    final pool = [
      '⏰ $monthsDiff个月前的此刻',
      '$monthsDiff个月前的这个时候',
    ];
    return pool[random.nextInt(pool.length)];
  }

  // 显示天数（7天以上）
  if (daysDiff >= 7) {
    final pool = [
      '⏰ $daysDiff天前的此刻',
      '$daysDiff天前的这个时候',
    ];
    return pool[random.nextInt(pool.length)];
  }

  // 不到7天的情况（理论上不应命中，因为筛选器排除了当天）
  return '⏰ 此刻的回忆';
}

/// sameLocation 标题候选池（随机轮换）
String pickSameLocationTitle(Random random) {
  final pool = [
    '故地重游，旧事如新',
    '📍 你在这里写过',
    '这里，你曾留下文字',
  ];
  return pool[random.nextInt(pool.length)];
}

/// 根据相同地点笔记占比，动态计算 priority（25 ~ 75）。
///
/// 当该地点笔记占比低于低占比阈值（< 0.10）时，判断为故地重游，priority 趋向 75；
/// 当占比高于高占比阈值（> 0.40）时，判断为常驻地点，priority 趋向 25；
/// 中间区间线性插值。阈值基于百分比，不写死绝对数字。
int calcLocationPriority(int locationCount, int totalCount) {
  if (totalCount == 0 || locationCount == 0) return 50;
  final ratio = locationCount / totalCount;
  const lowThreshold = 0.10; // 低占比阈值：稀少地点（故地重游）
  const highThreshold = 0.40; // 高占比阈值：常驻地点
  if (ratio <= lowThreshold) return 75;
  if (ratio >= highThreshold) return 25;
  // 线性插值：ratio 从 0.10 → 0.40 对应 priority 75 → 25
  final t = (ratio - lowThreshold) / (highThreshold - lowThreshold);
  return (75 - t * 50).round().clamp(25, 75);
}
