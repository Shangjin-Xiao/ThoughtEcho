part of '../smart_push_service.dart';

/// 内容选择 — 智能算法、候选筛选、过滤器
extension SmartPushContentSelection on SmartPushService {
  /// 智能内容选择 - SOTA 核心算法
  ///
  /// SOTA v2 策略：
  /// 1. 收集所有可用内容类型及其候选笔记
  /// 2. 使用 Thompson Sampling 选择最佳内容类型（探索-利用平衡）
  /// 3. 从选中类型中随机选择未推送的笔记
  /// 4. 返回选中内容及其类型（用于效果追踪）
  ///
  /// 笔记优先原则：智能推送的核心目标是推送用户自己的笔记，
  /// 每日一言仅作为完全无笔记时的最终兜底。
  Future<_SmartSelectResult> _smartSelectContent() async {
    final now = DateTime.now();

    // 使用 warning 级别确保后台 Isolate 中也能持久化到日志数据库
    AppLogger.w('智能选择：开始查询数据库...');
    final allNotes = await _databaseService.getQuotesForSmartPush(limit: 5000);
    AppLogger.w(
      '智能选择：数据库查询完成 (总笔记数: ${allNotes.length})',
    );
    final todayPushedIds = _getTodayPushedNoteIds();
    final contentTypeScores = await _analytics.getContentTypeScores();

    if (allNotes.isEmpty) {
      // 没有任何笔记时，回退到每日一言
      AppLogger.w('智能选择：数据库中无笔记，回退到每日一言');
      final resolvedDaily = await _fetchDailyQuoteResolved();
      if (resolvedDaily != null) {
        return _SmartSelectResult(
          note: resolvedDaily.quote,
          title: '📖 每日一言',
          isDailyQuote: true,
          contentType: 'dailyQuote',
          dailyQuoteData: resolvedDaily.quoteData,
          sourceNoteId: resolvedDaily.sourceNoteId,
          quoteSourceFingerprint: resolvedDaily.quoteSourceFingerprint,
        );
      }
      return _SmartSelectResult.empty();
    }

    // 进入后台计算前预先解析当前位置与天气参数（服务异常时按降级护栏返回 null，不中断调度）
    final currentLocation = await _loadCurrentLocationForMatching();
    final currentWeather = _loadCurrentWeatherForMatching();

    // 在 Isolate 中通过单趟 SmartPushCandidateIndex 完成全部 6 个维度的筛选，释放主线程
    final filterInput = SmartPushFilterInput(
      candidates: allNotes,
      now: now,
      recentlyPushedIds: _settings.recentlyPushedNoteIds.toSet(),
      todayPushedIds: todayPushedIds,
      currentLocation: currentLocation,
      currentWeather: currentWeather,
      weatherFilters: _settings.filterWeatherTypes,
    );

    SmartPushFilterResult filterResult;
    try {
      filterResult = await compute(runSmartPushFilters, filterInput);
    } catch (e) {
      // Isolate 失败时回退到主线程执行
      AppLogger.w('Isolate 筛选失败，回退到主线程: $e');
      filterResult = runSmartPushFilters(filterInput);
    }

    final sameLocationNotes = filterResult.sameLocationQuotes;
    final sameWeatherNotes = filterResult.sameWeatherQuotes;

    // 记录详细的筛选结果（使用 warning 级别确保后台可见）
    AppLogger.w(
      '智能选择筛选结果：'
      'yearAgo=${filterResult.yearAgoQuotes.length}, '
      'sameTime=${filterResult.sameTimeQuotes.length}, '
      'sameLocation=${sameLocationNotes.length}, '
      'sameWeather=${sameWeatherNotes.length}, '
      'monthAgo=${filterResult.monthAgoQuotes.length}, '
      'weekAgo=${filterResult.weekAgoQuotes.length}',
    );

    // SOTA: 收集所有可用的内容类型及其候选笔记
    // 分为两类：高价值用户笔记类型 vs 兜底内容
    final availableContent = <String, _ContentCandidate>{};
    final fallbackContent = <String, _ContentCandidate>{};

    // 1. 那年今日（最高优先级 - 有纪念意义）
    if (filterResult.selectedYearAgo != null) {
      final note = filterResult.selectedYearAgo!;
      final noteDate = note.tryParsedDate;
      final years = noteDate != null ? now.year - noteDate.year : 1;
      availableContent['yearAgoToday'] = _ContentCandidate(
        note: note,
        title: pickYearAgoTodayTitle(_random, years),
        priority: scoreSmartPushCandidate(
          basePriority: 100,
          note: note,
          contentTypeScore: contentTypeScores['yearAgoToday'] ?? 0.5,
        ).round(),
      );
    }

    // 2. 相同地点的笔记（动态 priority）
    if (filterResult.selectedSameLocation != null) {
      final note = filterResult.selectedSameLocation!;
      final locationPriority = calcLocationPriority(
        sameLocationNotes.length,
        allNotes.length,
      );
      availableContent['sameLocation'] = _ContentCandidate(
        note: note,
        title: pickSameLocationTitle(_random),
        priority: scoreSmartPushCandidate(
          basePriority: locationPriority,
          note: note,
          contentTypeScore: contentTypeScores['sameLocation'] ?? 0.5,
        ).round(),
      );
    }

    // 3. 往月今日
    if (filterResult.selectedMonthAgo != null) {
      final note = filterResult.selectedMonthAgo!;
      final noteDate = note.tryParsedDate;
      String title = '📅 往月今日';
      if (noteDate != null) {
        final monthsDiff =
            (now.year - noteDate.year) * 12 + (now.month - noteDate.month);
        if (monthsDiff > 0) {
          title = '📅 $monthsDiff个月前的今天';
        }
      }
      availableContent['monthAgoToday'] = _ContentCandidate(
        note: note,
        title: title,
        priority: scoreSmartPushCandidate(
          basePriority: 70,
          note: note,
          contentTypeScore: contentTypeScores['monthAgoToday'] ?? 0.5,
        ).round(),
      );
    }

    // 4. 上周今日
    if (filterResult.selectedWeekAgo != null) {
      final note = filterResult.selectedWeekAgo!;
      availableContent['weekAgoToday'] = _ContentCandidate(
        note: note,
        title: pickWeekAgoTodayTitle(_random),
        priority: scoreSmartPushCandidate(
          basePriority: 55,
          note: note,
          contentTypeScore: contentTypeScores['weekAgoToday'] ?? 0.5,
        ).round(),
      );
    }

    // 5. 相同天气的笔记
    if (filterResult.selectedSameWeather != null) {
      final note = filterResult.selectedSameWeather!;
      availableContent['sameWeather'] = _ContentCandidate(
        note: note,
        title: '🌤️ 同样的天气',
        priority: scoreSmartPushCandidate(
          basePriority: 40,
          note: note,
          contentTypeScore: contentTypeScores['sameWeather'] ?? 0.5,
        ).round(),
      );
    }

    // 6. 每日一言（低优先级可选推送，每天最多1条）
    // 只有今日尚未在智能推送中推送过每日一言时才加入候选
    if (!_hasDailyQuotePushedTodayInSmartPush()) {
      final resolvedDaily = await _fetchDailyQuoteResolved();
      if (resolvedDaily != null) {
        availableContent['dailyQuote'] = _ContentCandidate(
          note: resolvedDaily.quote,
          title: '📖 每日一言',
          priority: 30, // 低于所有用户笔记类型
          isDailyQuote: true,
          dailyQuoteData: resolvedDaily.quoteData,
          sourceNoteId: resolvedDaily.sourceNoteId,
          quoteSourceFingerprint: resolvedDaily.quoteSourceFingerprint,
        );
      }
    }

    // 7. 此时此刻（最低优先级兜底 - 仅当今日无推送且7天内无其他笔记可推时）
    if (filterResult.selectedSameTime != null) {
      final note = filterResult.selectedSameTime!;
      final noteDate = note.tryParsedDate;
      final title = noteDate != null
          ? pickSameTimeOfDayTitle(_random, noteDate, now)
          : '⏰ 此刻的回忆';
      // 放入兜底池，不直接加入 availableContent
      fallbackContent['sameTimeOfDay'] = _ContentCandidate(
        note: note,
        title: title,
        priority: scoreSmartPushCandidate(
          basePriority: 20,
          note: note,
          contentTypeScore: contentTypeScores['sameTimeOfDay'] ?? 0.5,
        ).round(),
      );
    }

    // SOTA: 按优先级排序并选择最高价值内容
    // 核心原则：一个推送只推一条，选择价值最高的
    if (availableContent.isNotEmpty) {
      final availableTypes = availableContent.keys.toList();

      AppLogger.w(
        '智能选择：可用内容类型 $availableTypes',
      );

      // 按优先级排序所有候选内容
      final sortedCandidates = availableContent.entries.toList()
        ..sort((a, b) => b.value.priority.compareTo(a.value.priority));

      // 选择优先级最高的内容
      final bestEntry = sortedCandidates.first;
      final bestType = bestEntry.key;
      final bestCandidate = bestEntry.value;

      // 特殊处理：那年今日有纪念意义，始终优先日志提示
      if (bestType == 'yearAgoToday') {
        AppLogger.w('智能选择：命中那年今日（优先级最高），优先推送');
      } else {
        AppLogger.w(
          '智能选择：选中 $bestType（优先级 ${bestCandidate.priority}）',
        );
      }

      return _SmartSelectResult(
        note: bestCandidate.note,
        title: bestCandidate.title,
        isDailyQuote: bestCandidate.isDailyQuote,
        contentType: bestType,
        priority: bestCandidate.priority.toDouble(),
        dailyQuoteData: bestCandidate.dailyQuoteData,
        sourceNoteId: bestCandidate.sourceNoteId,
        quoteSourceFingerprint: bestCandidate.quoteSourceFingerprint,
      );
    }

    // 所有高价值内容均未命中，检查是否可以使用「此时此刻」兜底
    // 条件：今日尚无任何推送 + 7天内无其他用户笔记可推送
    if (fallbackContent.containsKey('sameTimeOfDay')) {
      final hasPushed = _hasPushedToday();

      // 检查 7 天内是否有可推送的用户笔记
      // 使用已有的筛选结果判断（排除 sameTimeOfDay 本身）
      final hasRecentNotes = filterResult.yearAgoQuotes.isNotEmpty ||
          filterResult.monthAgoQuotes.isNotEmpty ||
          filterResult.weekAgoQuotes.isNotEmpty ||
          sameLocationNotes.isNotEmpty ||
          sameWeatherNotes.isNotEmpty;

      if (!hasPushed && !hasRecentNotes) {
        final sameTimeCandidate = fallbackContent['sameTimeOfDay']!;
        AppLogger.w(
          '智能选择：今日无推送且无高价值笔记，使用「此时此刻」兜底',
        );
        return _SmartSelectResult(
          note: sameTimeCandidate.note,
          title: sameTimeCandidate.title,
          isDailyQuote: false,
          contentType: 'sameTimeOfDay',
        );
      } else {
        AppLogger.w(
          '智能选择：跳过「此时此刻」(今日已推送: $hasPushed, 有其他笔记可推: $hasRecentNotes)',
        );
      }
    }

    // 最终兜底：每日一言
    AppLogger.w(
      '智能选择：所有筛选器均未命中 '
      '(总笔记数: ${allNotes.length})，回退到每日一言',
    );
    final resolvedDaily = await _fetchDailyQuoteResolved();
    if (resolvedDaily != null) {
      return _SmartSelectResult(
        note: resolvedDaily.quote,
        title: '📖 每日一言',
        isDailyQuote: true,
        contentType: 'dailyQuote',
        dailyQuoteData: resolvedDaily.quoteData,
        sourceNoteId: resolvedDaily.sourceNoteId,
        quoteSourceFingerprint: resolvedDaily.quoteSourceFingerprint,
      );
    }

    return _SmartSelectResult.empty();
  }

