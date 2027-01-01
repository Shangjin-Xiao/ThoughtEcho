part of '../smart_push_service.dart';

/// 内容选择 — 智能算法、候选筛选、过滤器
extension SmartPushContentSelection on SmartPushService {
  /// 智能内容选择 - 统一四阶段纯端侧推荐引擎（V2）
  ///
  /// 1. 告别通道内先随机盲抽，对所有通道候选联合执行 6 维白盒打分与跨端冷却；
  /// 2. 透传精确 GPS 经纬度与 POI 名称，支持 `<=500m` / 同 POI 故地重游；
  /// 3. 返回标尺校准后的 `gateScore` 兼容当日次推 `extraQualityFloor` 门控。
  Future<_SmartSelectResult> _smartSelectContent({
    double? minGateScore,
  }) async {
    final now = _now();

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

    // 进入后台计算前预先解析当前位置、经纬度/POI 与天气参数
    final currentLocation = await _loadCurrentLocationForMatching();
    final currentPos = _locationService.currentPosition;
    final currentPoiName = _locationService.currentPoiName;
    final currentWeather = _loadCurrentWeatherForMatching();

    final engineInput = MemorySmartPushEngineInput(
      notes: allNotes,
      now: now,
      currentLocation: currentLocation,
      currentLatitude: currentPos?.latitude,
      currentLongitude: currentPos?.longitude,
      currentPoiName: currentPoiName,
      currentWeather: currentWeather,
      filterSettings: _settings,
      contentTypeScores: contentTypeScores,
      ledgerSnapshot: _interactionLedger.snapshot(),
      strictExcludedIds: todayPushedIds,
      recentlyPushedIds: _settings.recentlyPushedNoteIds.toSet(),
      minGateScore: minGateScore,
    );

    MemoryScoredCandidate? topCandidate;
    try {
      topCandidate = await compute(runSmartPushEngineTopCandidate, engineInput);
    } catch (e) {
      // Isolate 失败时回退到主线程执行
      AppLogger.w('Isolate 统一推荐引擎执行失败，回退到主线程: $e');
      topCandidate = runSmartPushEngineTopCandidate(engineInput);
    }

    final hasPositiveFloor = minGateScore != null && minGateScore > 0;
    final isLowTierFallback = topCandidate != null &&
        (topCandidate.reason == HomeMemoryReason.randomMemory ||
            topCandidate.reason == HomeMemoryReason.sameTimeOfDay);
    // 当次推存在正质量门槛时，每日一言 priority=0 无法通过执行门槛，
    // 不得挤掉已通过门槛的兜底回忆。
    if (topCandidate != null && (!isLowTierFallback || hasPositiveFloor)) {
      final title = _buildTitleForScoredCandidate(topCandidate, now);
      AppLogger.w(
        '智能选择：统一引擎选中 ${topCandidate.contentTypeKey} '
        '(base=${topCandidate.basePriority}, '
        'rank=${topCandidate.rankScore.toStringAsFixed(1)}, '
        'gate=${topCandidate.gateScore.toStringAsFixed(1)}, '
        'synergy=${topCandidate.matchedReasons.length})',
      );
      return _SmartSelectResult(
        note: topCandidate.quote,
        title: title,
        isDailyQuote: false,
        contentType: topCandidate.contentTypeKey,
        priority: topCandidate.gateScore,
      );
    }

    // 每日一言（优先级 30，低于高价值回忆匹配、高于 randomMemory/sameTimeOfDay 兜底，每日最多 1 次）
    if (!_hasDailyQuotePushedTodayInSmartPush()) {
      AppLogger.w(
        '智能选择：无高价值回忆命中 '
        '(总笔记数: ${allNotes.length})，优先尝试每日一言',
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
    }

    if (topCandidate != null) {
      final title = _buildTitleForScoredCandidate(topCandidate, now);
      AppLogger.w(
        '智能选择：统一引擎兜底选中 ${topCandidate.contentTypeKey} '
        '(base=${topCandidate.basePriority}, '
        'rank=${topCandidate.rankScore.toStringAsFixed(1)}, '
        'gate=${topCandidate.gateScore.toStringAsFixed(1)})',
      );
      return _SmartSelectResult(
        note: topCandidate.quote,
        title: title,
        isDailyQuote: false,
        contentType: topCandidate.contentTypeKey,
        priority: topCandidate.gateScore,
      );
    }

    return _SmartSelectResult.empty();
  }

  /// 为统一推荐引擎选出的候选生成对应推送标题。
  String _buildTitleForScoredCandidate(
    MemoryScoredCandidate candidate,
    DateTime now,
  ) {
    final noteDate = candidate.quote.tryParsedDate;
    switch (candidate.reason) {
      case HomeMemoryReason.yearAgoToday:
        final years = candidate.yearsAgo ??
            (noteDate != null ? max(1, now.year - noteDate.year) : 1);
        return pickYearAgoTodayTitle(_random, years);
      case HomeMemoryReason.monthAgoToday:
        if (noteDate != null) {
          final monthsDiff =
              (now.year - noteDate.year) * 12 + (now.month - noteDate.month);
          if (monthsDiff > 0) {
            return '📅 $monthsDiff个月前的今天';
          }
        }
        return '📅 往月今日';
      case HomeMemoryReason.weekAgoToday:
        return pickWeekAgoTodayTitle(_random);
      case HomeMemoryReason.sameLocation:
        return pickSameLocationTitle(_random);
      case HomeMemoryReason.sameWeather:
        return '🌤️ 同样的天气';
      case HomeMemoryReason.sameTimeOfDay:
        return noteDate != null
            ? pickSameTimeOfDayTitle(_random, noteDate, now)
            : '⏰ 此刻的回忆';
      case HomeMemoryReason.randomMemory:
      case HomeMemoryReason.notificationPush:
        return '💡 漫步旧时光';
    }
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
      final useLocalQuotesOnly = _loadStoredAppSettings().useLocalQuotesOnly;
      final recentHashes = _getRecentDeliveredDailyQuoteHashes();
      bool isUsable(Map<String, dynamic> candidate) {
        final content = (candidate['hitokoto'] as String?)?.trim() ?? '';
        if (content.isEmpty) return false;
        if (recentHashes.contains(_contentHash(content))) return false;
        if (!useLocalQuotesOnly &&
            !SmartPushService._isOnlineDailyQuotePayload(candidate)) {
          return false;
        }
        return true;
      }

      // 先尝试当日缓存；仅在缓存命中且未近期推送、且符合在线模式要求时直接复用
      final cachedData = await getCachedDailyQuoteForToday();
      Map<String, dynamic>? data;
      if (cachedData != null && isUsable(cachedData)) {
        data = cachedData;
      } else {
        AppLogger.d('每日一言缓存未命中、已推送过或非在线内容，优先拉取新内容');
        for (var attempt = 0;
            attempt < SmartPushService._maxOnlineQuoteDedupAttempts;
            attempt++) {
          final fresh = await _loadDailyQuoteData(
            preferCache: false,
            timeoutSeconds:
                SmartPushService._preScheduleOnlineQuoteTimeoutSeconds,
          );
          if (fresh == null) break;
          final isOnline = SmartPushService._isOnlineDailyQuotePayload(fresh);
          if (!useLocalQuotesOnly && !isOnline) {
            // 离线、网络异常或限流时已触发回退，停止继续请求避免重复超时
            final freshType = (fresh['type'] as String?)?.trim() ?? '';
            final freshContent = (fresh['hitokoto'] as String?)?.trim() ?? '';
            if (freshType != 'offline' &&
                freshType != 'local-empty' &&
                freshContent.isNotEmpty) {
              data = fresh;
            }
            break;
          }
          if (isUsable(fresh)) {
            data = fresh;
            break;
          }
        }
      }
      if (data == null) return null;

      final resolvedData = data;
      final resolvedContent =
          (resolvedData['hitokoto'] as String?)?.trim() ?? '';
      if (resolvedContent.isEmpty) return null;
      final fromWho = resolvedData['from_who'] as String? ?? '';
      final from = resolvedData['from'] as String? ?? '';
      final rawLocalId = resolvedData['local_quote_id'];
      final sourceNoteId =
          (rawLocalId is String && rawLocalId.isNotEmpty) ? rawLocalId : null;
      final rawFp =
          (resolvedData['quote_source_fingerprint'] as String?)?.trim() ?? '';
      return (
        quote: Quote(
          content: resolvedContent,
          date: _now().toIso8601String(),
          sourceAuthor: fromWho,
          source: from.isNotEmpty ? from : null,
        ),
        quoteData: Map<String, dynamic>.from(resolvedData),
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
