part of '../database_service.dart';

/// Mixin providing core query operations for DatabaseService.
mixin _DatabaseQueryMixin on _DatabaseServiceBase {
  static const List<String> _listQueryColumns = <String>[
    'q.id',
    'q.content',
    'q.date',
    'q.source',
    'q.source_author',
    'q.source_work',
    'q.category_id',
    'q.color_hex',
    'q.location',
    'q.poi_name',
    'q.latitude',
    'q.longitude',
    'q.weather',
    'q.temperature',
    'q.edit_source',
    'q.delta_content',
    'q.day_period',
    'q.last_modified',
    'q.favorite_count',
    'q.is_deleted',
    'q.deleted_at',
  ];

  static const List<String> _listQueryColumnsWithExt = <String>[
    ..._listQueryColumns,
    'q.ext_attributes',
  ];

  String _buildQuoteQuerySignature({
    required List<String>? tagIds,
    required String? categoryId,
    required int offset,
    required int limit,
    required String orderBy,
    required String? searchQuery,
    required List<String>? selectedWeathers,
    required List<String>? selectedDayPeriods,
    required bool excludeHiddenNotes,
    required String? dateStart,
    required String? dateEnd,
    required bool includeDeleted,
    required bool enforceForegroundLifecycle,
    required bool includeExtAttributes,
  }) {
    final normalizedTags = tagIds == null || tagIds.isEmpty
        ? const <String>[]
        : (tagIds.toSet().toList()..sort());
    final isQueryingHiddenTag =
        normalizedTags.contains(_DatabaseServiceBase.hiddenTagId);
    final shouldExcludeHidden = excludeHiddenNotes && !isQueryingHiddenTag;
    final normalizedCategory =
        (categoryId == null || categoryId.isEmpty) ? '' : categoryId;
    final normalizedSearch =
        (searchQuery == null || searchQuery.isEmpty) ? '' : searchQuery;
    final normalizedWeathers =
        selectedWeathers == null || selectedWeathers.isEmpty
            ? const <String>[]
            : (selectedWeathers.toSet().toList()..sort());
    final normalizedDayPeriods =
        selectedDayPeriods == null || selectedDayPeriods.isEmpty
            ? const <String>[]
            : (selectedDayPeriods.toSet().toList()..sort());
    final normalizedOrderBy = sanitizeOrderBy(orderBy, prefix: 'q');
    final normalizedDateStart =
        (dateStart == null || dateStart.isEmpty) ? '' : dateStart;
    final normalizedDateEnd =
        (dateEnd == null || dateEnd.isEmpty) ? '' : dateEnd;

    return '${_coordinatorState.dataMutationEpoch}'
        '|tags:${normalizedTags.join(",")}'
        '|cat:$normalizedCategory'
        '|off:$offset|lim:$limit|ord:$normalizedOrderBy'
        '|q:$normalizedSearch'
        '|w:${normalizedWeathers.join(",")}'
        '|dp:${normalizedDayPeriods.join(",")}'
        '|hide:$shouldExcludeHidden'
        '|ds:$normalizedDateStart|de:$normalizedDateEnd'
        '|del:$includeDeleted'
        '|fg:$enforceForegroundLifecycle'
        '|ext:$includeExtAttributes';
  }

  Future<List<Quote>> _coalesceInFlightQuoteQuery({
    required String signature,
    required bool Function() isCancelled,
    required Future<List<Quote>> Function(_InFlightQuoteQuery flight) runFlight,
    bool isPaginationFlight = false,
  }) async {
    final inFlightMap = _coordinatorState.inFlightQuoteQueries;
    final existing = inFlightMap[signature];
    if (existing != null && !existing.completer.isCompleted) {
      logDebug('命中在途单航班查询合并: $signature');
      existing.addWaiter(isCancelled);
      try {
        final sharedResult = await existing.completer.future;
        return List<Quote>.of(sharedResult);
      } on _QueryCancelledException {
        if (_isDisposed || isCancelled()) {
          rethrow;
        }
        // 前序等待者刚触发取消的微任务竞态窗口：当前等待者仍有效，起飞新航班。
      }
    }

    final flight = _InFlightQuoteQuery(
      signature: signature,
      isPaginationFlight: isPaginationFlight,
    )..addWaiter(isCancelled);
    inFlightMap[signature] = flight;

    runFlight(flight).then(
      (result) {
        if (identical(inFlightMap[signature], flight)) {
          inFlightMap.remove(signature);
        }
        if (!flight.completer.isCompleted) {
          flight.completer.complete(result);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (identical(inFlightMap[signature], flight)) {
          inFlightMap.remove(signature);
        }
        if (!flight.completer.isCompleted) {
          flight.completer.completeError(error, stackTrace);
        }
      },
    );

    final result = await flight.completer.future;
    return List<Quote>.of(result);
  }

  Future<List<Quote>> _executeRawUserQuotes({
    List<String>? tagIds,
    String? categoryId,
    int offset = 0,
    int limit = 10,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool excludeHiddenNotes = true,
    String? dateStart,
    String? dateEnd,
    bool includeDeleted = false,
    bool includeExtAttributes = false,
    bool Function()? isCancelled,
    bool enforceForegroundLifecycle = false,
  }) async {
    // 修复：确保数据库已完全初始化
    if (!_isInitialized) {
      logDebug('数据库尚未初始化，等待初始化完成...');
      if (_isInitializing && _initCompleter != null) {
        await _initCompleter!.future;
      } else {
        await init();
      }
    }

    // 优化：定期清理缓存而不是每次查询都清理
    scheduleCacheCleanupForParts();

    // 判断是否正在查询隐藏标签
    final isQueryingHiddenTag =
        tagIds != null && tagIds.contains(_DatabaseServiceBase.hiddenTagId);
    // 如果正在查询隐藏标签，则不排除隐藏笔记
    final shouldExcludeHidden = excludeHiddenNotes && !isQueryingHiddenTag;

    if (kIsWeb) {
      // Web平台的完整筛选逻辑
      var filtered = _memoryStore;

      // 排除隐藏笔记（除非正在查询隐藏标签）
      if (shouldExcludeHidden) {
        filtered = filtered
            .where(
              (q) => !q.tagIds.contains(_DatabaseServiceBase.hiddenTagId),
            )
            .toList();
      }

      if (!includeDeleted) {
        filtered = filtered.where((q) => !q.isDeleted).toList();
      }

      if (tagIds != null && tagIds.isNotEmpty) {
        final tagIdSet = tagIds.toSet();
        filtered = filtered
            .where((q) => q.tagIds.any((tag) => tagIdSet.contains(tag)))
            .toList();
      }
      if (categoryId != null && categoryId.isNotEmpty) {
        filtered = filtered.where((q) => q.categoryId == categoryId).toList();
      }
      if (searchQuery != null && searchQuery.isNotEmpty) {
        final query = searchQuery.toLowerCase();
        filtered = filtered
            .where(
              (q) =>
                  q.content.toLowerCase().contains(query) ||
                  (q.source?.toLowerCase().contains(query) ?? false) ||
                  (q.sourceAuthor?.toLowerCase().contains(query) ?? false) ||
                  (q.sourceWork?.toLowerCase().contains(query) ?? false),
            )
            .toList();
      }
      if (selectedWeathers != null && selectedWeathers.isNotEmpty) {
        filtered = filtered
            .where(
              (q) => q.weather != null && selectedWeathers.contains(q.weather),
            )
            .toList();
      }
      if (selectedDayPeriods != null && selectedDayPeriods.isNotEmpty) {
        filtered = filtered
            .where(
              (q) =>
                  q.dayPeriod != null &&
                  selectedDayPeriods.contains(q.dayPeriod),
            )
            .toList();
      }

      // 日期范围过滤
      if (dateStart != null && dateStart.isNotEmpty) {
        final startVal = DateTime.tryParse(dateStart);
        if (startVal != null) {
          filtered = filtered.where((q) {
            final qDate = DateTime.tryParse(q.date);
            return qDate != null &&
                (qDate.isAfter(startVal) || qDate.isAtSameMomentAs(startVal));
          }).toList();
        }
      }
      if (dateEnd != null && dateEnd.isNotEmpty) {
        final endVal = DateTime.tryParse(dateEnd);
        if (endVal != null) {
          final nextDay = endVal.add(const Duration(days: 1));
          filtered = filtered.where((q) {
            final qDate = DateTime.tryParse(q.date);
            return qDate != null && qDate.isBefore(nextDay);
          }).toList();
        }
      }

      // 排序（支持日期、喜爱度、名称）
      filtered.sort((a, b) {
        if (orderBy.startsWith('date')) {
          final dateA = DateTime.tryParse(a.date) ?? DateTime.now();
          final dateB = DateTime.tryParse(b.date) ?? DateTime.now();
          return orderBy.contains('ASC')
              ? dateA.compareTo(dateB)
              : dateB.compareTo(dateA);
        } else if (orderBy.startsWith('favorite_count')) {
          return orderBy.contains('ASC')
              ? a.favoriteCount.compareTo(b.favoriteCount)
              : b.favoriteCount.compareTo(a.favoriteCount);
        } else {
          return orderBy.contains('ASC')
              ? a.content.compareTo(b.content)
              : b.content.compareTo(a.content);
        }
      });

      // 分页 - 修复：确保正确处理边界情况
      final start = offset.clamp(0, filtered.length);
      final end = (offset + limit).clamp(0, filtered.length);

      logDebug(
        'Web分页：总数据${filtered.length}条，offset=$offset，limit=$limit，start=$start，end=$end',
      );

      // 如果起始位置已经超出数据范围，直接返回空列表
      if (start >= filtered.length) {
        logDebug('起始位置超出范围，返回空列表');
        return [];
      }

      final result = filtered.sublist(start, end);
      logDebug('Web分页返回${result.length}条数据');
      return result;
    }

    // 统一查询超时唯一权威与协作式取消重试机制
    return _executeQueryWithRetry(
      (shouldAbortAttempt) async {
        final db = await safeDatabase; // 使用安全的数据库访问
        return _performDatabaseQuery(
          db: db,
          tagIds: tagIds,
          categoryId: categoryId,
          searchQuery: searchQuery,
          selectedWeathers: selectedWeathers,
          selectedDayPeriods: selectedDayPeriods,
          orderBy: orderBy,
          limit: limit,
          offset: offset,
          excludeHiddenNotes: shouldExcludeHidden,
          dateStart: dateStart,
          dateEnd: dateEnd,
          includeDeleted: includeDeleted,
          includeExtAttributes: includeExtAttributes,
          shouldAbortAttempt: shouldAbortAttempt,
          enforceForegroundLifecycle: enforceForegroundLifecycle,
        );
      },
      isCancelled: isCancelled,
      enforceForegroundLifecycle: enforceForegroundLifecycle,
    );
  }

  /// 获取笔记列表，支持标签、分类、搜索、天气和时间段筛选。
  ///
  /// - 外部公开调用方（备份、媒体引用扫描、统计、AI 工具等）不启用前台生命周期门控，
  ///   即使导出/巡检期间应用切换焦点也能完整读取 SQLite，仅在真实底层异常时记录单次错误日志并降级返回 `[]`；
  /// - 分页/回填内部通道通过 [_paginationThrowingQueryZoneKey] 调用时启用前台生命周期门控并向上透传原始 `(error, stackTrace)`。
  @override
  Future<List<Quote>> getUserQuotes({
    List<String>? tagIds,
    String? categoryId,
    int offset = 0,
    int limit = 10,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers, // 天气筛选
    List<String>? selectedDayPeriods, // 时间段筛选
    bool excludeHiddenNotes = true, // 默认排除隐藏笔记
    String? dateStart,
    String? dateEnd,
    bool includeDeleted = false,
    bool includeExtAttributes = false,
  }) async {
    final paginationContext = Zone.current[_paginationThrowingQueryZoneKey]
        as _PaginationQueryZoneContext?;
    if (paginationContext != null) {
      return _executeRawUserQuotes(
        tagIds: tagIds,
        categoryId: categoryId,
        offset: offset,
        limit: limit,
        orderBy: orderBy,
        searchQuery: searchQuery,
        selectedWeathers: selectedWeathers,
        selectedDayPeriods: selectedDayPeriods,
        excludeHiddenNotes: excludeHiddenNotes,
        dateStart: dateStart,
        dateEnd: dateEnd,
        includeDeleted: includeDeleted,
        includeExtAttributes: includeExtAttributes,
        isCancelled: paginationContext.isCancelled,
        enforceForegroundLifecycle:
            paginationContext.enforceForegroundLifecycle,
      );
    }

    final signature = _buildQuoteQuerySignature(
      tagIds: tagIds,
      categoryId: categoryId,
      offset: offset,
      limit: limit,
      orderBy: orderBy,
      searchQuery: searchQuery,
      selectedWeathers: selectedWeathers,
      selectedDayPeriods: selectedDayPeriods,
      excludeHiddenNotes: excludeHiddenNotes,
      dateStart: dateStart,
      dateEnd: dateEnd,
      includeDeleted: includeDeleted,
      enforceForegroundLifecycle: false,
      includeExtAttributes: includeExtAttributes,
    );

    try {
      return await _coalesceInFlightQuoteQuery(
        signature: signature,
        isCancelled: () => _isDisposed,
        runFlight: (flight) => _executeRawUserQuotes(
          tagIds: tagIds,
          categoryId: categoryId,
          offset: offset,
          limit: limit,
          orderBy: orderBy,
          searchQuery: searchQuery,
          selectedWeathers: selectedWeathers,
          selectedDayPeriods: selectedDayPeriods,
          excludeHiddenNotes: excludeHiddenNotes,
          dateStart: dateStart,
          dateEnd: dateEnd,
          includeDeleted: includeDeleted,
          includeExtAttributes: includeExtAttributes,
          isCancelled: () => _isDisposed || flight.areAllWaitersCancelled,
          enforceForegroundLifecycle: false,
        ),
      );
    } on _QueryCancelledException {
      return [];
    } catch (e, stackTrace) {
      logErrorOnce(
        '获取笔记失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
      return [];
    }
  }

  /// 带协作式取消与全链路堆栈保留的查询重试执行器（中间层仅抛错不写错误日志）。
  Future<T> _executeQueryWithRetry<T>(
    Future<T> Function(bool Function() shouldAbortAttempt) query, {
    int maxRetries = 2,
    Duration? timeout,
    bool Function()? isCancelled,
    bool enforceForegroundLifecycle = false,
  }) async {
    final actualTimeout = timeout ?? _getOptimalTimeout();

    for (int attempt = 0; attempt < maxRetries; attempt++) {
      if (_isDisposed || (isCancelled?.call() ?? false)) {
        throw const _QueryCancelledException('cancelled_before_attempt');
      }
      if (enforceForegroundLifecycle && !_isAppLifecycleActive()) {
        Error.throwWithStackTrace(
          TimeoutException('数据库查询在后台态已暂停', actualTimeout),
          StackTrace.current,
        );
      }

      var attemptAborted = false;
      bool shouldAbortAttempt() =>
          attemptAborted ||
          _isDisposed ||
          (isCancelled?.call() ?? false) ||
          (enforceForegroundLifecycle && !_isAppLifecycleActive());

      try {
        final completer = Completer<T>();
        final callerStackTrace = StackTrace.current;
        Timer? timeoutTimer;

        timeoutTimer = Timer(actualTimeout, () {
          attemptAborted = true;
          if (!completer.isCompleted) {
            completer.completeError(
              TimeoutException('数据库查询超时', actualTimeout),
              callerStackTrace,
            );
          }
        });

        query(shouldAbortAttempt).then(
          (result) {
            timeoutTimer?.cancel();
            if (!completer.isCompleted) {
              completer.complete(result);
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            timeoutTimer?.cancel();
            if (!completer.isCompleted) {
              completer.completeError(error, stackTrace);
            }
          },
        );

        final result = await completer.future;
        timeoutTimer.cancel();
        return result;
      } on _QueryCancelledException {
        rethrow;
      } catch (e) {
        if (_isDisposed || (isCancelled?.call() ?? false)) {
          throw const _QueryCancelledException('cancelled_after_error');
        }

        if (attempt == maxRetries - 1 || e is! TimeoutException) {
          rethrow;
        }

        if (enforceForegroundLifecycle && !_isAppLifecycleActive()) {
          logDebug('应用处于非活跃生命周期状态，中止数据库超时重试');
          rethrow;
        }

        _coordinatorState.debugQueryStageObserver?.call('retry_wait');
        logDebug('查询超时，准备重试 (${attempt + 1}/$maxRetries)');
        await Future<void>.delayed(
          Duration(milliseconds: 500 * (attempt + 1)),
        );

        if (_isDisposed || (isCancelled?.call() ?? false)) {
          throw const _QueryCancelledException('cancelled_after_backoff');
        }
        if (enforceForegroundLifecycle && !_isAppLifecycleActive()) {
          logDebug('重试等待期间应用进入非活跃生命周期状态，中止重试');
          rethrow;
        }
      }
    }

    throw StateError('查询重试失败');
  }

  /// 根据平台和设备性能获取最优超时时间
  Duration _getOptimalTimeout() => DatabaseService.optimalQueryTimeout();

  /// 执行实际的数据库查询（修复版本）
  Future<List<Quote>> _performDatabaseQuery({
    required Database db,
    List<String>? tagIds,
    String? categoryId,
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    required String orderBy,
    required int limit,
    required int offset,
    bool excludeHiddenNotes = true,
    String? dateStart,
    String? dateEnd,
    bool includeDeleted = false,
    bool includeExtAttributes = false,
    bool Function()? shouldAbortAttempt,
    bool enforceForegroundLifecycle = false,
  }) async {
    if (shouldAbortAttempt != null && shouldAbortAttempt()) {
      if (enforceForegroundLifecycle && !_isAppLifecycleActive()) {
        Error.throwWithStackTrace(
          TimeoutException('数据库查询在后台态已中止'),
          StackTrace.current,
        );
      }
      throw const _QueryCancelledException('aborted_before_sql_query');
    }

    // 修复：添加数据库连接状态检查
    if (!db.isOpen) {
      throw Exception('数据库连接已关闭');
    }
    // 优化：使用单一查询替代两步查询，减少数据库往返
    List<String> conditions = [];
    List<dynamic> args = [];

    // 排除隐藏笔记（如果需要）
    if (excludeHiddenNotes) {
      conditions.add('''
        NOT EXISTS (
          SELECT 1 FROM quote_tags qt_hidden
          WHERE qt_hidden.quote_id = q.id
          AND qt_hidden.tag_id = ?
        )
      ''');
      args.add(_DatabaseServiceBase.hiddenTagId);
    }

    if (!includeDeleted) {
      conditions.add('(q.is_deleted = 0 OR q.is_deleted IS NULL)');
    }

    // 分类筛选
    if (categoryId != null && categoryId.isNotEmpty) {
      conditions.add('q.category_id = ?');
      args.add(categoryId);
    }

    // 日期范围筛选
    if (dateStart != null && dateStart.isNotEmpty) {
      conditions.add('q.date >= ?');
      args.add(dateStart);
    }
    if (dateEnd != null && dateEnd.isNotEmpty) {
      final endVal = DateTime.tryParse(dateEnd);
      if (endVal != null) {
        final nextDay = endVal.add(const Duration(days: 1));
        final nextDayStr =
            "${nextDay.year.toString().padLeft(4, '0')}-${nextDay.month.toString().padLeft(2, '0')}-${nextDay.day.toString().padLeft(2, '0')}";
        conditions.add('q.date < ?');
        args.add(nextDayStr);
      }
    }

    // 优化：搜索查询使用FTS（全文搜索）如果可用，否则使用优化的LIKE查询
    _applySearchQuery(searchQuery, conditions, args);

    // 天气筛选
    if (selectedWeathers != null && selectedWeathers.isNotEmpty) {
      final weatherPlaceholders = selectedWeathers.map((_) => '?').join(',');
      conditions.add('q.weather IN ($weatherPlaceholders)');
      args.addAll(selectedWeathers);
    }

    // 时间段筛选
    if (selectedDayPeriods != null && selectedDayPeriods.isNotEmpty) {
      final dayPeriodPlaceholders =
          selectedDayPeriods.map((_) => '?').join(',');
      conditions.add('q.day_period IN ($dayPeriodPlaceholders)');
      args.addAll(selectedDayPeriods);
    }

    /// 修复：优化标签筛选查询，减少复杂度
    /// 关键修复：始终使用独立的 LEFT JOIN 获取所有标签，不受筛选条件影响
    if (tagIds != null && tagIds.isNotEmpty) {
      if (tagIds.length == 1) {
        // 单标签查询：使用简单的INNER JOIN筛选，但用另一个JOIN获取所有标签
        conditions.add('''
          EXISTS (
            SELECT 1 FROM quote_tags qt_filter
            WHERE qt_filter.quote_id = q.id
            AND qt_filter.tag_id = ?
          )
        ''');
        args.add(tagIds.first);
      } else {
        // 多标签查询：使用多个 EXISTS 子查询替代 GROUP BY + HAVING，利用索引实现快速点查和提前返回
        for (final tagId in tagIds) {
          conditions.add('''
            EXISTS (
              SELECT 1 FROM quote_tags qt_filter
              WHERE qt_filter.quote_id = q.id
              AND qt_filter.tag_id = ?
            )
          ''');
          args.add(tagId);
        }
      }
    }

    // 始终使用独立的 LEFT JOIN 来获取所有标签（不受筛选条件影响）
    // 优化：使用标量子查询替代 LEFT JOIN 和 GROUP BY，避免全表聚合开销

    final correctedOrderBy = sanitizeOrderBy(orderBy, prefix: 'q');

    final whereStr = conditions.isNotEmpty ? conditions.join(' AND ') : null;

    if (kDebugMode) {
      logDebug(
          '执行优化查询: quotes q WHERE $whereStr ORDER BY $correctedOrderBy LIMIT $limit OFFSET $offset\n参数: [REDACTED]');
    }

    /// 修复：增强查询性能监控和慢查询检测
    /// 修复：始终使用 qt.tag_id 获取所有标签
    // 优化：指定查询列，排除大文本字段(ai_analysis, summary等)以提升列表加载性能
    // 注意：delta_content 必须保留！列表卡片通过 QuoteContent 组件渲染富文本（加粗、图片等）
    // 安全：避免使用 db.rawQuery 拼接 orderBy 引发潜在 SQL 注入
    _coordinatorState.debugQueryStageObserver?.call('sql_query');
    final stopwatch = Stopwatch()..start();
    final maps = await db.query(
      'quotes q',
      columns:
          includeExtAttributes ? _listQueryColumnsWithExt : _listQueryColumns,
      where: whereStr,
      whereArgs: args.isNotEmpty ? args : null,
      orderBy: correctedOrderBy,
      limit: limit,
      offset: offset,
    );
    stopwatch.stop();

    final sqlMicros = stopwatch.elapsedMicroseconds;
    final queryTime = stopwatch.elapsedMilliseconds;

    // 记录查询统计（用于性能分析）
    _updateQueryStats('getQuotesCount', queryTime);

    // 慢查询检测和警告（阈值降低到100ms，更敏感）
    if (queryTime > 100) {
      final level = queryTime > 1000
          ? '🔴 严重慢查询'
          : queryTime > 500
              ? '⚠️ 慢查询警告'
              : 'ℹ️ 性能提示';
      logDebug('$level: 查询耗时 ${queryTime}ms');

      if (queryTime > 500) {
        logDebug(
            '慢查询SQL: quotes q WHERE $whereStr ORDER BY $correctedOrderBy LIMIT $limit OFFSET $offset');
        logDebug('查询参数: [REDACTED]');
      }
    }

    logDebug('查询完成，耗时: ${queryTime}ms，结果数量: ${maps.length}');

    // 更新性能统计
    _updateQueryStats('getUserQuotes', queryTime);

    if (shouldAbortAttempt != null && shouldAbortAttempt()) {
      if (enforceForegroundLifecycle && !_isAppLifecycleActive()) {
        Error.throwWithStackTrace(
          TimeoutException('数据库标签批查在后台态已中止'),
          StackTrace.current,
        );
      }
      throw const _QueryCancelledException('aborted_before_tags_batch');
    }

    if (maps.isEmpty) {
      NoteListLoadMoreProfile.recordQuery(
        sqlMicros: sqlMicros,
        tagsMicros: 0,
        parseMicros: 0,
        rowCount: 0,
      );
      return [];
    }

    // Fetch tags for the retrieved quotes
    final quoteIds = maps.map((m) => m['id']).whereType<String>().toList();

    final tagsByQuoteId = <String, List<String>>{};
    final tagsStopwatch = Stopwatch()..start();

    // ⚡ Bolt: 使用 batch 批量执行查询，减少数据库往返和 N+1 开销
    final batch = db.batch();

    for (int i = 0; i < quoteIds.length; i += 900) {
      final end = (i + 900 < quoteIds.length) ? i + 900 : quoteIds.length;
      final batchIds = quoteIds.sublist(i, end);
      // 占位符只包含字面量 '?'，实际值始终经 whereArgs 参数绑定
      final placeholders = List.filled(batchIds.length, '?').join(',');

      batch.query(
        'quote_tags',
        columns: ['quote_id', 'tag_id'],
        where: 'quote_id IN ($placeholders)',
        whereArgs: batchIds,
      );
    }

    _coordinatorState.debugQueryStageObserver?.call('tags_batch');
    final allTagMaps = await batch.commit();

    if (shouldAbortAttempt != null && shouldAbortAttempt()) {
      if (enforceForegroundLifecycle && !_isAppLifecycleActive()) {
        Error.throwWithStackTrace(
          TimeoutException('数据库反序列化在后台态已中止'),
          StackTrace.current,
        );
      }
      throw const _QueryCancelledException('aborted_before_parse');
    }

    for (final result in allTagMaps) {
      if (result is! List) continue;
      for (final item in result) {
        // 关联表的值同样不能硬转：一个坏值抛出来会连累整批查询，而逐行兜底
        // （_parseQuoteRows）根本还没轮到运行。
        if (item is! Map) continue;
        final quoteId = item['quote_id'];
        final tagId = item['tag_id'];
        if (quoteId is! String || tagId is! String) continue;
        tagsByQuoteId.putIfAbsent(quoteId, () => []).add(tagId);
      }
    }

    tagsStopwatch.stop();

    // 反序列化单独计时：一页 50 条带完整 delta_content，这一段是纯 UI 线程工作，
    // 和 SQL 等待完全不同性质，混在一起就分不出该优化哪一头。
    final parseStopwatch = Stopwatch()..start();
    final quotes = _parseQuoteRows(maps, tagsByQuoteId: tagsByQuoteId);
    parseStopwatch.stop();

    NoteListLoadMoreProfile.recordQuery(
      sqlMicros: sqlMicros,
      tagsMicros: tagsStopwatch.elapsedMicroseconds,
      parseMicros: parseStopwatch.elapsedMicroseconds,
      rowCount: quotes.length,
    );

    return quotes;
  }

  /// 基于 `(date DESC, id DESC)` 复合游标分页读取笔记，并返回原始查询行数与原始末尾行游标。
  ///
  /// 当页内包含解析损坏的行被 `_parseQuoteRows` 跳过时，`quotes.length` 可能小于 `limit`，
  /// 调用方必须依据 `rawRowCount` / `hasMore` 与 `nextCursorDate` / `nextCursorId` 推进分页，
  /// 避免因单条损坏记录导致提前终止导出。
  Future<
      ({
        List<Quote> quotes,
        int rawRowCount,
        String? nextCursorDate,
        String? nextCursorId,
        bool hasMore,
      })> getUserQuotesCursorPage({
    String? cursorDate,
    String? cursorId,
    int limit = 50,
    bool excludeHiddenNotes = false,
    bool includeDeleted = true,
  }) async {
    final db = database;
    if (!db.isOpen) {
      throw Exception('数据库连接已关闭');
    }

    final conditions = <String>[];
    final args = <Object?>[];

    if (excludeHiddenNotes) {
      conditions.add('''
        NOT EXISTS (
          SELECT 1 FROM quote_tags qt_hidden
          WHERE qt_hidden.quote_id = q.id
          AND qt_hidden.tag_id = ?
        )
      ''');
      args.add(DatabaseService.hiddenTagId);
    }

    if (!includeDeleted) {
      conditions.add('q.is_deleted = 0');
    }

    if (cursorDate != null && cursorId != null) {
      conditions.add('(q.date, q.id) < (?, ?)');
      args.add(cursorDate);
      args.add(cursorId);
    }

    final whereClause =
        conditions.isNotEmpty ? 'WHERE ${conditions.join(' AND ')}' : '';
    final rawMaps = await db.rawQuery(
      'SELECT q.* FROM quotes q '
      '$whereClause '
      'ORDER BY q.date DESC, q.id DESC LIMIT ?',
      <Object?>[...args, limit + 1],
    );

    if (rawMaps.isEmpty) {
      return (
        quotes: const <Quote>[],
        rawRowCount: 0,
        nextCursorDate: null,
        nextCursorId: null,
        hasMore: false,
      );
    }

    final hasMore = rawMaps.length > limit;
    final maps = hasMore ? rawMaps.sublist(0, limit) : rawMaps;

    final lastRow = maps.last;
    final nextCursorDate = lastRow['date']?.toString() ?? '';
    final nextCursorId = lastRow['id']?.toString() ?? '';

    final quoteIds = maps.map((m) => m['id']).whereType<String>().toList();
    final tagsByQuoteId = <String, List<String>>{};
    final batch = db.batch();
    for (var i = 0; i < quoteIds.length; i += 900) {
      final end = (i + 900 < quoteIds.length) ? i + 900 : quoteIds.length;
      final batchIds = quoteIds.sublist(i, end);
      final placeholders = List.filled(batchIds.length, '?').join(',');
      batch.query(
        'quote_tags',
        columns: ['quote_id', 'tag_id'],
        where: 'quote_id IN ($placeholders)',
        whereArgs: batchIds,
      );
    }
    final allTagMaps = await batch.commit();
    for (final result in allTagMaps) {
      if (result is! List) continue;
      for (final item in result) {
        if (item is! Map) continue;
        final quoteId = item['quote_id'];
        final tagId = item['tag_id'];
        if (quoteId is! String || tagId is! String) continue;
        tagsByQuoteId.putIfAbsent(quoteId, () => []).add(tagId);
      }
    }

    final quotes = _parseQuoteRows(maps, tagsByQuoteId: tagsByQuoteId);
    return (
      quotes: quotes,
      rawRowCount: maps.length,
      nextCursorDate: nextCursorDate,
      nextCursorId: nextCursorId,
      hasMore: hasMore,
    );
  }

  /// 基于 `(date DESC, id DESC)` 复合游标分页读取笔记（供备份与局域网导出消除 `OFFSET` 偏移扫描）。
  ///
  /// 命中 Schema v25 的 `idx_quotes_date_id (date DESC, id DESC)` 复合索引，
  /// 并批量加载 `quote_tags` 避免 N+1 查询。
  Future<List<Quote>> getUserQuotesPageByCursor({
    String? cursorDate,
    String? cursorId,
    int limit = 50,
    bool excludeHiddenNotes = false,
    bool includeDeleted = true,
  }) async {
    final page = await getUserQuotesCursorPage(
      cursorDate: cursorDate,
      cursorId: cursorId,
      limit: limit,
      excludeHiddenNotes: excludeHiddenNotes,
      includeDeleted: includeDeleted,
    );
    return page.quotes;
  }

  /// 获取指定分类下未删除笔记的总数（用于同步冲突笔记计数等场景）
  ///
  /// 直接用 SQL 聚合计数，避免调用方把整张表的行捞回内存再 `.length`。
  @override
  Future<int> getNotesCountByCategory(String categoryId) async {
    if (kIsWeb) {
      return _memoryStore
          .where((quote) => quote.categoryId == categoryId && !quote.isDeleted)
          .length;
    }

    final db = await safeDatabase;
    final result = await db.rawQuery(
      'SELECT COUNT(*) as count FROM quotes '
      'WHERE category_id = ? AND (is_deleted = 0 OR is_deleted IS NULL)',
      [categoryId],
    );
    return _safeParseInt(result.firstOrNull?['count']);
  }

  DateTime? _parseEffectiveNoteUtcTime(String? lastModified, String? date) {
    final lm = lastModified?.trim();
    if (lm != null && lm.isNotEmpty) {
      final parsed = DateTime.tryParse(lm);
      if (parsed != null) {
        return parsed.toUtc();
      }
    }
    final fallback = date?.trim();
    if (fallback != null && fallback.isNotEmpty) {
      final parsed = DateTime.tryParse(fallback);
      if (parsed != null) {
        return parsed.toUtc();
      }
    }
    return null;
  }

  @override
  Future<({String? watermark, int noteCount})> getActiveNotesBasis() async {
    final db = await safeDatabase;
    final rows = await db.rawQuery(
      'SELECT last_modified, date FROM quotes '
      'WHERE (is_deleted IS NULL OR is_deleted = 0) AND deleted_at IS NULL',
    );
    DateTime? maxUtc;
    for (final row in rows) {
      final ts = _parseEffectiveNoteUtcTime(
        row['last_modified'] as String?,
        row['date'] as String?,
      );
      if (ts != null && (maxUtc == null || ts.isAfter(maxUtc))) {
        maxUtc = ts;
      }
    }
    return (watermark: maxUtc?.toIso8601String(), noteCount: rows.length);
  }

  @override
  Future<int> countActiveNotesUpToWatermark(String watermark) async {
    final trimmed = watermark.trim();
    if (trimmed.isEmpty) {
      return 0;
    }
    final counts = await countActiveNotesUpToWatermarks(<String>[trimmed]);
    return counts[trimmed] ?? 0;
  }

  @override
  Future<Map<String, int>> countActiveNotesUpToWatermarks(
    Iterable<String> watermarks,
  ) async {
    final parsedWatermarks = <String, DateTime>{};
    for (final raw in watermarks) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty || parsedWatermarks.containsKey(trimmed)) {
        continue;
      }
      final watermarkUtc = DateTime.tryParse(trimmed)?.toUtc();
      if (watermarkUtc != null) {
        parsedWatermarks[trimmed] = watermarkUtc;
      }
    }
    if (parsedWatermarks.isEmpty) {
      return const <String, int>{};
    }

    final db = await safeDatabase;
    final rows = await db.rawQuery(
      'SELECT last_modified, date FROM quotes '
      'WHERE (is_deleted IS NULL OR is_deleted = 0) AND deleted_at IS NULL',
    );
    final activeTimestamps = <DateTime>[];
    for (final row in rows) {
      final ts = _parseEffectiveNoteUtcTime(
        row['last_modified'] as String?,
        row['date'] as String?,
      );
      if (ts != null) {
        activeTimestamps.add(ts);
      }
    }

    final counts = <String, int>{};
    for (final entry in parsedWatermarks.entries) {
      var count = 0;
      final limitUtc = entry.value;
      for (final ts in activeTimestamps) {
        if (!ts.isAfter(limitUtc)) {
          count++;
        }
      }
      counts[entry.key] = count;
    }
    return counts;
  }

  /// 修复：更新查询性能统计
  void _updateQueryStats(String queryType, int timeMs) {
    _healthService.recordQueryStats(queryType, timeMs);
  }
}