  /// 从候选列表中选择未被推送过的笔记
  Quote? _selectUnpushedNote(
    List<Quote> candidates, {
    Set<String> strictExcludedIds = const {},
  }) {
    return selectUnpushedNote(
      candidates,
      _settings.recentlyPushedNoteIds.toSet(),
      _random,
      strictExcludedIds: strictExcludedIds,
    );
  }

  /// 生成推送标题
  String _generateTitle(Quote note) {
    final now = DateTime.now();
    final noteDate = note.tryParsedDate;

    if (noteDate != null) {
      // 那年今日
      if (noteDate.month == now.month &&
          noteDate.day == now.day &&
          noteDate.year < now.year) {
        final years = now.year - noteDate.year;
        return pickYearAgoTodayTitle(_random, years);
      }

      // 往月今日
      if (noteDate.day == now.day &&
          noteDate.year == now.year &&
          noteDate.month < now.month) {
        final months = now.month - noteDate.month;
        return '📅 $months个月前的今天';
      }

      // 上周今日
      final weekAgo = now.subtract(const Duration(days: 7));
      if (noteDate.year == weekAgo.year &&
          noteDate.month == weekAgo.month &&
          noteDate.day == weekAgo.day) {
        return pickWeekAgoTodayTitle(_random);
      }
    }

    // 同地点
    if (note.location != null && note.location!.isNotEmpty) {
      return pickSameLocationTitle(_random);
    }

    // 同天气
    if (note.weather != null && note.weather!.isNotEmpty) {
      return '🌤️ 同样的天气';
    }

    return '💭 心迹';
  }

