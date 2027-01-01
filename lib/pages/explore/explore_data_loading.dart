part of '../explore_page.dart';

extension _ExploreDataLoading on _ExplorePageState {
  void _notifyGuideTargetsReady() {
    if (widget.onGuideTargetsReady == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.isActive) return;
      widget.onGuideTargetsReady?.call();
    });
  }

  /// 加载周期数据
  ///
  /// [showLoading] 为 false 时做静默刷新：保留当前内容，不把整页换成转圈，
  /// 这样数据库连续通知时页面不会来回闪。
  Future<void> _loadPeriodData({bool showLoading = true}) async {
    final token = ++_loadToken;
    _isFetchingQuotes = true;
    final periodAtStart = _selectedPeriod;
    final loadTracer = AppTracer.start(
      'ThoughtEcho.ExplorePage.loadPeriodData',
      operation: 'ui.load',
      arguments: {'period': periodAtStart, 'showLoading': showLoading},
    );
    var loadTracerFinished = false;
    void finishLoadTracer(Map<String, Object?> args) {
      if (loadTracerFinished) return;
      loadTracerFinished = true;
      loadTracer.finish(arguments: args);
    }

    final requestedScope = _ExplorePageState._periodScopeKey(
      _selectedPeriod,
      _selectedDate,
    );
    if (_activeInsightScope != null && _activeInsightScope != requestedScope) {
      _invalidateActiveInsight(resetDisplay: true);
    }
    // 首次加载还没有任何内容可保留，必须显示 loading
    final shouldShowLoading = showLoading || !_hasLoadedOnce;
    if (shouldShowLoading && !_isLoadingData) {
      _updateState(() {
        _isLoadingData = true;
      });
    }

    try {
      final databaseService = context.read<DatabaseService>();

      final range = ReportPeriodUtils.dateRange(_selectedPeriod, _selectedDate);

      List<Quote> quotes;
      if (range != null) {
        // 使用优化后的日期范围查询，仅返回周期报告所需字段
        quotes = await databaseService.getQuotesForPeriod(
          range.start,
          range.end,
        );
      } else {
        // 获取所有笔记（排除隐藏笔记，隐藏笔记不参与AI分析统计）
        quotes = await databaseService.getAllQuotes();
      }

      // 调试：打印获取到的所有笔记数量
      AppLogger.d('getQuotes returned notes count: ${quotes.length}');
      // 打印每条笔记的日期（前10条）
      for (var i = 0; i < quotes.length && i < 10; i++) {
        AppLogger.d('  Raw note[$i]: date=${quotes[i].date}');
      }

      // 根据选择的时间范围筛选笔记 (内存中再次确认筛选，处理可能存在的跨时区或边界情况)
      final filteredQuotes = _filterQuotesByPeriod(quotes);

      // 已有更新的加载在跑或页面已销毁，丢弃这次的结果，避免旧数据把新数据顶掉
      if (!mounted || token != _loadToken) {
        finishLoadTracer({
          'period': periodAtStart,
          'rawNoteCount': quotes.length,
          'noteCount': filteredQuotes.length,
          'cancelled': true,
        });
        return;
      }
      _isFetchingQuotes = false;

      // 单遍 O(N) 预计算全部派生统计快照
      final statsTracer = AppTracer.start(
        'ThoughtEcho.ExplorePage.computePeriodStats',
        operation: 'ui.compute',
        arguments: {
          'period': _selectedPeriod,
          'noteCount': filteredQuotes.length,
        },
      );
      final statsSnapshot = ExplorePeriodStatsSnapshot.compute(filteredQuotes);
      statsTracer.finish(
        arguments: {
          'period': _selectedPeriod,
          'noteCount': filteredQuotes.length,
          'activeDays': statsSnapshot.activeDays,
          'topFavoritesCount': statsSnapshot.topFavorites.length,
        },
      );

      final l10n = AppLocalizations.of(context);
      final (dayPeriodDisplay, dayPeriodIcon) = _resolveDayPeriodDisplay(
        statsSnapshot.mostDayPeriod,
      );
      final (weatherDisplay, weatherIcon) = _resolveWeatherDisplay(
        l10n,
        statsSnapshot.mostWeather,
      );

      // 更新数据版本key，触发动画
      final newDataKey =
          '${_selectedPeriod}_${_selectedDate.millisecondsSinceEpoch}';
      final dataChanged = newDataKey != _dataKey;

      _hasLoadedOnce = true;
      _updateState(() {
        _periodQuotes = filteredQuotes;
        _periodStats = statsSnapshot;
        _totalWordCount = statsSnapshot.totalWordCount;
        _activeDays = statsSnapshot.activeDays;
        _mostDayPeriod = statsSnapshot.mostDayPeriod;
        _mostWeather = statsSnapshot.mostWeather;
        _notesPreview = statsSnapshot.notesPreview;
        _mostDayPeriodDisplay = dayPeriodDisplay;
        _mostDayPeriodIcon = dayPeriodIcon;
        _mostWeatherDisplay = weatherDisplay;
        _mostWeatherIcon = weatherIcon;
        if (statsSnapshot.topTagId == null) {
          _mostTopTag = null;
          _mostTopTagIcon = null;
        }
        _isLoadingData = false;
        _dataKey = newDataKey;
        // 只在数据真正变化时才播放动画
        _shouldAnimateOverview = dataChanged;
      });

      _notifyGuideTargetsReady();

      finishLoadTracer({
        'period': _selectedPeriod,
        'rawNoteCount': quotes.length,
        'noteCount': filteredQuotes.length,
        'activeDays': statsSnapshot.activeDays,
      });

      // 解析异步标签名并触发洞察
      await _computeExtrasAndInsight(token, stats: statsSnapshot);
    } catch (e) {
      finishLoadTracer({'period': periodAtStart, 'failed': true});
      if (token != _loadToken) return;
      _isFetchingQuotes = false;
      _updateState(() {
        _isLoadingData = false;
      });
      _notifyGuideTargetsReady();
      AppLogger.e('Failed to load period data', error: e);
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.loadDataFailed(e.toString())),
            duration: AppConstants.snackBarDurationError,
          ),
        );
      }
    } finally {
      finishLoadTracer({'period': periodAtStart});
    }
  }

  (String?, IconData?) _resolveDayPeriodDisplay(String? mostPeriod) {
    if (mostPeriod == null) return (null, null);
    return (
      TimeUtils.getLocalizedDayPeriodLabel(context, mostPeriod),
      TimeUtils.getDayPeriodIconByKey(mostPeriod),
    );
  }

  (String?, IconData?) _resolveWeatherDisplay(
    AppLocalizations l10n,
    String? mostWeather,
  ) {
    if (mostWeather == null) return (null, null);
    // 如果是筛选分类key，直接使用分类标签
    if (WeatherService.filterCategoryToKeys.containsKey(mostWeather)) {
      return (
        WeatherService.getLocalizedFilterCategoryLabel(context, mostWeather),
        WeatherService.getFilterCategoryIcon(mostWeather),
      );
    }
    var weatherDisplay = WeatherCodeMapper.getLocalizedDescription(
      l10n,
      mostWeather,
    );
    var weatherIcon = WeatherCodeMapper.getIcon(mostWeather);
    // 如果返回的是未知描述，说明mostWeather可能已经是描述
    if (weatherDisplay == l10n.weatherUnknown) {
      weatherDisplay = mostWeather;
      // 反向匹配：根据中文描述找到key以获取更准确的图标
      final key = WeatherCodeMapper.getKeyByDescription(mostWeather);
      weatherIcon =
          key != null ? WeatherCodeMapper.getIcon(key) : Icons.cloud_queue;
    }
    return (weatherDisplay, weatherIcon);
  }

  Future<void> _computeExtrasAndInsight(
    int token, {
    ExplorePeriodStatsSnapshot? stats,
  }) async {
    if (!mounted || token != _loadToken) return;
    final snapshot = stats ?? _periodStats;

    // 生成数据签名（用于判断洞察能不能复用缓存）。
    //
    // 原来是「周期_本地化日期文案_笔记数_总字数」，三处都不够：
    // - 改错别字、换个等长的词，笔记数和总字数都不动，签名不变，于是永远
    //   返回旧洞察；反过来两批完全不同的笔记也可能撞签名。改成把每条笔记的
    //   id 和内容一起折进指纹，用异或合并，与查询返回的顺序无关。
    // - 日期文案是本地化字符串，切换界面语言就白白重算一遍。改用 ISO 日期。
    // - 签名不含提示词版本和模型，所以改完提示词或换了模型，老缓存照样命中，
    //   用户根本看不到变化。两样都折进来。
    final range = ReportPeriodUtils.dateRange(_selectedPeriod, _selectedDate);
    final rangeStart = range?.start.toIso8601String().substring(0, 10);
    final rangeEnd = range?.end.toIso8601String().substring(0, 10);
    final rangeKey = range == null ? 'all' : '$rangeStart~$rangeEnd';
    final settingsService = context.read<SettingsService>();
    _lastPeriodicInsightConfigKey = _buildPeriodicInsightConfigKey(
      settingsService,
    );
    final providerSignature = _periodicInsightProviderSignature(
      settingsService,
    );
    final languageSignature = _periodicInsightLanguageSignature(
      settingsService,
    );

    ({
      bool everWroteAnything,
      DateTime? lastNoteDate,
      String? languageSample
    })? emptyContext;
    String emptyContextSignature = '';
    if (_periodQuotes.isEmpty) {
      if (!_computeIsPageVisible()) {
        _pendingPeriodicInsightRefresh = true;
        return;
      }
      final lookupInsightToken = _insightToken;
      _isEmptyInsightLookupInFlight = true;
      try {
        emptyContext = await _lookupEmptyPeriodContext(
          settingsService,
          shouldCancel: () =>
              token != _loadToken ||
              lookupInsightToken != _insightToken ||
              !_computeIsPageVisible(),
        );
      } finally {
        if (token == _loadToken && lookupInsightToken == _insightToken) {
          _isEmptyInsightLookupInFlight = false;
        }
      }
      if (!mounted ||
          token != _loadToken ||
          lookupInsightToken != _insightToken) {
        return;
      }
      emptyContextSignature = _emptyContextFingerprint(emptyContext);
    }

    final dataSignature = [
      _selectedPeriod,
      rangeKey,
      _periodQuotes.length,
      snapshot.totalWordCount,
      snapshot.contentFingerprint,
      'p${AIPromptManager.reportInsightPromptVersion}',
      providerSignature,
      languageSignature,
      if (emptyContextSignature.isNotEmpty) emptyContextSignature,
    ].join('_');

    // 最常用标签（根据tagIds统计，然后映射为名称）
    String? topTagName;
    Object? topTagIcon;
    final topTagId = snapshot.topTagId;
    if (topTagId != null) {
      try {
        final db = context.read<DatabaseService>();
        final cats = await db.getTags();
        final category = cats.firstWhere(
          (c) => c.id == topTagId,
          orElse: () => cats.first,
        );
        topTagName = category.name;
        topTagIcon = IconUtils.getDisplayIcon(category.iconName);
      } catch (_) {
        // 如解析失败，保持null
      }
    }

    if (!mounted || token != _loadToken) return;
    if (topTagName != _mostTopTag || topTagIcon != _mostTopTagIcon) {
      _updateState(() {
        _mostTopTag = topTagName;
        _mostTopTagIcon = topTagIcon;
      });
    }

    if (!_computeIsPageVisible()) {
      _pendingPeriodicInsightRefresh = true;
      return;
    }
    _pendingPeriodicInsightRefresh = false;
    _maybeStartInsight(dataSignature, token, emptyContext: emptyContext);
  }

  static String _emptyContextFingerprint(
    ({
      bool everWroteAnything,
      DateTime? lastNoteDate,
      String? languageSample
    }) ctx,
  ) {
    final sample = ctx.languageSample ?? '';
    var hash = 0x811c9dc5;
    for (final unit in sample.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    final lastDate = ctx.lastNoteDate?.toIso8601String() ?? '';
    return 'empty_${ctx.everWroteAnything ? 1 : 0}_${lastDate}_$hash';
  }

  Future<
      ({
        bool everWroteAnything,
        DateTime? lastNoteDate,
        String? languageSample
      })> _lookupEmptyPeriodContext(
    SettingsService settings, {
    bool Function()? shouldCancel,
  }) async {
    DateTime? lastNoteDate;
    var everWroteAnything = false;
    String? languageSample;
    bool isCancelled() => !mounted || (shouldCancel?.call() ?? false);
    if (isCancelled()) {
      return (
        everWroteAnything: false,
        lastNoteDate: null,
        languageSample: null,
      );
    }
    try {
      AgentMemoryService? memoryService;
      try {
        memoryService = context.read<AgentMemoryService>();
      } catch (_) {
        memoryService = null;
      }
      final databaseService = context.read<DatabaseService>();
      await memoryService?.ensureIdentityAliasesLoaded(
        source: 'ExploreDataLoading',
      );
      if (!mounted || isCancelled()) {
        return (
          everWroteAnything: false,
          lastNoteDate: null,
          languageSample: null,
        );
      }
      final snippets = await AILanguageResolver.loadRecentOriginalSnippets(
        fetchPage: (offset, limit) =>
            databaseService.getUserQuotes(offset: offset, limit: limit),
        userNickname: settings.userNickname,
        defaultAuthor: settings.defaultAuthor,
        defaultSource: settings.defaultSource,
        userAliases: settings.userAliases,
        maxCount: 1,
        maxCharsPerSnippet: 80,
        shouldCancel: isCancelled,
        onFirstPage: (firstPage) {
          if (firstPage.isNotEmpty) {
            everWroteAnything = true;
            lastNoteDate = DateTime.tryParse(firstPage.first.date);
          }
        },
      );
      languageSample = snippets.isEmpty ? null : snippets.first;
    } catch (e) {
      AppLogger.d('Failed to look up last note for empty insight: $e');
    }
    return (
      everWroteAnything: everWroteAnything,
      lastNoteDate: lastNoteDate,
      languageSample: languageSample,
    );
  }

  void _maybeStartInsight(
    String dataSignature,
    int loadToken, {
    ({
      bool everWroteAnything,
      DateTime? lastNoteDate,
      String? languageSample
    })? emptyContext,
  }) async {
    if (!mounted || loadToken != _loadToken) return;

    final l10n = AppLocalizations.of(context);
    final settings = context.read<SettingsService>();
    final useAI = settings.reportInsightsUseAI;
    final reuseKey = '${useAI ? 'ai' : 'local'}_$dataSignature';

    final capturedPeriodType = _selectedPeriod;
    final capturedDate = _selectedDate;
    final currentScope = _ExplorePageState._periodScopeKey(
      capturedPeriodType,
      capturedDate,
    );

    // 同一份数据与模式不要重复生成：否则数据库每通知一次，洞察就清空重来，
    // 文字先消失再重新流出来，看上去就是页面在闪。
    // 注意：这里不修改 _insightToken，让同签名的在途流继续消费并正常收敛。
    if (reuseKey == _insightSignature &&
        currentScope == _activeInsightScope &&
        (_insightLoading || _insightText.isNotEmpty)) {
      return;
    }
    _insightSignature = reuseKey;
    _activeInsightScope = currentScope;
    final insightToken = ++_insightToken;

    // 用户翻到上周就说「上周」，翻到更早就报日期范围。原来是
    // thisPeriod(周) —— 永远的「本周」，和实际查询的日期范围对不上。
    final periodLabel = ReportPeriodLabels.label(
      l10n,
      capturedPeriodType,
      capturedDate,
    );
    final rangeText = ReportPeriodLabels.rangeText(
      l10n,
      capturedPeriodType,
      capturedDate,
    );
    final historyPeriodLabel =
        rangeText.isNotEmpty ? rangeText : capturedPeriodType;
    final periodRange = ReportPeriodUtils.dateRange(
      capturedPeriodType,
      capturedDate,
    );
    final activeDays = _activeDays;
    final noteCount = _periodQuotes.length;

    _insightSub?.cancel();
    _insightFlushTimer?.cancel();
    _insightFlushTimer = null;
    _insightPending = '';

    // 1. 仅在开启 AI 模式时尝试从历史记录中查找缓存，避免本地模式下误展示 AI 缓存
    final insightService = context.read<InsightHistoryService>();
    if (useAI) {
      final cachedInsight = insightService.getInsightBySignature(dataSignature);
      if (cachedInsight != null) {
        if (mounted && insightToken == _insightToken) {
          _setInsightState(text: cachedInsight.insight, isLoading: false);
          AppLogger.d('Using cached insight for signature: $dataSignature');
        }
        return;
      }
    }

    // 这个周期一条笔记都没有。
    //
    // 原来这里直接把 _insightText 清空返回，界面留一句灰色的「暂无洞察」——
    // 最需要被说一句话的时刻，恰恰是页面最沉默的时刻。改成照样生成一句：
    // 开了 AI 就流式写一句（提示词里钉死"没有笔记可依据，不许编造经历"），
    // 没开或失败就退回本地模板。
    if (noteCount == 0) {
      await _generateEmptyPeriodInsight(
        l10n,
        insightToken: insightToken,
        periodType: capturedPeriodType,
        selectedDate: capturedDate,
        periodLabel: periodLabel,
        useAI: useAI,
        preloadedContext: emptyContext,
      );
      return;
    }

    if (useAI) {
      _setInsightState(text: '', isLoading: true);
      final ai = context.read<AIService>();

      // 获取历史洞察上下文
      final previousInsights = insightService.getPreviousInsightsContext();

      // 准备笔记内容用于AI分析。
      //
      // 这条路径绕过了 convertQuotesToJson，所以上限要在这里自己兜住：年报
      // 周期下 _periodQuotes 可能是上千条，全量拼进一个字符串就直接把上下文
      // 顶穿。先按同一套规则挑出最近的若干条，拼完再按总字数收一次尾——日期、
      // 位置、天气、署名这些元信息也占字符，只在正文上算预算是不够的。
      final helper = AIRequestHelper();
      final notesForAnalysis = helper.selectQuotesForAnalysis(_periodQuotes);
      final fullNotesContent = notesForAnalysis.map((quote) {
        final date = DateTime.tryParse(quote.date) ?? DateTime.now();
        final dateStr = l10n.formattedDate(date.month, date.day);
        var content = AIRequestHelper.clampQuoteContent(
          quote.content.trim(),
        );

        // 添加位置信息（`__address_pending__` 这类内部标记不能喂给模型）
        if (!LocationService.isNonDisplayMarker(quote.location)) {
          content = l10n.noteMetaWithLocation(
            dateStr,
            quote.location!,
            content,
          );
        } else {
          content = l10n.noteMeta(dateStr, content);
        }

        // 添加天气信息（历史数据里可能残留 error/unknown，跳过）
        if (quote.weather != null &&
            quote.weather!.isNotEmpty &&
            quote.weather!.trim() != 'error' &&
            quote.weather!.trim() != 'unknown') {
          final w = quote.weather!.trim();
          // 优先把英文key映射为国际化描述
          final wDesc = WeatherCodeMapper.getLocalizedDescription(l10n, w);
          final display = wDesc == l10n.weatherUnknown ? w : wDesc;
          content += l10n.weatherInfo(display);
        }

        // 把作者/出处一并交出去。原文里没有这条线索时，模型会把摘抄来的
        // 句子当成用户的自述，洞察就开始按书里的经历编人生。
        // 语义和 Thoughter 那边一致：这是归属标注，不等于"摘录"标记
        // （填的是用户自己的名字就是原创署名），怎么解读写在系统提示里。
        final attribution = quote.source;
        if (attribution != null && attribution.trim().isNotEmpty) {
          content += l10n.noteAttribution(attribution.trim());
        }

        return content;
      }).join('\n\n');

      // 拼完再收一次尾：元信息叠上去之后总长可能又越过预算。
      final boundedNotesContent =
          fullNotesContent.length > AIRequestHelper.maxContentCharsForAnalysis
              ? fullNotesContent.substring(
                  0,
                  AIRequestHelper.maxContentCharsForAnalysis,
                )
              : fullNotesContent;

      _insightSub = ai
          .streamReportInsight(
        periodLabel: periodLabel,
        mostTimePeriod: _mostDayPeriodDisplay ?? _mostDayPeriod,
        mostWeather: _mostWeatherDisplay ?? _mostWeather,
        topTag: _mostTopTag,
        activeDays: activeDays,
        noteCount: noteCount,
        totalWordCount: _totalWordCount,
        notesPreview: _notesPreview,
        fullNotesContent: boundedNotesContent, // 已按条数/字数上限收过
        previousInsights: previousInsights, // 传递历史上下文
        rangeStart: periodRange?.start,
        rangeEnd: periodRange?.end,
      )
          .listen(
        (chunk) {
          if (!mounted || insightToken != _insightToken) {
            return;
          }
          // 按帧率量级节流：逐 chunk setState 会让整页反复重排抖动
          _insightPending += chunk;
          _insightFlushTimer ??= Timer(
            _ExplorePageState._insightFlushInterval,
            () => _flushInsight(insightToken),
          );
        },
        onError: (_) {
          if (!mounted || insightToken != _insightToken) {
            return;
          }
          _insightSub = null;
          _insightFlushTimer?.cancel();
          _insightFlushTimer = null;
          _insightPending = '';
          final local = context.read<AIService>().buildLocalReportInsight(
                periodLabel: periodLabel,
                mostTimePeriod: _mostDayPeriodDisplay ?? _mostDayPeriod,
                mostWeather: _mostWeatherDisplay ?? _mostWeather,
                topTag: _mostTopTag,
                activeDays: activeDays,
                noteCount: noteCount,
                totalWordCount: _totalWordCount,
                isFallback: true,
              );
          _setInsightState(text: local, isLoading: false);

          // 本地兜底生成的洞察不写进带 signature 的历史，免得下次误当成
          // 缓存好的 AI 洞察复用。
          //
          // 同时把签名清掉：签名在方法开头就记下了，兜底文本又让
          // _insightText 非空，于是 _maybeStartInsight 开头那个早退条件
          // 永远成立——网络抖一次，这个周期就钉死在本地模板上，除非用户
          // 恰好增删了笔记。清掉之后下次刷新会重新试 AI。
          _insightSignature = null;
        },
        onDone: () {
          if (!mounted || insightToken != _insightToken) {
            return;
          }
          _insightSub = null;
          _insightFlushTimer?.cancel();
          _insightFlushTimer = null;
          final tail = _insightPending;
          _insightPending = '';
          final completedInsight =
              tail.isNotEmpty ? '$_insightText$tail' : _insightText;
          _setInsightState(text: completedInsight, isLoading: false);

          // 使用生成启动时的周期快照保存历史记录，避免切换周期后把旧回答写进新周期
          if (completedInsight.isNotEmpty) {
            _saveInsightToHistory(
              insightText: completedInsight,
              periodType: capturedPeriodType,
              periodLabel: historyPeriodLabel,
              dataSignature: dataSignature,
            );
          }
        },
      );
    } else {
      // ... (Local generation logic remains mostly the same, but we won't save it with signature)
      // 调试：记录本地生成洞察的参数
      AppLogger.d(
        'Start generating local insight - useAI: $useAI, periodLabel: $periodLabel, activeDays: $activeDays, noteCount: $noteCount, totalWordCount: $_totalWordCount',
      );

      final local = context.read<AIService>().buildLocalReportInsight(
            periodLabel: periodLabel,
            mostTimePeriod: _mostDayPeriodDisplay ?? _mostDayPeriod,
            mostWeather: _mostWeatherDisplay ?? _mostWeather,
            topTag: _mostTopTag,
            activeDays: activeDays,
            noteCount: noteCount,
            totalWordCount: _totalWordCount,
          );

      _setInsightState(text: local, isLoading: false);

      // 本地生成的洞察通常不保存到"AI历史"中，或者保存但不用于上下文参考
      // 根据用户需求，这里我们不保存本地生成的洞察到带signature的缓存中，
      // 因为用户明确说 "只有调用ai生成的才保存"
    }
  }

  /// 这个周期一条笔记都没有时的那一句话。
  ///
  /// 没有笔记就没有统计口径，[AIService.streamReportInsight] 那一套用不上；
  /// 这里只把"哪一段时间""上次落笔多久前"交出去，剩下的靠提示词管住不编造。
  /// AI 关着、报错、或者一个字都没吐出来时，一律退回本地模板——这一格不该
  /// 因为网络抖一下就退回沉默。
  Future<void> _generateEmptyPeriodInsight(
    AppLocalizations l10n, {
    required int insightToken,
    required String periodType,
    required DateTime selectedDate,
    required String periodLabel,
    required bool useAI,
    ({
      bool everWroteAnything,
      DateTime? lastNoteDate,
      String? languageSample
    })? preloadedContext,
  }) async {
    final now = DateTime.now();
    final range = ReportPeriodUtils.dateRange(periodType, selectedDate);

    // "上一次落笔是多久前"——只有当最近那条确实早于本周期时才提。用户翻到
    // 一个更早的空周期时，最近那条可能在它之后，那时说"距上次 N 天"是错的。
    DateTime? lastNoteDate;
    var everWroteAnything = false;
    String? languageSample;
    if (preloadedContext != null) {
      everWroteAnything = preloadedContext.everWroteAnything;
      lastNoteDate = preloadedContext.lastNoteDate;
      languageSample = preloadedContext.languageSample;
    } else {
      _isEmptyInsightLookupInFlight = true;
      try {
        final settings = context.read<SettingsService>();
        final lookedUp = await _lookupEmptyPeriodContext(
          settings,
          shouldCancel: () =>
              insightToken != _insightToken || !_computeIsPageVisible(),
        );
        everWroteAnything = lookedUp.everWroteAnything;
        lastNoteDate = lookedUp.lastNoteDate;
        languageSample = lookedUp.languageSample;
      } finally {
        if (insightToken == _insightToken) {
          _isEmptyInsightLookupInFlight = false;
        }
      }
    }
    if (!mounted || insightToken != _insightToken) return;

    final daysSinceLastNote = emptyPeriodGapDays(
      lastNoteDate: lastNoteDate,
      range: range,
      period: periodType,
      date: selectedDate,
    );

    String localFallback({bool isFallback = false}) =>
        context.read<AIService>().buildLocalEmptyPeriodInsight(
              periodLabel: periodLabel,
              daysSinceLastNote: daysSinceLastNote,
              everWroteAnything: everWroteAnything,
              isFallback: isFallback,
            );

    if (!useAI) {
      _setInsightState(text: localFallback(), isLoading: false);
      return;
    }

    _insightSub?.cancel();
    _insightFlushTimer?.cancel();
    _insightFlushTimer = null;
    _insightPending = '';

    _setInsightState(text: '', isLoading: true);

    _insightSub = context
        .read<AIService>()
        .streamEmptyPeriodInsight(
          periodLabel: periodLabel,
          now: now,
          rangeStart: range?.start,
          rangeEnd: range?.end,
          daysSinceLastNote: daysSinceLastNote,
          everWroteAnything: everWroteAnything,
          languageSample: languageSample,
        )
        .listen(
      (chunk) {
        if (!mounted || insightToken != _insightToken) {
          return;
        }
        _insightPending += chunk;
        _insightFlushTimer ??= Timer(
          _ExplorePageState._insightFlushInterval,
          () => _flushInsight(insightToken),
        );
      },
      onError: (_) {
        if (!mounted || insightToken != _insightToken) {
          return;
        }
        _insightSub = null;
        _insightFlushTimer?.cancel();
        _insightFlushTimer = null;
        _insightPending = '';
        _setInsightState(
          text: localFallback(isFallback: true),
          isLoading: false,
        );
        // 同 AI 洞察的兜底：清掉签名，下次刷新重新试 AI，不要被本地模板钉死。
        _insightSignature = null;
      },
      onDone: () {
        if (!mounted || insightToken != _insightToken) {
          return;
        }
        _insightSub = null;
        _insightFlushTimer?.cancel();
        _insightFlushTimer = null;
        final tail = _insightPending;
        _insightPending = '';
        var completedInsight =
            tail.isNotEmpty ? '$_insightText$tail' : _insightText;
        if (completedInsight.trim().isEmpty) {
          // 一个字都没吐出来（模型把整段当成思考、或被过滤空了）也要有话说。
          completedInsight = localFallback();
          _insightSignature = null;
        }
        _setInsightState(text: completedInsight, isLoading: false);
        // 空周期的这句话不进洞察历史：它不是对内容的洞察，留在历史里
        // 只会给下一次生成塞进一串"你这周没写"的噪声。
      },
    );
  }

  /// 把节流缓冲里的流式文本刷进洞察局部订阅状态（不触发整页重建）
  void _flushInsight(int insightToken) {
    _insightFlushTimer = null;
    if (!mounted || insightToken != _insightToken || _insightPending.isEmpty) {
      return;
    }
    final pending = _insightPending;
    _insightPending = '';
    _setInsightState(text: '$_insightText$pending', isLoading: _insightLoading);
  }

  List<Quote> _filterQuotesByPeriod(List<Quote> quotes) {
    final filtered = ReportPeriodUtils.filterByCreatedPeriod(
      quotes,
      selectedPeriod: _selectedPeriod,
      selectedDate: _selectedDate,
    );

    // 调试日志
    AppLogger.d(
      'Filter conditions: period=$_selectedPeriod, selectedDate=$_selectedDate',
    );
    AppLogger.d('Total notes: ${quotes.length}');
    AppLogger.d('Filtered notes count: ${filtered.length}');
    // 打印前5条笔记的日期以便调试
    for (var i = 0; i < filtered.length && i < 5; i++) {
      AppLogger.d('  Note[$i]: ${filtered[i].date}');
    }

    return filtered;
  }

  /// 保存洞察到历史记录
  Future<void> _saveInsightToHistory({
    required String insightText,
    required String periodType,
    required String periodLabel,
    String? dataSignature,
  }) async {
    try {
      final insightService = context.read<InsightHistoryService>();

      // 存生成启动时捕获的具体日期范围，不读取可变组件状态：
      // 1) getPreviousInsightsContext 需要具体范围而非一串重复的「本周」；
      // 2) 即便极端并发下发生延迟回调，也不会用切换后的新周期标签标注旧洞察。
      await insightService.addInsight(
        insight: insightText,
        periodType: periodType,
        periodLabel: periodLabel,
        isAiGenerated: true,
        dataSignature: dataSignature, // 传递签名
      );

      logDebug(
        'Saved insight to history: ${insightText.substring(0, insightText.length > 50 ? 50 : insightText.length)}...',
        source: 'ExplorePage',
      );
    } catch (e) {
      logError(
        'Failed to save insight to history: $e',
        error: e,
        source: 'ExplorePage',
      );
    }
  }
}
