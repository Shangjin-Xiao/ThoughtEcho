part of '../note_list_view.dart';

/// Scroll-related methods for NoteListViewState.
extension _NoteListScrollExtension on NoteListViewState {
  /// 这块屏一帧有多少微秒，见 [frameBudgetMicrosForRefreshRate]。
  int get _frameBudgetMicros {
    var rate = 0.0;
    if (mounted) {
      rate = View.maybeOf(context)?.display.refreshRate ?? 0.0;
    }
    if (rate <= 0) {
      rate = WidgetsBinding
              .instance.platformDispatcher.implicitView?.display.refreshRate ??
          0.0;
    }
    return frameBudgetMicrosForRefreshRate(rate);
  }

  String _quoteContentCacheStatsText() {
    return QuoteContent.debugCompactCacheStats();
  }

  String _flutterImageCacheStatsText({int? baselineCount, int? baselineBytes}) {
    final imageCache = PaintingBinding.instance.imageCache;
    final deltaCount =
        baselineCount == null ? null : imageCache.currentSize - baselineCount;
    final deltaBytes = baselineBytes == null
        ? null
        : imageCache.currentSizeBytes - baselineBytes;
    return 'img=${imageCache.currentSize}/${imageCache.maximumSize}, '
        'live=${imageCache.liveImageCount}, pending=${imageCache.pendingImageCount}, '
        'bytes=${_formatBytes(imageCache.currentSizeBytes)}/${_formatBytes(imageCache.maximumSizeBytes)}'
        '${deltaCount == null ? '' : ',Δimg${_formatSignedInt(deltaCount)}'}'
        '${deltaBytes == null ? '' : ',Δbytes${_formatSignedBytes(deltaBytes)}'}';
  }

  String _quoteItemCacheStatsText({Map<String, int>? baseline}) {
    final stats = QuoteItemWidget.getCacheStats();
    final cacheSize = stats['cacheSize'] ?? 0;
    final cacheHits = stats['cacheHits'] ?? 0;
    final baselineHits = baseline?['cacheHits'];
    // 头部测宽（日期/位置/天气）每张新卡片必然未命中 —— 日期逐条不同，
    // 缓存按文本做键。它和 expandWorkUs、planWorkUs 一起把 itemLayout 拆开。
    final headerMisses = stats['headerMisses'] ?? 0;
    final headerWork = stats['headerWorkMicros'] ?? 0;
    final baselineHeaderMisses = baseline?['headerMisses'];
    final baselineHeaderWork = baseline?['headerWorkMicros'];
    return 'item=$cacheSize,hit=$cacheHits'
        '${baselineHits == null ? '' : ',Δhit+${cacheHits - baselineHits}'}'
        ',headerWorstUs=${stats['headerWorstWorkMicros'] ?? 0}'
        '${baselineHeaderMisses == null ? '' : ',headerMiss+${headerMisses - baselineHeaderMisses}'}'
        '${baselineHeaderWork == null ? '' : ',headerWorkUs+${headerWork - baselineHeaderWork}'}';
  }

  String _formatSignedInt(int value) {
    if (value >= 0) {
      return '+$value';
    }
    return value.toString();
  }

  String _formatSignedBytes(int bytes) {
    final sign = bytes >= 0 ? '+' : '-';
    return '$sign${_formatBytes(bytes.abs())}';
  }