  /// 获取每日一言及其用于通知点击还原的原始快照元数据
  Future<
      ({
        Quote quote,
        Map<String, dynamic> quoteData,
        String? sourceNoteId,
        String? quoteSourceFingerprint,
      })?> _fetchDailyQuoteResolved() async {
    try {
      // 先尝试缓存
      var data = await _loadDailyQuoteData();
      if (data == null) return null;

      // 如果缓存的内容已经推送过，请求新的
      final cachedContent = data['hitokoto'] as String? ?? '';
      if (cachedContent.isNotEmpty &&
          _hasDailyQuoteContentPushed(cachedContent)) {
        AppLogger.d('缓存的每日一言已推送过，请求新内容');
        data = await _loadDailyQuoteData(preferCache: false);
        if (data == null) return null;
      }

      final fromWho = data['from_who'] as String? ?? '';
      final from = data['from'] as String? ?? '';
      final rawLocalId = data['local_quote_id'];
      final sourceNoteId =
          (rawLocalId is String && rawLocalId.isNotEmpty) ? rawLocalId : null;
      final rawFp = (data['quote_source_fingerprint'] as String?)?.trim() ?? '';
      return (
        quote: Quote(
          content: data['hitokoto'] as String,
          date: _now().toIso8601String(),
          sourceAuthor: fromWho,
          source: from.isNotEmpty ? from : null,
        ),
        quoteData: Map<String, dynamic>.from(data),
        sourceNoteId: sourceNoteId,
        quoteSourceFingerprint: rawFp.isNotEmpty ? rawFp : null,
      );
    } catch (e) {
      AppLogger.w('获取每日一言失败', error: e);
      return null;
    }
  }

  /// 获取每日一言
  ///
  /// 优先使用缓存，但如果缓存内容已推送过，则请求新内容。
  Future<Quote?> _fetchDailyQuote() async {
    final resolved = await _fetchDailyQuoteResolved();
    return resolved?.quote;
  }

  /// 获取候选推送笔记
  Future<List<Quote>> getCandidateNotes() async {
    final typedCandidates = await getTypedCandidateNotes();
    return typedCandidates.map((candidate) => candidate.note).toList();
  }

  Future<SmartPushCandidateIndex> _buildCandidateIndexForTypedSelection(
    List<Quote> allNotes,
  ) async {
    final enabledTypes = _settings.enabledPastNoteTypes;
    final needLocation =
        allNotes.isNotEmpty && enabledTypes.contains(PastNoteType.sameLocation);
    final needWeather =
        allNotes.isNotEmpty && enabledTypes.contains(PastNoteType.sameWeather);
    final currentLocation =
        needLocation ? await _loadCurrentLocationForMatching() : null;
    final currentWeather =
        needWeather ? _loadCurrentWeatherForMatching() : null;

    return SmartPushCandidateIndex(
      notes: allNotes,
      currentLocation: currentLocation,
      currentWeather: currentWeather,
      weatherFilters: _settings.filterWeatherTypes,
      indexLocation: needLocation,
      indexWeather: needWeather,
    );
  }

  List<TypedSmartPushCandidate> _buildTypedCandidatesFromIndex(
    SmartPushCandidateIndex candidateIndex, {
    DateTime? nowOverride,
  }) {
    if (candidateIndex.totalCount == 0) return [];
    final now = nowOverride ?? _now();
    return candidateIndex.buildTypedCandidates(
      now: now,
      enabledPastNoteTypes: _settings.enabledPastNoteTypes,
      recentPushedIds: _settings.recentlyPushedNoteIds.toSet(),
      random: _random,
      requiredTagIds: _settings.filterTagIds,
    );
  }

  Future<List<TypedSmartPushCandidate>> getTypedCandidateNotes({
    DateTime? nowOverride,
  }) async {
    final allNotes = await _databaseService.getQuotesForSmartPush(limit: 5000);
    if (allNotes.isEmpty) return [];

    final candidateIndex =
        await _buildCandidateIndexForTypedSelection(allNotes);
    return _buildTypedCandidatesFromIndex(
      candidateIndex,
      nowOverride: nowOverride,
    );
  }

  Future<String?> _loadCurrentLocationForMatching() async {
    try {
      final currentLocation = _locationService.getFormattedLocation();
      if (currentLocation.isNotEmpty) return currentLocation;

      await _locationService.init();
      final resolvedLocation = _locationService.getFormattedLocation();
      return resolvedLocation.isEmpty ? null : resolvedLocation;
    } catch (e) {
      AppLogger.w('加载当前位置用于智能推送匹配失败: $e');
      return null;
    }
  }

  String? _loadCurrentWeatherForMatching() {
    if (_weatherService == null) return null;
    try {
      final currentWeather = _weatherService!.currentWeather;
      if (currentWeather == null || currentWeather.isEmpty) return null;
      return currentWeather;
    } catch (e) {
      AppLogger.w('获取当前天气失败', error: e);
      return null;
    }
  }
}