  String _formatBytes(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)}KB';
    }
    return '${bytes}B';
  }

  String _quoteMixStatsText() {
    final total = _quotes.length;
    var rich = 0;
    var media = 0;
    var expanded = 0;
    var plainKeepAlive = 0;
    var tieredKeepAlive = 0;
    var pinnedKeepAlive = 0;
    final window = _plainKeepAliveWindowNotifier.value;
    final isKeepAll =
        total <= NoteListViewState.plainKeepAliveWindowRadius * 2 + 1;
    final keepAliveCenterIndex =
        window.isKeepAll ? _estimatedScrollCenterIndex() : window.centerIndex;
    final quoteItemStats = QuoteItemWidget.getCacheStats();
    final expandable = quoteItemStats['expandableCount'] ?? 0;

    for (var index = 0; index < _quotes.length; index++) {
      final quote = _quotes[index];
      final quoteId = quote.id;
      final isExpanded = quoteId != null && (_expandedItems[quoteId] ?? false);
      if (isExpanded) {
        expanded++;
      }
      final deltaContent = quote.deltaContent;
      if (deltaContent != null && quote.editSource == 'fullscreen') {
        rich++;
        if (DeltaMediaCache.hasMediaOf(deltaContent)) {
          media++;
        }
      }
      final isRichTier = NoteListView.shouldKeepAliveQuoteItem(quote);
      final keptAlive = NoteListView.computeKeepAliveForItem(
        isExpanded: isExpanded,
        isRichTier: isRichTier,
        isKeepAll: isKeepAll,
        itemIndex: index,
        centerIndex: keepAliveCenterIndex,
        currentlyKeptAlive: true,
      );
      if (!keptAlive) {
        continue;
      }
      if (isExpanded) {
        pinnedKeepAlive++;
      } else if (isRichTier) {
        tieredKeepAlive++;
      } else {
        plainKeepAlive++;
      }
    }

    final keepAlive = plainKeepAlive + tieredKeepAlive + pinnedKeepAlive;

    return 'total=$total, rich=$rich, media=$media, expandable=$expandable, '
        'expanded=$expanded, keepAlive=$keepAlive, '
        'plainKeepAlive=$plainKeepAlive, '
        'tieredKeepAlive=$tieredKeepAlive, '
        'pinnedKeepAlive=$pinnedKeepAlive, '
        'tracked=${_expandedItems.length}';
  }

  void _logNoteListPerfSnapshot(String reason) {
    if (!_firstOpenScrollPerfEnabled) {
      return;
    }

    logDebug(
      '$reason: quotes={${_quoteMixStatsText()}}, '
      'quoteContent={${_quoteContentCacheStatsText()}}, '
      'quoteItem={${_quoteItemCacheStatsText()}}, '
      'imageCache={${_flutterImageCacheStatsText()}}',
      source: 'NoteListView.Perf',
    );
  }

  void _startScrollSessionPerfCapture(ScrollMetrics metrics) {
    if (!_firstOpenScrollPerfEnabled || !_initialDataLoaded) {
      return;
    }

    // 上一个 session 的收尾定时器要等停止滚动 1200ms 才触发；连续滑动会在
    // 触发前走到这里，直接覆盖会静默丢掉上一个 session 的摘要。先立即收尾输出。
    if (_scrollSessionPerfRecording) {
      _finalizeScrollSessionPerfCapture();
    }

    _scrollSessionPerfRecording = true;
    _scrollSessionPerfPendingFinalize = false;
    _scrollSessionPerfFinalizeScheduled = false;
    final previousSessionId = _scrollSessionId;
    if (previousSessionId != null) {
      JankDetector.endSession(previousSessionId);
    }
    _scrollSessionId = 'scroll-${++_scrollSessionSequence}';
    JankDetector.beginSession(_scrollSessionId!);
    _scrollSessionPerfStopTimer?.cancel();
    _scrollSessionStartMicros = DateTime.now().microsecondsSinceEpoch;
    _scrollSessionStartOffset = metrics.pixels;
    _scrollSessionLastOffset = metrics.pixels;
    _scrollSessionMinOffset = metrics.pixels;
    _scrollSessionMaxOffset = metrics.pixels;
    _scrollSessionStartMaxExtent = metrics.maxScrollExtent;
    _scrollSessionLastMaxExtent = metrics.maxScrollExtent;
    _scrollSessionMinMaxExtent = metrics.maxScrollExtent;
    _scrollSessionMaxMaxExtent = metrics.maxScrollExtent;
    _scrollSessionExtentChangeCount = 0;
    _scrollSessionStartStateUpdateCount = _stateUpdateCount;
    _scrollSessionStartNoteListBuildCount = _noteListBuildCount;
    _scrollSessionStartDidUpdateWidgetCount = _didUpdateWidgetCount;
    _scrollSessionStartDependenciesChangedCount = _dependenciesChangedCount;
    _scrollSessionStartQuoteReuseCount = _quoteInstanceReuseCount;
    _scrollSessionStartLoadMoreAttemptCount = _loadMoreAttemptCount;
    _scrollSessionStartLoadMoreStartCount = _loadMoreStartCount;
    _scrollSessionStartLoadMoreSkipCount = _loadMoreSkipCount;
    _scrollSessionStartDataEventCount = _dataStreamEventCount;
    _scrollSessionNotificationStarts = 1;
    _scrollSessionNotificationUpdates = 0;
    _scrollSessionNotificationEnds = 0;
    _scrollSessionItemBuildCount = 0;
    _scrollSessionMinBuiltIndex = 1 << 30;
    _scrollSessionMaxBuiltIndex = -1;
    _scrollSessionBuiltPlain = 0;
    _scrollSessionBuiltRich = 0;
    _scrollSessionBuiltMedia = 0;
    _scrollSessionUpdateMicros.clear();
    _scrollSessionUpdateOffsets.clear();
    _scrollSessionFrameOffsets.clear();
    _scrollSessionFrameTimings.clear();
    _scrollSessionItemLayoutCount = 0;
    _scrollSessionItemLayoutMicros = 0;
    _scrollSessionItemLayoutJank = 0;
    _scrollSessionWorstItemLayoutMicros = 0;
    _scrollSessionItemMountCount = 0;
    _scrollSessionItemMountMicros = 0;
    _scrollSessionWorstItemMountMicros = 0;
    _scrollSessionSlowItemLayouts.clear();
    _scrollSessionStartQuoteContentStats = QuoteContent.debugCacheStats();
    _scrollSessionStartQuoteItemStats = QuoteItemWidget.getCacheStats();
    _scrollSessionStartImageEmbedStats = QuillImageEmbedPerfStats.snapshot();
    _scrollSessionStartMemoHits = _quoteItemMemoHits;
    _scrollSessionStartMemoMisses = _quoteItemMemoMisses;
    final imageCache = PaintingBinding.instance.imageCache;
    _scrollSessionStartImageCount = imageCache.currentSize;
    _scrollSessionStartImageBytes = imageCache.currentSizeBytes;
    // 图片管线的分段计时按会话清零，见 [NoteListImageProfile]。
    NoteListImageProfile.beginSession();
    _scrollSessionTracer?.finish();
    // 事务从这里一直开到收尾，iOS/macOS 上 Sentry 的 CPU profile 就采这一段。
    // 不卡的那些会话在上报前被筛掉，见 `sentry_helper.dart`。
    //
    // `forceRootTransaction` 不能省：冷启动进页面时路由事务还开着并绑在作用域上，
    // 不强制的话这一段会挂成它的子 span —— profile 和筛选都只认根事务，而「冷启动
    // 几秒后的第一次滑动」正是最想看的那一段。
    _scrollSessionTracer = AppTracer.start(
      scrollSessionTraceName,
      operation: 'ui.scroll',
      forceRootTransaction: true,
    );
    _ensurePerfTimingsCallback();
  }

  void _recordScrollSessionUpdate(ScrollMetrics metrics) {
    if (!_scrollSessionPerfRecording) {
      return;
    }

    _scrollSessionUpdateMicros.add(DateTime.now().microsecondsSinceEpoch);
    _scrollSessionUpdateOffsets.add(metrics.pixels);
    _scrollSessionNotificationUpdates++;
    _scrollSessionLastOffset = metrics.pixels;
    if (metrics.pixels < _scrollSessionMinOffset) {
      _scrollSessionMinOffset = metrics.pixels;
    }
    if (metrics.pixels > _scrollSessionMaxOffset) {
      _scrollSessionMaxOffset = metrics.pixels;
    }
    final maxExtent = metrics.maxScrollExtent;
    if ((maxExtent - _scrollSessionLastMaxExtent).abs() >= 1) {
      _scrollSessionExtentChangeCount++;
    }
    _scrollSessionLastMaxExtent = maxExtent;
    if (maxExtent < _scrollSessionMinMaxExtent) {
      _scrollSessionMinMaxExtent = maxExtent;
    }
    if (maxExtent > _scrollSessionMaxMaxExtent) {
      _scrollSessionMaxMaxExtent = maxExtent;
    }
  }

  void _scheduleScrollSessionPerfFinalize(ScrollMetrics metrics) {
    if (!_scrollSessionPerfRecording || _scrollSessionPerfPendingFinalize) {
      return;
    }

    _scrollSessionPerfPendingFinalize = true;
    _scrollSessionNotificationEnds++;
    _scrollSessionLastOffset = metrics.pixels;
    _scrollSessionPerfStopTimer?.cancel();
    // FrameTiming callbacks may be delivered in batches well after a short
    // scroll ends. Prefer the next delivered batch, with a bounded fallback.
    _scrollSessionPerfStopTimer = Timer(
      const Duration(milliseconds: 1200),
      _finalizeScrollSessionPerfCapture,
    );
  }

  void _finalizeScrollSessionPerfCapture() {
    if (!_scrollSessionPerfRecording) {
      return;
    }

    _scrollSessionPerfStopTimer?.cancel();
    _scrollSessionPerfRecording = false;
    _scrollSessionPerfPendingFinalize = false;
    _scrollSessionPerfFinalizeScheduled = false;

    final elapsedMs =
        (DateTime.now().microsecondsSinceEpoch - _scrollSessionStartMicros) /
            1000.0;
    final distance = _scrollSessionLastOffset - _scrollSessionStartOffset;
    final direction = distance > 0
        ? 'down'
        : distance < 0
            ? 'up'
            : 'still';

    // 一帧的预算取一次，下面的事件间隔和帧统计共用同一个口径。
    final budgetMicros = _frameBudgetMicros;
    final eventJankThresholdMicros = (budgetMicros * 1.5).round();

    var jankyIntervals = 0;
    var worstIntervalMicros = 0;
    var totalIntervalMicros = 0;
    for (var i = 1; i < _scrollSessionUpdateMicros.length; i++) {
      final interval =
          _scrollSessionUpdateMicros[i] - _scrollSessionUpdateMicros[i - 1];
      totalIntervalMicros += interval;
      if (interval > worstIntervalMicros) {
        worstIntervalMicros = interval;
      }
      // 事件间隔的阈值也跟着预算走：原来写死 20ms，在 120Hz 上等于「连丢两帧半
      // 才算一次」，正好把这块屏最常见的丢一帧漏掉。
      //
      // **列表没动的间隔不算**：手指按着不放时通知照来而内容没变，那不是卡顿。
      // 2026-08-26 的日志里有一段 `dist=-53` 却报 `eventJank=48`。
      final moved = i >= _scrollSessionUpdateOffsets.length ||
          (_scrollSessionUpdateOffsets[i] - _scrollSessionUpdateOffsets[i - 1])
                  .abs() >=
              NoteListViewState._frameOffsetMovedEpsilon;
      if (moved && interval > eventJankThresholdMicros) {
        jankyIntervals++;
      }
    }

    final frameStats = FrameTimingStats.of(
      _scrollSessionFrameTimings,
      budgetMicros: budgetMicros,
      movedBetweenFrames: _movedBetweenFrames,
    );

    final intervalSamples =
        (_scrollSessionUpdateMicros.length - 1).clamp(0, 1 << 30);
    final avgIntervalMs = intervalSamples == 0
        ? 0.0
        : (totalIntervalMicros / intervalSamples) / 1000.0;

    final cacheBaseline = _scrollSessionStartQuoteContentStats;
    final quoteContentStats = QuoteContent.debugCompactCacheStats(
      baseline: cacheBaseline,
    );
    final quoteItemStats = _quoteItemCacheStatsText(
      baseline: _scrollSessionStartQuoteItemStats,
    );
    final imageStats = _flutterImageCacheStatsText(
      baselineCount: _scrollSessionStartImageCount,
      baselineBytes: _scrollSessionStartImageBytes,
    );
    final imageEmbedStats = QuillImageEmbedPerfStats.compact(
      baseline: _scrollSessionStartImageEmbedStats,
    );
    // 读完就关：会话之外出的图不该记到任何一段里。
    final collapsedImageStats = NoteListImageProfile.toCompactText();
    NoteListImageProfile.endSession();
    final itemLayoutAvgMs = _scrollSessionItemLayoutCount == 0
        ? 0.0
        : (_scrollSessionItemLayoutMicros / _scrollSessionItemLayoutCount) /
            1000.0;
    final itemLayoutStats =
        'count=$_scrollSessionItemLayoutCount,jank=$_scrollSessionItemLayoutJank,'
        'avg=${itemLayoutAvgMs.toStringAsFixed(1)}ms,'
        'worst=${(_scrollSessionWorstItemLayoutMicros / 1000.0).toStringAsFixed(1)}ms';
    // 预热进度：滑动时 expandMiss+/planMiss+/Δimg+ 还高，就先看这一行是不是根本
    // 没跑起来（游标没走完、或宽度一直取不到）。
    // `expand`/`plan` 是预热**自己**做掉的测量量，`items` 只数循环转了几圈 ——
    // 键对不上、或者缓存被清空后没重暖时，`items` 照样很好看而这两个是 0。
    // `gen` 跟着 [QuoteContent.cacheGeneration] 走，`rewarm` 数被清了几次。
    final warmupStats = 'items=$_idleWarmupWarmedItems,'
        'cursor=${_idleWarmupPass.emitted}/${_quotes.length}'
        '@${_idleWarmupPass.anchor},'
        'img=$_idleWarmupPrecachedImages,'
        'expand=$_idleWarmupExpandMisses,'
        'plan=$_idleWarmupPlanMisses,'
        'gen=${QuoteContent.cacheGeneration},'
        'rewarm=$_idleWarmupRewarms';
    final itemMountStats = 'count=$_scrollSessionItemMountCount,'
        'workUs=$_scrollSessionItemMountMicros,'
        'worstUs=$_scrollSessionWorstItemMountMicros';
    final builtRange = _scrollSessionItemBuildCount == 0
        ? 'none'
        : '$_scrollSessionMinBuiltIndex-$_scrollSessionMaxBuiltIndex';
    // 卡片记忆化：miss 才是真正建了一张新卡，hit 是被 Element.updateChild 短路掉的
    // 那些。整列表重建时 hit 应该几乎等于重建的条目数，miss 只剩真正变了的那几条。
    final itemMemoStats = 'size=${_quoteItemMemos.length},'
        'hit+${_quoteItemMemoHits - _scrollSessionStartMemoHits},'
        'miss+${_quoteItemMemoMisses - _scrollSessionStartMemoMisses}';
    final activityStats =
        'stateΔ=${_stateUpdateCount - _scrollSessionStartStateUpdateCount},'
        'buildΔ=${_noteListBuildCount - _scrollSessionStartNoteListBuildCount},'
        'widgetΔ=${_didUpdateWidgetCount - _scrollSessionStartDidUpdateWidgetCount},'
        'depsΔ=${_dependenciesChangedCount - _scrollSessionStartDependenciesChangedCount},'
        'dataΔ=${_dataStreamEventCount - _scrollSessionStartDataEventCount},'
        'reuseΔ=${_quoteInstanceReuseCount - _scrollSessionStartQuoteReuseCount},'
        'loadMoreAttemptΔ=${_loadMoreAttemptCount - _scrollSessionStartLoadMoreAttemptCount},'
        'loadMoreStartΔ=${_loadMoreStartCount - _scrollSessionStartLoadMoreStartCount},'
        'loadMoreSkipΔ=${_loadMoreSkipCount - _scrollSessionStartLoadMoreSkipCount},'
        'loadMore={${NoteListLoadMoreProfile.toCompactText()}},'
        'notif=$_scrollSessionNotificationStarts/$_scrollSessionNotificationUpdates/$_scrollSessionNotificationEnds,'
        'built=$_scrollSessionItemBuildCount@$builtRange,'
        'builtKind=p$_scrollSessionBuiltPlain/r$_scrollSessionBuiltRich/m$_scrollSessionBuiltMedia';
    final slowLayouts = _scrollSessionSlowItemLayouts
        .map((sample) => sample.toCompactText())
        .join('|');

    logDebug(
      '滚动性能摘要(复制此行): session=$_scrollSessionId, dir=$direction, '
      'offset=${_scrollSessionStartOffset.round()}→${_scrollSessionLastOffset.round()}, '
      'dist=${distance.round()}, range=${_scrollSessionMinOffset.round()}-${_scrollSessionMaxOffset.round()}, '
      'elapsed=${elapsedMs.toStringAsFixed(0)}ms, updates=$intervalSamples, '
      'eventJank=$jankyIntervals, eventAvg=${avgIntervalMs.toStringAsFixed(1)}ms, '
      'eventWorst=${(worstIntervalMicros / 1000.0).toStringAsFixed(1)}ms, '
      '${frameStats.toCompactText()}, '
      'quotes={${_quoteMixStatsText()}}, quoteContent={$quoteContentStats}, '
      'quoteItem={$quoteItemStats}, imageCache={$imageStats}, '
      'imageEmbed={$imageEmbedStats}, '
      'collapsedImage={$collapsedImageStats}, '
      'extent={start=${_scrollSessionStartMaxExtent.round()},'
      'end=${_scrollSessionLastMaxExtent.round()},'
      'range=${_scrollSessionMinMaxExtent.round()}-${_scrollSessionMaxMaxExtent.round()},'
      'changes=$_scrollSessionExtentChangeCount}, '
      'activity={$activityStats}, itemMemo={$itemMemoStats}, '
      'warmup={$warmupStats}, itemMount={$itemMountStats}, '
      'itemLayout={$itemLayoutStats}, slowLayouts=[$slowLayouts]',
      source: 'NoteListView.Perf',
    );
    _scrollSessionStartQuoteContentStats = null;
    _scrollSessionStartQuoteItemStats = null;
    _scrollSessionStartImageEmbedStats = null;
    // 这几个数要**保持数值类型**：`sentry_helper.dart` 靠 frameJank / worstFrameMs /
    // budgetMs 决定这条事务（连同它的 CPU profile）要不要上报，格式化成字符串就筛不动了。
    _scrollSessionTracer?.instant(scrollSessionFinalizeTraceName, arguments: {
      'frames': frameStats.frames,
      'frameJank': frameStats.jank,
      'droppedFrames': frameStats.dropped,
      'budgetMs': budgetMicros / 1000.0,
      'worstFrameMs': frameStats.worstFrameMs,
      'avgFrameMs': frameStats.avgFrameMs,
      'worstVsyncMs': frameStats.worstVsyncOverheadMs,
    });
    _scrollSessionTracer?.finish();
    _scrollSessionTracer = null;
    final sessionId = _scrollSessionId;
    if (sessionId != null) {
      JankDetector.endSession(sessionId);
    }
    _scrollSessionId = null;
    _releasePerfTimingsCallbackIfIdle();
  }

  /// 记录一张卡片的子树挂载耗时，见 [_NoteListItemPerfProbeElement]。
  void _recordNoteListItemMount({
    required int index,
    required String quoteId,
    required String kind,
    required int durationMicros,
  }) {
    if (!_scrollSessionPerfRecording) {
      return;
    }

    _scrollSessionItemMountCount++;
    _scrollSessionItemMountMicros += durationMicros;
    if (durationMicros > _scrollSessionWorstItemMountMicros) {
      _scrollSessionWorstItemMountMicros = durationMicros;
    }
  }

  void _recordNoteListItemLayout({
    required int index,
    required String quoteId,
    required String kind,
    required int durationMicros,
    required double height,
    required double? oldHeight,
  }) {
    if (!_scrollSessionPerfRecording) {
      return;
    }

    _scrollSessionItemLayoutCount++;
    _scrollSessionItemLayoutMicros += durationMicros;
    if (durationMicros > _scrollSessionWorstItemLayoutMicros) {
      _scrollSessionWorstItemLayoutMicros = durationMicros;
    }
    if (durationMicros > 8000) {
      _scrollSessionItemLayoutJank++;
    }

    const maxSamples = 8;
    if (durationMicros < 3000 &&
        _scrollSessionSlowItemLayouts.length >= maxSamples) {
      return;
    }

    final sample = _SlowItemLayoutSample(
      index: index,
      quoteId: quoteId,
      kind: kind,
      durationMicros: durationMicros,
      height: height,
      oldHeight: oldHeight,
    );
    _scrollSessionSlowItemLayouts.add(sample);
    _scrollSessionSlowItemLayouts.sort(
      (a, b) => b.durationMicros.compareTo(a.durationMicros),
    );
    if (_scrollSessionSlowItemLayouts.length > maxSamples) {
      _scrollSessionSlowItemLayouts.removeLast();
    }
  }

  void _startFirstOpenScrollPerfCapture() {
    if (!_firstOpenScrollPerfEnabled ||
        _firstOpenScrollPerfCaptured ||
        _firstOpenScrollPerfRecording ||
        !_initialDataLoaded) {
      return;
    }

    _firstOpenScrollPerfRecording = true;
    _firstOpenScrollFrameTimings.clear();
    _firstOpenScrollUpdateMicros.clear();
    _firstOpenScrollStopTimer?.cancel();
    _firstOpenTracer = AppTracer.start(
        'ThoughtEcho.NoteListView.firstOpenScroll',
        operation: 'ui.scroll.first');
    _ensurePerfTimingsCallback();
    logDebug('首次滑动性能监测开始', source: 'NoteListView.Perf');
  }

  void _stopFirstOpenScrollPerfCapture() {
    if (!_firstOpenScrollPerfRecording) {
      return;
    }

    _firstOpenScrollStopTimer?.cancel();
    _firstOpenScrollStopTimer = Timer(
      const Duration(milliseconds: 180),
      () => _finalizeFirstOpenScrollPerfCapture(),
    );
  }

  void _finalizeFirstOpenScrollPerfCapture() {
    if (!_firstOpenScrollPerfRecording) {
      return;
    }

    _firstOpenScrollPerfRecording = false;
    _firstOpenScrollPerfCaptured = true;
    _releasePerfTimingsCallbackIfIdle();

    if (_firstOpenScrollFrameTimings.isNotEmpty) {
      final frameStats = FrameTimingStats.of(
        _firstOpenScrollFrameTimings,
        budgetMicros: _frameBudgetMicros,
      );

      logDebug(
        '首次滑动性能结果(FrameTiming): ${frameStats.toCompactText()}',
        source: 'NoteListView.Perf',
      );
      _firstOpenTracer?.instant(
          'ThoughtEcho.NoteListView.firstOpenScroll.finalize',
          arguments: {
            'frames': frameStats.frames,
            'frameJank': frameStats.jank,
            'droppedFrames': frameStats.dropped,
            'worstFrameMs': frameStats.worstFrameMs.toStringAsFixed(1),
            'avgFrameMs': frameStats.avgFrameMs.toStringAsFixed(1),
          });
    } else {
      if (_firstOpenScrollUpdateMicros.length < 2) {
        logDebug(
          '首次滑动性能结果(滚动事件): 样本不足，updates=${_firstOpenScrollUpdateMicros.length}',
          source: 'NoteListView.Perf',
        );
        _firstOpenTracer?.finish();
        _firstOpenTracer = null;
        return;
      }

      int jankyIntervals = 0;
      int worstIntervalMicros = 0;
      int totalIntervalMicros = 0;

      for (int i = 1; i < _firstOpenScrollUpdateMicros.length; i++) {
        final int interval = _firstOpenScrollUpdateMicros[i] -
            _firstOpenScrollUpdateMicros[i - 1];
        if (interval > worstIntervalMicros) {
          worstIntervalMicros = interval;
        }
        totalIntervalMicros += interval;
        if (interval > 20000) {
          jankyIntervals++;
        }
      }

      final int sampleCount = _firstOpenScrollUpdateMicros.length - 1;
      final double avgIntervalMs = (totalIntervalMicros / sampleCount) / 1000.0;
      final double worstIntervalMs = worstIntervalMicros / 1000.0;

      logDebug(
        '首次滑动性能结果(滚动事件回退): samples=$sampleCount, '
        'jankIntervals=$jankyIntervals, '
        'avgInterval=${avgIntervalMs.toStringAsFixed(1)}ms, '
        'worstInterval=${worstIntervalMs.toStringAsFixed(1)}ms',
        source: 'NoteListView.Perf',
      );
      _firstOpenTracer?.instant(
          'ThoughtEcho.NoteListView.firstOpenScroll.finalize',
          arguments: {
            'samples': sampleCount,
            'jankIntervals': jankyIntervals,
            'avgIntervalMs': avgIntervalMs.toStringAsFixed(1),
            'worstIntervalMs': worstIntervalMs.toStringAsFixed(1),
          });
    }

    _firstOpenTracer?.finish();
    _firstOpenTracer = null;

    if (!mounted) {
      return;
    }
    _logNoteListPerfSnapshot('首次滑动缓存状态');
  }

  void _startLoadMorePerfCapture() {
    if (!_firstOpenScrollPerfEnabled || _loadMorePerfRecording) {
      return;
    }

    _loadMorePerfRecording = true;
    _loadMorePerfPendingFrameSettle = false;
    _loadMorePerfStartCount = _quotes.length;
    _loadMorePerfTriggerOffset =
        _scrollController.hasClients ? (_safeScrollOffset?.round() ?? 0) : 0;
    _loadMorePerfFrameTimings.clear();
    _loadMorePerfStopTimer?.cancel();
    _loadMorePerfStopwatch
      ..reset()
      ..start();
    _loadMoreTracer = AppTracer.start('ThoughtEcho.NoteListView.loadMore',
        operation: 'ui.load');
    _ensurePerfTimingsCallback();

    logDebug(
      '加载更多性能监测开始: startCount=$_loadMorePerfStartCount, '
      'offset=$_loadMorePerfTriggerOffset',
      source: 'NoteListView.Perf',
    );
  }

  void _markLoadMorePerfDataArrived() {
    if (!_loadMorePerfRecording || _loadMorePerfPendingFrameSettle) {
      return;
    }
    _loadMorePerfPendingFrameSettle = true;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_loadMorePerfRecording) {
        return;
      }
      _loadMorePerfStopTimer?.cancel();
      _loadMorePerfStopTimer = Timer(
        const Duration(milliseconds: 220),
        _finalizeLoadMorePerfCapture,
      );
    });
  }

  void _cancelLoadMorePerfCapture(String reason) {
    if (!_loadMorePerfRecording) {
      return;
    }

    _loadMorePerfStopTimer?.cancel();
    _loadMorePerfStopwatch.stop();
    _loadMorePerfRecording = false;
    _loadMorePerfPendingFrameSettle = false;
    _loadMoreTracer?.finish();
    _loadMoreTracer = null;
    _releasePerfTimingsCallbackIfIdle();

    logDebug(
      '加载更多性能监测取消: $reason, elapsed=${_loadMorePerfStopwatch.elapsedMilliseconds}ms',
      source: 'NoteListView.Perf',
    );
  }

  void _finalizeLoadMorePerfCapture() {
    if (!_loadMorePerfRecording) {
      return;
    }

    _loadMorePerfStopTimer?.cancel();
    _loadMorePerfStopwatch.stop();

    final elapsedMs = _loadMorePerfStopwatch.elapsedMilliseconds;
    final addedCount = (_quotes.length - _loadMorePerfStartCount).clamp(
      0,
      _quotes.length,
    );

    final frameStats = FrameTimingStats.of(
      _loadMorePerfFrameTimings,
      budgetMicros: _frameBudgetMicros,
    );

    logDebug(
      '加载更多性能结果: start=$_loadMorePerfStartCount, '
      'current=${_quotes.length}, added=$addedCount, hasMore=$_hasMore, '
      'elapsed=${elapsedMs}ms, ${frameStats.toCompactText()}',
      source: 'NoteListView.Perf',
    );
    _logNoteListPerfSnapshot('加载更多缓存状态');

    _loadMorePerfRecording = false;
    _loadMorePerfPendingFrameSettle = false;
    _releasePerfTimingsCallbackIfIdle();
  }

  void _settleLoadMoreGateAfterPage() {
    if (!_loadMoreAwaitingPage) {
      return;
    }

    _loadMoreAwaitingPage = false;
    // 分页那次数据事件已经处理完，关掉分段计时的事件窗口。
    NoteListLoadMoreProfile.endEventWindow();
    _loadMoreSettleTimer?.cancel();
    _loadMoreSettleTimer = Timer(
      const Duration(milliseconds: 320),
      _settleLoadMoreLoadingFlag,
    );
  }

  void _settleLoadMoreLoadingFlag() {
    if (!mounted || !_isLoading) {
      return;
    }
    // 滚动中不为收起底部加载指示触发整列表重建：普通赋值即可解除
    // _loadMore 的并发闸门（长距离连滑还能继续取页）；底部指示只在用户
    // 停在列表末尾时才可见，那时走 setState 分支正常收起。
    if (isListScrolling.value) {
      _isLoading = false;
      return;
    }
    _updateState(() {
      _isLoading = false;
    });
  }

  /// 数据事件把 `_quotes` 整表替换之后调用的滚动锚点兜底。
  ///
  /// 判断逻辑全在纯函数 [resolveScrollAnchorAction] 里（含各种边界与单测），
  /// 这里只负责取状态、执行结果。
  ///
  /// [previousOffset] 为数据应用之前的偏移量；为 null 表示这次只是「再试一次
  /// 之前挂起的还原」（例如滚动停止后的回调）。
  void _guardScrollAnchorAfterDataEvent(double? previousOffset) {
    // 既没有新偏移可记，也没有挂起的目标，就没必要多排一次帧回调。
    if ((previousOffset == null || previousOffset <= 0) &&
        !_scrollAnchor.hasPending) {
      return;
    }

    final generation = _scrollAnchor.generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollAnchor.isCurrent(generation)) return;
      _reconcileScrollAnchor(previousOffset);
    });
  }

  void _reconcileScrollAnchor(double? previousOffset) {
    final position = _safeScrollPosition;
    if (position == null) return;

    final now = DateTime.now();
    final decision = resolveScrollAnchorAction(
      previousOffset: previousOffset,
      pendingOffset: _scrollAnchor.peek(now),
      currentPixels: position.pixels,
      maxScrollExtent: position.maxScrollExtent,
      isDragging: isListDragActive.value,
      tolerance: NoteListViewState._dataEventScrollShiftTolerance,
    );

    switch (decision.action) {
      case ScrollAnchorAction.none:
        _scrollAnchor.clear();
        return;
      case ScrollAnchorAction.remember:
        if (!_scrollAnchor.remember(decision.targetOffset!, now)) {
          // 本轮夹紧已经超过有效期：用户早就滑到别处了，不能再拽他。
          logDebug(
            '滚动锚点已过期，放弃还原: ${decision.targetOffset!.round()}',
            source: 'NoteListView',
          );
          return;
        }
        logDebug(
          '滚动锚点暂存待还原: ${decision.targetOffset?.round()} '
          '(max=${position.maxScrollExtent.round()}, '
          'dragging=${isListDragActive.value}, quotes=${_quotes.length})',
          source: 'NoteListView',
        );
        return;
      case ScrollAnchorAction.restore:
        _scrollAnchor.clear();
        position.jumpTo(decision.targetOffset!);
        logDebug(
          '还原被夹掉的滚动位置: ${decision.targetOffset!.round()}',
          source: 'NoteListView',
        );
        return;
    }
  }

  /// 用户重新按住列表、或筛选变化要求回到顶部时调用：
  /// 这两种情况下旧的还原目标都已经作废，不能再把用户拽回去。
  void _cancelPendingScrollRestore() => _scrollAnchor.cancel();

  void _resetLoadMoreGate() {
    _loadMoreAwaitingPage = false;
    NoteListLoadMoreProfile.endEventWindow();
    _loadMoreSettleTimer?.cancel();
    _loadMoreSettleTimer = null;
  }

  /// 空闲预取：趁列表静止逐页加载后续数据，直到覆盖一次长距离快滑所需的
  /// 条数（[NoteListViewState._idlePrefetchTargetItems]）。分页产生的数据事件
  /// 会整表替换 `_quotes` 并触发全列表重建，发生在滚动帧内就是首滑卡顿的
  /// 主要来源之一；挪到静止期后掉帧对用户不可见。
  void _scheduleIdlePrefetch({
    Duration delay = const Duration(milliseconds: 600),
  }) {
    _idlePrefetchTimer?.cancel();
    // 应用不在前台（inactive/hidden/paused）时分页查询会被生命周期门控拒绝，
    // 推迟到回到前台再预取，避免后台定时器触发注定失败的查询。
    if (!widget.isActive || !_isLifecycleActive) {
      _pendingIdlePrefetchOnActive = true;
      return;
    }
    _pendingIdlePrefetchOnActive = false;
    _idlePrefetchTimer = Timer(delay, _runIdlePrefetchTick);
  }

  void _runIdlePrefetchTick() {
    if (!mounted || !_hasMore) return;
    if (!widget.isActive || !_isLifecycleActive) {
      _pendingIdlePrefetchOnActive = true;
      return;
    }
    if (_quotes.length >= NoteListViewState._idlePrefetchTargetItems) return;
    // 搜索结果集通常短暂且随输入频繁重建，不值得后台预取。
    if (_effectiveSearchQuery.isNotEmpty) return;
    if (isListScrolling.value ||
        _isUserScrolling ||
        _isAutoScrolling ||
        _isLoading) {
      _scheduleIdlePrefetch();
      return;
    }
    unawaited(
      _loadMore(showErrorFeedback: false).then((succeeded) {
        if (succeeded && mounted) {
          _scheduleIdlePrefetch();
        }
      }),
    );
  }

  /// 修复：检测并修复滚动范围异常
  /// 当用户滚动到接近底部但列表提前终止时，尝试强制刷新
  void _checkAndFixScrollExtentAnomaly() {
    if (!mounted || !_scrollController.hasClients) return;
    if (_isLoading || !_hasMore) return;

    final position = _safeScrollPosition;
    if (position == null) return;
    final maxExtent = position.maxScrollExtent;
    final currentOffset = position.pixels;

    // 如果用户滚动到了接近底部（最后 200 像素），但 _hasMore 为 true
    // 且列表似乎没有更多内容可滚动，这可能是异常情况
    if (maxExtent > 0 && currentOffset > maxExtent - 200) {
      // 检查是否实际还有更多数据
      final db = _databaseService ?? _readDatabaseService();
      final dbHasMore = db.hasMoreQuotes;

      if (dbHasMore && !_isLoading) {
        // 数据库表示还有更多数据，但列表可能没有正确更新
        _scrollExtentCheckCounter++;
        logDebug(
          '检测到可能的滚动范围异常 (第 $_scrollExtentCheckCounter 次): '
          'maxExtent=$maxExtent, offset=$currentOffset, dbHasMore=$dbHasMore',
          source: 'NoteListView',
        );

        if (_scrollExtentCheckCounter >=
            NoteListViewState._maxScrollExtentChecks) {
          // 多次检测到异常，尝试强制加载更多
          logDebug('触发强制加载更多数据以修复滚动范围', source: 'NoteListView');
          _scrollExtentCheckCounter = 0;
          _forceLoadMore();
        }
      } else if (!dbHasMore && _hasMore) {
        // 数据库表示没有更多数据，但本地状态不一致，同步状态
        logDebug('同步 _hasMore 状态: 从 true 改为 false', source: 'NoteListView');
        _updateState(() {
          _hasMore = false;
        });
        _scrollExtentCheckCounter = 0;
      }
    } else {
      // 不在底部区域，重置计数器
      _scrollExtentCheckCounter = 0;
    }
  }

  /// 修复：强制加载更多数据
  Future<void> _forceLoadMore() async {
    if (!mounted || _isLoading) return;

    logDebug('强制加载更多数据开始', source: 'NoteListView');

    _updateState(() {
      _isLoading = true;
    });

    try {
      final db = _databaseService ?? _readDatabaseService();
      await db.loadMoreQuotes();

      if (mounted) {
        _updateState(() {
          _hasMore = db.hasMoreQuotes;
          _isLoading = false;
        });
      }
    } catch (e, stackTrace) {
      logErrorOnce(
        '强制加载更多数据失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'NoteListView',
      );
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        _updateState(() {
          _isLoading = false;
        });
        _showErrorSnackBar(
          _resolvePaginationSnackBarErrorMessage(l10n, e),
          onRetry: () {
            unawaited(_loadMore());
          },
        );
      }
    }
  }

  RenderObject? _positioningRenderObject() {
    return _positioningItemKey?.currentContext?.findRenderObject();
  }

  double? _calculateDesiredOffset(RenderObject renderObject) {
    if (!_scrollController.hasClients) {
      return null;
    }

    final viewport = RenderAbstractViewport.of(renderObject);
    final reveal = viewport.getOffsetToReveal(renderObject, 0.0);
    final position = _safeScrollPosition;
    if (position == null) return null;

    return (reveal.offset - 12.0)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
  }

  bool _isScrollOffsetFartherThan(double targetOffset, double tolerance) {
    final offset = _safeScrollOffset;
    return offset == null || (offset - targetOffset).abs() > tolerance;
  }

  bool _isScrollOffsetWithin(double targetOffset, double tolerance) {
    final offset = _safeScrollOffset;
    return offset != null && (offset - targetOffset).abs() <= tolerance;
  }

  Future<bool> _alignPositioningTarget({
    required String quoteId,
    required int index,
    required bool forceAlignToTop,
  }) async {
    final renderObject = _positioningRenderObject();
    if (renderObject == null) {
      return false;
    }

    final position = _safeScrollPosition;
    if (position == null) return false;
    final targetOffset = RenderAbstractViewport.of(renderObject)
        .getOffsetToReveal(
          renderObject,
          0.0,
        )
        .offset;

    if (shouldSkipVisibleTargetAlignment(
      targetOffset: targetOffset,
      currentOffset: position.pixels,
      viewportExtent: position.viewportDimension,
      forceAlignToTop: forceAlignToTop,
    )) {
      return true;
    }

    final initialDesiredOffset = _calculateDesiredOffset(renderObject);
    if (initialDesiredOffset == null) {
      return false;
    }
    var desiredOffset = initialDesiredOffset;

    try {
      for (var attempt = 0; attempt < 3; attempt++) {
        if (!mounted || !_scrollController.hasClients) {
          return false;
        }

        if (_isScrollOffsetFartherThan(desiredOffset, 2.0)) {
          await _scrollController.animateTo(
            desiredOffset,
            duration: attempt == 0
                ? QuoteItemWidget.expandCollapseDuration
                : const Duration(milliseconds: 110),
            curve: Curves.easeOutCubic,
          );
        }

        await WidgetsBinding.instance.endOfFrame;
        final correctedRenderObject = _positioningRenderObject();
        if (correctedRenderObject == null) {
          return false;
        }
        final correctedOffset = _calculateDesiredOffset(correctedRenderObject);
        if (correctedOffset == null) {
          return false;
        }
        if (_isScrollOffsetWithin(correctedOffset, 2.0)) {
          logDebug(
            '滚动完成（精确对齐）: $quoteId (index: $index)',
            source: 'NoteListView',
          );
          return true;
        }
        desiredOffset = correctedOffset;
      }
    } catch (e, st) {
      logDebug('滚动失败: $e\n$st', source: 'NoteListView');
    }

    return false;
  }

  Future<bool> _positionAndAlignQuote(
    String quoteId,
    int index, {
    required bool forceAlignToTop,
  }) async {
    if (!mounted || !_scrollController.hasClients) {
      return false;
    }

    final request = ++_positioningRequest;
    var positioned = false;
    _positioningQuoteId = quoteId;
    _positioningItemKey = GlobalKey(debugLabel: 'positioning-$quoteId');
    _isAutoScrolling = true;
    _updateState(() {});
    await WidgetsBinding.instance.endOfFrame;

    try {
      if (await _alignPositioningTarget(
        quoteId: quoteId,
        index: index,
        forceAlignToTop: forceAlignToTop,
      )) {
        positioned = true;
        return true;
      }

      final position = _safeScrollPosition;
      if (position == null) {
        return false;
      }
      final itemFraction =
          _quotes.length <= 1 ? 0.0 : index / (_quotes.length - 1);
      final estimatedOffset = position.maxScrollExtent * itemFraction;
      position.jumpTo(estimatedOffset);
      await WidgetsBinding.instance.endOfFrame;
      if (await _alignPositioningTarget(
        quoteId: quoteId,
        index: index,
        forceAlignToTop: forceAlignToTop,
      )) {
        positioned = true;
        return true;
      }

      // Variable-height lazy lists cannot reveal a distant child by context
      // until it has been built. Scan by viewport-sized jumps only as a
      // fallback; the proportional jump above handles the common case.
      var candidateOffset = 0.0;
      var attempts = 0;
      while (mounted && _scrollController.hasClients && attempts < 600) {
        final currentPosition = _safeScrollPosition;
        if (currentPosition == null) break;
        final maxOffset = currentPosition.maxScrollExtent;
        if (candidateOffset > maxOffset + 1.0) {
          break;
        }

        currentPosition.jumpTo(candidateOffset.clamp(0.0, maxOffset));
        await WidgetsBinding.instance.endOfFrame;
        if (await _alignPositioningTarget(
          quoteId: quoteId,
          index: index,
          forceAlignToTop: forceAlignToTop,
        )) {
          positioned = true;
          return true;
        }

        final step = (_safeScrollPosition?.viewportDimension ?? 480.0) * 0.8;
        final clampedStep = step.clamp(
          240.0,
          800.0,
        );
        candidateOffset += clampedStep;
        attempts++;
      }

      logDebug(
        '未能构建并定位目标笔记: $quoteId (index: $index)',
        source: 'NoteListView',
      );
      return false;
    } finally {
      if (_positioningRequest == request) {
        _isAutoScrolling = false;
        if (!positioned && mounted) {
          _updateState(() {
            _positioningQuoteId = null;
            _positioningItemKey = null;
          });
          await WidgetsBinding.instance.endOfFrame;
        }
      }
    }
  }

  Future<bool> _loadMore({bool showErrorFeedback = true}) async {
    _loadMoreAttemptCount++;
    // 防止重复加载
    if (!_hasMore || _isLoading) {
      _loadMoreSkipCount++;
      logDebug(
        '跳过加载更多：_hasMore=$_hasMore, _isLoading=$_isLoading',
        source: 'NoteListView',
      );
      return true;
    }

    // 修复：在加载前先同步一次状态，确保 _hasMore 是最新的
    final db = _databaseService ?? _readDatabaseService();
    if (!db.hasMoreQuotes) {
      _loadMoreSkipCount++;
      logDebug('数据库显示无更多数据，同步 _hasMore 为 false', source: 'NoteListView');
      _cancelLoadMorePerfCapture('数据库显示无更多数据');
      _updateState(() {
        _hasMore = false;
      });
      return true;
    }

    // 仅作为并发保护；非首屏加载时 _isLoading 不改变可见 UI，避免多一次列表重建。
    _isLoading = true;
    _loadMoreSettleTimer?.cancel();
    _loadMoreAwaitingPage = true;
    _loadMoreRequestStartCount = _quotes.length;
    _loadMoreStartCount++;
    _startLoadMorePerfCapture();

    try {
      logDebug('触发加载更多，当前有${_quotes.length}条数据', source: 'NoteListView');
      // 分段计时，见 [NoteListLoadMoreProfile]：这一个 await 里包着 SQL、标签批查和
      // 整页反序列化，而它落在惯性帧的缝里。
      NoteListLoadMoreProfile.begin();
      final serviceStopwatch = Stopwatch()..start();
      await db.loadMoreQuotes();
      serviceStopwatch.stop();
      NoteListLoadMoreProfile.recordServiceCall(
        serviceStopwatch.elapsedMicroseconds,
      );
      // 成功路径由 watchQuotes 的流回调统一更新 _quotes/_hasMore/_isLoading，
      // 避免在流事件送达前把 _isLoading 提前置回 false，导致滚动惯性期间
      // 再次触发 loadMore，一次追加两页数据。
      return true;
    } catch (e, stackTrace) {
      _cancelLoadMorePerfCapture('加载失败: $e');
      _resetLoadMoreGate();
      _idlePrefetchTimer?.cancel();
      // 查询进行中应用切到后台：数据库层的前台生命周期门控会主动以
      // TimeoutException 中止分页查询。这是预期的暂停而非故障（没有数据丢失，
      // 游标与已加载列表保持不变），回到前台后重新预取即可，不上报错误、不弹提示。
      // 与 DatabaseService._loadMoreQuotesInternal / handleInitialError 的处理一致。
      if (e is TimeoutException && !_isLifecycleActive) {
        logDebug(
          '应用处于非活跃生命周期，分页加载已暂停，回到前台后继续: $e',
          source: 'NoteListView',
        );
        _pendingIdlePrefetchOnActive = true;
        if (mounted) {
          _updateState(() {
            _isLoading = false;
          });
        }
        return false;
      }
      logErrorOnce(
        '加载更多数据失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'NoteListView',
      );
      if (mounted) {
        _updateState(() {
          _isLoading = false;
        });
        if (showErrorFeedback) {
          final l10n = AppLocalizations.of(context);
          _showErrorSnackBar(
            _resolvePaginationSnackBarErrorMessage(l10n, e),
            onRetry: () {
              unawaited(_loadMore());
            },
          );
        }
      }
      return false;
    }
  }
}
