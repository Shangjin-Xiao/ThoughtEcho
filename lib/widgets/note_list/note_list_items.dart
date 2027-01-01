part of '../note_list_view.dart';

/// 列表底部"还有下一页"占位格的高度。空闲占位与加载动画共用，
/// 保证 `_isLoading` 翻转不会改变列表总高度。
/// 取值对齐 [AppLoadingView] 内部加载动画的最小尺寸（80），动画正好填满不溢出。
const double _loadMoreFooterHeight = 80.0;

/// 选择态底部浮栏为列表预留的滚动净空，避免末尾笔记在底部安全区为 0 时被遮挡。
const double _selectionBottomBarClearance = 96.0;

/// 卡片长按进入多选仅响应触控/手写笔，避免在桌面端与 [AppScrollBehavior] 的鼠标拖拽滚动抢占手势竞技场。
const Set<PointerDeviceKind> _touchLongPressDevices =
    QuoteItemWidget.touchLongPressDevices;

/// List building, search, and item rendering for NoteListViewState.
extension _NoteListItemsExtension on NoteListViewState {
  Widget _buildNoteListView(BuildContext context) {
    final searchError = context.select<NoteSearchController, String?>(
      (controller) => controller.searchError,
    );
    final theme = Theme.of(context);
    final shape = AppShapeTokens.of(context);
    final l10n = AppLocalizations.of(context);
    _firstOpenScrollPerfEnabled = context.select<SettingsService, bool>(
      (s) => s.appSettings.developerMode && s.enableFirstOpenScrollPerfMonitor,
    );
    final noteInsertAnimationType = context.select<SettingsService, String>(
      (s) => s.noteInsertAnimationType,
    );
    if (_firstOpenScrollPerfEnabled) {
      _noteListBuildCount++;
    }

    // 监听搜索控制器状态，如果搜索出错则重置本地加载状态
    if (searchError != null && _isLoading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _updateState(() {
            _isLoading = false;
          });
          context.read<NoteSearchController>().resetSearchState();
        }
      });
    }

    // 响应式设计：根据屏幕宽度调整布局
    final width = MediaQuery.sizeOf(context).width;
    final topPadding = MediaQuery.paddingOf(context).top;
    final isTablet = width > AppConstants.tabletMinWidth;
    final maxWidth = isTablet ? AppConstants.tabletMaxContentWidth : width;
    final horizontalPadding = isTablet ? 16.0 : 8.0;

    // 主体内容 - 底色由主题下发：手工色板用自己的纸色，material 保持原算法。
    final backgroundColor = AppSurfaceTokens.of(context).noteList;

    Widget mainContent = Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Column(
          children: [
            // 搜索框 - 现代圆角样式，筛选按钮内嵌到右侧
            // 使用 ValueListenableBuilder + AnimatedOpacity 保持布局树稳定，
            // 仅在进入/退出多选模式时局部过渡，不触碰列表重建
            ValueListenableBuilder<bool>(
              valueListenable: _selectionController.isSelectionModeListenable,
              builder: (context, isSelectionMode, child) => AnimatedOpacity(
                duration: const Duration(milliseconds: 250),
                curve: Curves.easeInOut,
                opacity: isSelectionMode ? 0.0 : 1.0,
                child: IgnorePointer(ignoring: isSelectionMode, child: child),
              ),
              child: Container(
                padding: EdgeInsets.fromLTRB(
                  horizontalPadding,
                  topPadding + 8.0,
                  horizontalPadding,
                  0,
                ),
                child: TextField(
                  controller: _searchController,
                  focusNode: _searchFocusNode,
                  onChanged: _onSearchChanged,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _searchFocusNode.unfocus(),
                  decoration: InputDecoration(
                    hintText: l10n.searchNotes,
                    isDense: true,
                    filled: true,
                    fillColor: AppSurfaceTokens.of(context).searchBox,
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // 筛选按钮
                        IconButton(
                          key: widget.filterButtonKey, // 功能引导 key
                          icon: const Icon(Icons.tune),
                          tooltip: l10n.filterAndSortTooltip,
                          onPressed: () {
                            final settings = context.read<SettingsService>();
                            showModalBottomSheet(
                              context: context,
                              isScrollControlled: true,
                              backgroundColor: Theme.of(context)
                                  .colorScheme
                                  .surfaceContainerLowest,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.vertical(
                                  top: Radius.circular(
                                    AppShapeTokens.of(context).dialogRadius,
                                  ),
                                ),
                              ),
                              builder: (context) => NoteFilterSortSheet(
                                allTags: _effectiveTags,
                                selectedTagIds: widget.selectedTagIds,
                                sortType: widget.sortType,
                                sortAscending: widget.sortAscending,
                                selectedWeathers: widget.selectedWeathers,
                                selectedDayPeriods: widget.selectedDayPeriods,
                                requireBiometricForHidden:
                                    settings.requireBiometricForHidden,
                                onApply: (
                                  tagIds,
                                  sortType,
                                  sortAscending,
                                  selectedWeathers,
                                  selectedDayPeriods,
                                ) {
                                  widget.onTagSelectionChanged(tagIds);
                                  widget.onSortChanged(
                                    sortType,
                                    sortAscending,
                                  );
                                  widget.onFilterChanged(
                                    selectedWeathers,
                                    selectedDayPeriods,
                                  );
                                },
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      vertical: 10,
                      horizontal: 12,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(shape.inputRadius),
                      borderSide: BorderSide(
                        color: Theme.of(context)
                            .colorScheme
                            .outline
                            .withValues(alpha: 0.28),
                        width: 1,
                      ),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(shape.inputRadius),
                      borderSide: BorderSide(
                        color: Theme.of(context)
                            .colorScheme
                            .outline
                            .withValues(alpha: 0.20),
                        width: 1,
                      ),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(shape.inputRadius),
                      borderSide: BorderSide(
                        color: Theme.of(context)
                            .colorScheme
                            .primary
                            .withValues(alpha: 0.65),
                        width: 1.5,
                      ),
                    ),
                  ),
                ),
              ),
            ),

            // 筛选条件展示区域
            _buildFilterDisplay(theme, horizontalPadding),

            // 笔记列表 - 搜索过渡动画 + 状态切换动画
            // AnimatedOpacity: 搜索时列表轻微变淡提示"更新中"，结果到达后淡入恢复
            // AnimatedSwitcher: 处理 loading/empty/no_results/results 之间的状态切换
            Expanded(
              child: RepaintBoundary(
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOut,
                    opacity: _isSearchUpdating ? 0.7 : 1.0,
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 200),
                      switchInCurve: Curves.easeOut,
                      switchOutCurve: Curves.easeIn,
                      // 双向交叉淡化：旧内容快速淡出、新内容淡入，
                      // 避免被硬切（opacity 直接归零）造成的生硬感。
                      // 注意：results→results 不再切换（key 固定），这里只处理
                      // loading / empty / no_results / results 之间的状态切换，
                      // 因此不会再出现两个 ListView 同时挂在同一个滚动控制器上。
                      transitionBuilder: (child, animation) =>
                          FadeTransition(opacity: animation, child: child),
                      child: _buildNoteList(theme, noteInsertAnimationType),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    mainContent = Stack(
      children: [
        mainContent,
        _buildSelectionTopOverlay(
          context: context,
          topPadding: topPadding,
          horizontalPadding: horizontalPadding,
          maxWidth: maxWidth,
        ),
        _buildSelectionBottomOverlay(
          context: context,
          horizontalPadding: horizontalPadding,
          maxWidth: maxWidth,
        ),
      ],
    );

    return ValueListenableBuilder<bool>(
      valueListenable: _selectionController.isSelectionModeListenable,
      builder: (context, isSelectionMode, child) => PopScope(
        canPop: !isSelectionMode,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && isSelectionMode) {
            _exitSelectionMode();
          }
        },
        child: child!,
      ),
      child: Container(color: backgroundColor, child: mainContent),
    );
  }

  Widget _buildNoteList(ThemeData theme, String noteInsertAnimationType) {
    final l10n = AppLocalizations.of(context);
    final hasEffectiveSearchQuery = _effectiveSearchQuery.isNotEmpty;
    // 结果列表使用固定 key：搜索词变化（含删字）时不再重建 ListView，
    // 而是原地更新数据源。重建会让新 ListView 挂到同一个 _scrollController
    // 上并以 offset=0 渲染若干帧，视口顶部露出的半截卡片（标签行）就会在
    // 搜索栏下方闪一下——这正是历次修复都没根治的闪烁来源。
    // 结果集切换的视觉反馈由外层 AnimatedOpacity（_isSearchUpdating）承担。
    const loadingKey = ValueKey('note_list_loading');
    const errorKey = ValueKey('note_list_error');
    const emptyKey = ValueKey('note_list_empty');
    const noResultsKey = ValueKey('note_list_no_results');
    const resultsKey = ValueKey('note_list_results');

    // 仅在服务初始化或首批笔记尚未返回时显示 loading。
    // 本地 SQLite 搜索通常 < 100 ms，不单独显示搜索加载动画；
    // 旧结果保持可见直到新结果到达，由 AnimatedSwitcher 淡入淡出切换。
    if (_waitingForServices || (_isLoading && _quotes.isEmpty)) {
      return AppLoadingView(key: loadingKey);
    }
    if (_quotes.isEmpty && _initialLoadErrorMessage != null) {
      return AppErrorView(
        key: errorKey,
        text: _initialLoadErrorMessage!,
        onRetry: _retryNoteListLoad,
      );
    }
    if (_quotes.isEmpty && !hasEffectiveSearchQuery) {
      return AppEmptyView(
        key: emptyKey,
        svgAsset: 'assets/empty/empty_state.svg',
        text: l10n.noteListEmptyTitle,
      );
    }
    if (_quotes.isEmpty && hasEffectiveSearchQuery) {
      return Center(
        key: noResultsKey,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 32),
              // 动画仅作装饰，读屏读下方的标题与说明即可。
              const AppEmptyAnimation(width: 180),
              const SizedBox(height: 16),
              Text(
                l10n.noteSearchEmptyTitle,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(
                l10n.noteSearchEmptySubtitle,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 32),
            ],
          ),
        ),
      );
    }

    // 优化：提前创建标签映射，避免在 item builder 中重复计算
    // 将整体复杂度从 O(L * T) 优化为 O(L + T)，其中构建映射为 O(L)，每次查找为 O(1)
    final tagMap = _obtainTagMap();

    String? favoriteGuideQuoteId;
    String? moreGuideQuoteId;
    String? foldGuideQuoteId;
    String? multiselectGuideQuoteId;
    final needFavoriteGuide =
        widget.favoriteButtonGuideKey != null && widget.onFavorite != null;
    final needMoreGuide = widget.moreButtonGuideKey != null;
    final needFoldGuide = widget.foldToggleGuideKey != null;
    final needMultiselectGuide =
        widget.multiselectGuideKey != null && _quotes.length >= 3;
    if (needFavoriteGuide ||
        needMoreGuide ||
        needFoldGuide ||
        needMultiselectGuide) {
      for (final q in _quotes) {
        final id = q.id;
        if (id == null) continue;
        if (needFavoriteGuide && favoriteGuideQuoteId == null) {
          favoriteGuideQuoteId = id;
        }
        if (needMoreGuide && moreGuideQuoteId == null) {
          moreGuideQuoteId = id;
        }
        if (needMultiselectGuide && multiselectGuideQuoteId == null) {
          multiselectGuideQuoteId = id;
        }
        if (needFoldGuide &&
            foldGuideQuoteId == null &&
            QuoteItemWidget.needsExpansionFor(q)) {
          foldGuideQuoteId = id;
        }
        if ((!needFavoriteGuide || favoriteGuideQuoteId != null) &&
            (!needMoreGuide || moreGuideQuoteId != null) &&
            (!needMultiselectGuide || multiselectGuideQuoteId != null) &&
            (!needFoldGuide || foldGuideQuoteId != null)) {
          break;
        }
      }
    }

    final rebuildToken = _NoteListRebuildToken(
      quotes: List<Quote>.of(_quotes),
      hasMore: _hasMore,
      tagMap: tagMap,
      selectedTagIds: List<String>.of(widget.selectedTagIds),
      positioningQuoteId: _positioningQuoteId,
      positioningItemKey: _positioningItemKey,
      firstOpenScrollPerfEnabled: _firstOpenScrollPerfEnabled,
      insertAnimationType: noteInsertAnimationType,
      exportCardRadius: AppShapeTokens.of(context).cardRadius,
      hasFavoriteCallback: widget.onFavorite != null,
      hasGenerateCardCallback: widget.onGenerateCard != null,
      hasLongPressFavoriteCallback: widget.onLongPressFavorite != null,
      favoriteButtonGuideKey: widget.favoriteButtonGuideKey,
      moreButtonGuideKey: widget.moreButtonGuideKey,
      foldToggleGuideKey: widget.foldToggleGuideKey,
      multiselectGuideKey: widget.multiselectGuideKey,
      favoriteGuideQuoteId: favoriteGuideQuoteId,
      moreGuideQuoteId: moreGuideQuoteId,
      foldGuideQuoteId: foldGuideQuoteId,
      multiselectGuideQuoteId: multiselectGuideQuoteId,
    );

    final childrenDelegate = _NoteListChildBuilderDelegate(
      (context, index) {
        if (index < _quotes.length) {
          final quote = _quotes[index];
          final quoteId = quote.id;
          if (quoteId == null) {
            logDebug('笔记缺少ID，跳过扩展状态管理', source: 'NoteListView');
            return const SizedBox.shrink();
          }

          return _obtainNoteListRow(
            quoteId: quoteId,
            quote: quote,
            index: index,
            tagMap: tagMap,
            noteInsertAnimationType: noteInsertAnimationType,
            positioningKey:
                quoteId == _positioningQuoteId ? _positioningItemKey : null,
            favoriteGuideKey: quoteId == favoriteGuideQuoteId
                ? widget.favoriteButtonGuideKey
                : null,
            moreGuideKey:
                quoteId == moreGuideQuoteId ? widget.moreButtonGuideKey : null,
            foldGuideKey:
                quoteId == foldGuideQuoteId ? widget.foldToggleGuideKey : null,
            multiselectGuideKey: quoteId == multiselectGuideQuoteId
                ? widget.multiselectGuideKey
                : null,
          );
        }
        // 底部加载指示器：仅在主动加载时显示动画，
        // 空闲态用透明占位确保 itemCount 正确以触发自动加载。
        //
        // 由 _loadMoreIndicator 驱动，切换只重建这一格，不牵动整列表；
        // 也保证加载结束后指示器一定会收起（不再依赖别处恰好有 setState）。
        //
        // 两种状态必须同高。此前空闲占位 48、加载态是 80 的 Lottie 外加
        // 上下各 16 的内边距（合计 112）——每翻转一次列表总高就跳 64 像素，
        // 正在底部附近滑动时就是肉眼可见的"列表抖一下/飞一下"。
        // 这一格永远处在"还有下一页"的过渡区，等高之后用户察觉不到差异。
        return ValueListenableBuilder<bool>(
          key: const ValueKey<String>('note-list-load-more-footer'),
          valueListenable: _loadMoreIndicator,
          builder: (context, loading, _) => SizedBox(
            height: _loadMoreFooterHeight,
            child: loading
                ? const RepaintBoundary(
                    child: AppLoadingView(
                      size: _loadMoreFooterHeight,
                      style: AppLoadingStyle.writingLines,
                    ),
                  )
                : null,
          ),
        );
      },
      rebuildToken: rebuildToken,
      findChildIndexCallback: (key) {
        if (key is ValueKey<String>) {
          return _rowIndexByKey[key.value];
        }
        return null;
      },
      childCount: _quotes.length + (_hasMore ? 1 : 0),
      // RepaintBoundary 与 AutomaticKeepAlive 已收拢至每行根级记忆化组件内部，
      // 委托出口直接返回同一根组件引用即可在 Element.updateChild 顶层原位短路。
      addAutomaticKeepAlives: false,
      addRepaintBoundaries: false,
      addSemanticIndexes: false,
    );
    _currentChildDelegate = childrenDelegate;

    return NotificationListener<ScrollNotification>(
      key: resultsKey,
      onNotification: (ScrollNotification notification) {
        if (_firstOpenScrollPerfEnabled && !_firstOpenScrollPerfCaptured) {
          if (notification is ScrollStartNotification &&
              notification.dragDetails != null) {
            _startFirstOpenScrollPerfCapture();
          } else if (_firstOpenScrollPerfRecording &&
              notification is ScrollUpdateNotification) {
            _firstOpenScrollUpdateMicros.add(
              DateTime.now().microsecondsSinceEpoch,
            );
          } else if (notification is ScrollEndNotification) {
            _stopFirstOpenScrollPerfCapture();
          }
        }

        if (notification is ScrollStartNotification &&
            notification.dragDetails != null) {
          // 手指按住但暂停移动时 isListScrolling 会因 32ms 无更新而回落，
          // 单独的拖拽信号让冷 Quill 恢复队列在整个手势期间保持静默。
          isListDragActive.value = true;
          _cancelScrollEndSettledWork();
          // 用户重新接管列表：放弃尚未执行的数据事件位置还原，避免回拉手感。
          _cancelPendingScrollRestore();
          if (_searchFocusNode.hasFocus) {
            _searchFocusNode.unfocus();
          }
          _startScrollSessionPerfCapture(notification.metrics);
        } else if (notification is ScrollUpdateNotification) {
          _recordScrollSessionUpdate(notification.metrics);
        } else if (notification is ScrollEndNotification) {
          isListDragActive.value = false;
          _scheduleScrollSessionPerfFinalize(notification.metrics);
        }

        // 预加载逻辑：热路径不做日志、不做分配
        if (notification is ScrollUpdateNotification) {
          // 标记列表正在滚动（含惯性阶段），阻止图片提前解码
          _scrollEndSettleGeneration++;
          _scrollEndSettleTimer?.cancel();
          isListScrolling.value = true;
          final metrics = notification.metrics;
          final threshold =
              metrics.maxScrollExtent * AppConstants.scrollPreloadThreshold;
          if (metrics.pixels > threshold &&
              metrics.maxScrollExtent > 0 &&
              !_isAutoScrolling &&
              !_isLoading &&
              _hasMore) {
            _loadMore();
          }
          _updatePlainKeepAliveWindow();
        }

        // 滚动完全停止（含惯性）：重置用户滚动状态 + 延迟检查
        if (notification is ScrollEndNotification) {
          // 重置用户滚动状态。
          _isUserScrolling = false;

          final metrics = notification.metrics;
          if (metrics.pixels >= metrics.maxScrollExtent - 100 &&
              !_isAutoScrolling &&
              _hasMore &&
              !_isLoading) {
            _loadMore();
          }

          _updatePlainKeepAliveWindow();
          _scheduleScrollEndSettledWork();
        }
        return false;
      },
      child: _wrapWithDesktopScrollbar(
        context,
        child: ListenableBuilder(
          listenable: Listenable.merge([
            _idleCacheExtentBoostNotifier,
            _selectionController.isSelectionModeListenable,
          ]),
          builder: (context, _) {
            final idleCacheExtentBoostPx = _idleCacheExtentBoostNotifier.value;
            final isSelectionMode = _selectionController.isSelectionMode;
            return ListView.custom(
              controller: _scrollController, // 添加滚动控制器
              // 必须显式给 padding。padding 为 null 时 BoxScrollView 会把
              // MediaQuery.padding 的主轴部分包成 SliverPadding "帮忙"避开系统栏——
              // 记录页没有 AppBar，状态栏高度不会被 Scaffold 消费，于是整条状态栏
              // 高度又被加在了列表顶部。搜索框上方已经自己让开了 topPadding，这里
              // 再让一次就是白送几十 dp 的空档：先前两次收紧首条卡片上边距
              // （6 → 4 → 2.67）动的只是那几个像素，看上去当然"没变化"。
              // 底部同理交回自己控制：Scaffold 有 bottomNavigationBar，body 的
              // padding.bottom 已被置零，这里取到的就是 0。
              // 负值仍然不可行——会命中 RenderSliverPadding 的
              // assert(padding.isNonNegative)，首条间距只能靠卡片自身的上边距收。
              padding: EdgeInsets.only(
                bottom: MediaQuery.paddingOf(context).bottom +
                    (isSelectionMode ? _selectionBottomBarClearance : 0.0),
              ),
              physics: const AlwaysScrollableScrollPhysics(),
              // 性能优化：惯性首帧移动距离远大于拖拽帧，需要更大缓存区预构建 item
              // 避免 drag→ballistic 过渡时集中构建新 item 导致卡顿。
              // 静止期还会在这个基础上一级一级往上撑，把下一屏卡片的挂载挪进空闲帧，
              // 见 `_growIdleCacheExtent`。
              scrollCacheExtent: ScrollCacheExtent.pixels(
                MediaQuery.sizeOf(context).height.clamp(400, 900).toDouble() +
                    idleCacheExtentBoostPx,
              ),
              semanticChildCount: _quotes.length + (_hasMore ? 1 : 0),
              childrenDelegate: childrenDelegate,
            );
          },
        ),
      ),
    );
  }

  Widget _wrapWithDesktopScrollbar(
    BuildContext context, {
    required Widget child,
  }) {
    return wrapWithDesktopScrollbar(
      context,
      controller: _scrollController,
      child: child,
    );
  }

  void _cancelScrollEndSettledWork() {
    _scrollEndSettleGeneration++;
    _scrollEndSettleTimer?.cancel();
    _scrollEndSettleTimer = null;
    isListScrolling.value = true;
  }

  void _scheduleScrollEndSettledWork() {
    final generation = ++_scrollEndSettleGeneration;
    _scrollEndSettleTimer?.cancel();
    _scrollEndSettleTimer = Timer(const Duration(milliseconds: 32), () {
      if (!mounted || generation != _scrollEndSettleGeneration) {
        return;
      }

      // 延迟放行图片解码和异常检测，避免与 ScrollEnd 帧的 loadMore 挤在同一帧。
      isListScrolling.value = false;
      // 停下来了：接着把还没暖过的卡片测量补上，让下一次滑动也吃到缓存。
      _scheduleIdleLayoutWarmup();
      // 拖拽期间不跟手势抢位置，挂起的还原留到这里补做。
      _reconcileScrollAnchor(null);
      _checkAndFixScrollExtentAnomaly();
    });
  }

  /// 标签映射表，按标签展示内容等价原则防御性复用实例，仅在标签展示内容真实变化时重建。
  Map<String, NoteTag> _obtainTagMap() {
    final tags = _effectiveTags;
    final cached = _tagMapCache;
    if (cached != null && _isSameTagListByDisplayContent(_tagMapSource, tags)) {
      return cached;
    }

    final map = <String, NoteTag>{};
    final resolvedSource = List<NoteTag>.generate(tags.length, (index) {
      final incoming = tags[index];
      final prev = cached?[incoming.id];
      final chosen = prev != null && prev.hasSameDisplayContentAs(incoming)
          ? prev
          : incoming;
      map[chosen.id] = chosen;
      return chosen;
    }, growable: false);

    if (cached != null && _isSameTagMapByIdentity(cached, map)) {
      _tagMapSource = List<NoteTag>.unmodifiable(resolvedSource);
      return cached;
    }

    _tagMapSource = List<NoteTag>.unmodifiable(resolvedSource);
    _tagMapCache = map;
    return map;
  }

  bool _isSameTagListByDisplayContent(List<NoteTag>? a, List<NoteTag> b) {
    if (a == null || a.length != b.length) return false;
    for (var i = 0; i < b.length; i++) {
      if (!a[i].hasSameDisplayContentAs(b[i])) return false;
    }
    return true;
  }

  static bool _isSameTagMapByIdentity(
    Map<String, NoteTag> a,
    Map<String, NoteTag> b,
  ) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!identical(entry.value, b[entry.key])) return false;
    }
    return true;
  }

  /// 获取或构建列表行的完整根级组件（涵盖行键、AutomaticKeepAlive、RepaintBoundary、
  /// 性能探针、常驻动效层、保活包装、局部多选监听与展开态监听）。
  ///
  /// 当该行对应的笔记实例与行级入参未发生实质变化时，直接返回同一根组件引用，
  /// 使 Flutter 框架在 `Element.updateChild` 顶层立即短路。
  Widget _obtainNoteListRow({
    required String quoteId,
    required Quote quote,
    required int index,
    required Map<String, NoteTag> tagMap,
    required String noteInsertAnimationType,
    required GlobalKey? positioningKey,
    required GlobalKey? favoriteGuideKey,
    required GlobalKey? moreGuideKey,
    required GlobalKey? foldGuideKey,
    required GlobalKey? multiselectGuideKey,
  }) {
    final isFirstItem = index == 0;
    final hasGenerateCard = widget.onGenerateCard != null;
    final hasFavorite = widget.onFavorite != null;
    final hasLongPressFavorite = widget.onLongPressFavorite != null;
    final perfEnabled = _firstOpenScrollPerfEnabled;

    final cached = _noteListRowMemos[quoteId];
    if (cached != null &&
        cached.matches(
          quote: quote,
          isFirstItem: isFirstItem,
          tagMap: tagMap,
          selectedTagIds: widget.selectedTagIds,
          positioningKey: positioningKey,
          firstOpenScrollPerfEnabled: perfEnabled,
          insertAnimationType: noteInsertAnimationType,
          hasGenerateCard: hasGenerateCard,
          hasFavorite: hasFavorite,
          hasLongPressFavorite: hasLongPressFavorite,
          favoriteGuideKey: favoriteGuideKey,
          moreGuideKey: moreGuideKey,
          foldGuideKey: foldGuideKey,
          multiselectGuideKey: multiselectGuideKey,
        )) {
      _noteListRowMemoHits++;
      _quoteItemMemoHits++;
      return cached.widget;
    }

    _noteListRowMemoMisses++;
    final selectedTagIdsSnapshot = List<String>.of(widget.selectedTagIds);

    final rowRoot = _traceNoteListItemBuild(
      index: index,
      quote: quote,
      builder: () {
        final itemKey =
            positioningKey ?? ValueKey<String>('note-list-row-$quoteId');
        final expansionNotifier = _obtainExpansionNotifier(quoteId);
        _expandedItems.putIfAbsent(quoteId, () => expansionNotifier.value);
        final motionNotifier = _obtainMotionNotifier(quoteId);
        final isRichKeepAlive = NoteListView.shouldKeepAliveQuoteItem(quote);

        Widget itemWidget = _NoteRowSelectionScope(
          quoteId: quoteId,
          controller: _selectionController,
          builder: (context, selectionMode, isSelected, cardSubtreeKey) {
            debugOnSelectionRowBuild?.call(quoteId);
            final card = ValueListenableBuilder<bool>(
              key: cardSubtreeKey,
              valueListenable: expansionNotifier,
              builder: (context, isExpanded, child) => _obtainQuoteItem(
                quoteId: quoteId,
                quote: quote,
                index: index,
                tagMap: tagMap,
                isExpanded: isExpanded,
                isSelected: isSelected,
                selectionMode: selectionMode,
                expansionNotifier: expansionNotifier,
                favoriteGuideKey: favoriteGuideKey,
                moreGuideKey: moreGuideKey,
                foldGuideKey: foldGuideKey,
              ),
            );

            // 非多选常态下不挂载外层 Semantics 与单子项 Stack，
            // 通过行级独占 GlobalKey 在切换多选模式时原位复用卡片子树与内部 State。
            if (!selectionMode) {
              return GestureDetector(
                key: multiselectGuideKey,
                behavior: HitTestBehavior.translucent,
                excludeFromSemantics: true,
                supportedDevices: _touchLongPressDevices,
                onLongPress: () => _enterSelectionMode(quoteId),
                child: card,
              );
            }

            final l10n = AppLocalizations.of(context);
            return Semantics(
              selected: isSelected,
              value: isSelected
                  ? l10n.selectionCardSelectedSemantic
                  : l10n.selectionCardUnselectedSemantic,
              child: Stack(
                children: [
                  card,
                  Positioned.fill(
                    child: Padding(
                      padding: EdgeInsets.only(
                        left: 12,
                        right: 12,
                        top: isFirstItem
                            ? QuoteItemWidget.firstItemTopMargin
                            : QuoteItemWidget.defaultCardMarginVertical,
                        bottom: QuoteItemWidget.defaultCardMarginVertical,
                      ),
                      child: Material(
                        type: MaterialType.transparency,
                        child: InkWell(
                          onTap: () => _toggleSelection(quoteId),
                          borderRadius: BorderRadius.circular(
                            AppShapeTokens.of(context).cardRadius,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );

        itemWidget = _NoteListItemKeepAlive(
          quoteId: quoteId,
          isRichTier: isRichKeepAlive,
          expansionListenable: expansionNotifier,
          windowListenable: _plainKeepAliveWindowNotifier,
          resolveIndex: () => _rowIndexByKey['note-list-row-$quoteId'] ?? index,
          onKeepAliveChanged: (id, owner, keptAlive) {
            if (keptAlive) {
              _activeKeepAliveQuoteOwners[id] = owner;
            } else if (identical(_activeKeepAliveQuoteOwners[id], owner)) {
              _activeKeepAliveQuoteOwners.remove(id);
            }
          },
          child: itemWidget,
        );

        // 动效层常驻：入场与删除折叠由按条目隔离的局部 ValueNotifier 驱动，
        // 动画起止不改变组件树形状，也不触发整表重建。
        itemWidget = ValueListenableBuilder<_NoteItemMotionState>(
          valueListenable: motionNotifier,
          child: itemWidget,
          builder: (context, motionState, child) => NoteItemMotion(
            key: ValueKey('note_item_motion_$quoteId'),
            insertVersion: motionState.insertVersion,
            insertAnimationType: noteInsertAnimationType,
            animateInsertLayout: motionState.animateInsertLayout,
            isDeleting: motionState.isDeleting,
            onInsertCompleted: (version) =>
                _handleInsertAnimationCompleted(quoteId, version),
            onDeleteCompleted: () =>
                _finishNoteDelete(_pendingDeleteQuotes[quoteId] ?? quote),
            child: child!,
          ),
        );

        return KeyedSubtree(
          key: itemKey,
          child: AutomaticKeepAlive(
            child: RepaintBoundary(
              child: _wrapNoteListItemPerfProbe(
                quote: quote,
                index: index,
                child: itemWidget,
              ),
            ),
          ),
        );
      },
    );

    _noteListRowMemos[quoteId] = _NoteListRowMemo(
      widget: rowRoot,
      quote: quote,
      isFirstItem: isFirstItem,
      tagMap: tagMap,
      selectedTagIds: selectedTagIdsSnapshot,
      positioningKey: positioningKey,
      firstOpenScrollPerfEnabled: perfEnabled,
      insertAnimationType: noteInsertAnimationType,
      hasGenerateCard: hasGenerateCard,
      hasFavorite: hasFavorite,
      hasLongPressFavorite: hasLongPressFavorite,
      favoriteGuideKey: favoriteGuideKey,
      moreGuideKey: moreGuideKey,
      foldGuideKey: foldGuideKey,
      multiselectGuideKey: multiselectGuideKey,
    );
    return rowRoot;
  }

  /// 取这条笔记的卡片 widget，输入没变就返回**上一次那个实例**。
  ///
  /// 这是整列表重建的主要解药。`Element.updateChild` 里有一条短路：
  ///
  /// ```dart
  /// if (hasSameSuperclass && child.widget == newWidget) { ... }  // framework.dart
  /// ```
  ///
  /// 新旧 widget 是同一个实例时，整棵子树连 build 都不进 —— 也就顺带跳过了
  /// [QuoteItemWidget] 里那两层 `LayoutBuilder`、折叠判定的 `TextPainter` 和
  /// `CollapsedRichTextMetrics.plan()`。而这些正是"一次 setState 重建上百张卡片"
  /// 的全部成本：实测 `built=140` 的那一帧 `worstBuild=89.8ms`。
  ///
  /// 记忆化**不会**让卡片错过 Inherited 依赖的更新：主题、语言、
  /// `context.select` 的那几项设置都由框架直接把依赖它们的 Element 标脏，
  /// 和父级传下来的是不是同一个 widget 无关。这里挡掉的只有"入参没变"那种重建，
  /// 而入参正是下面这张键覆盖的东西。
  ///
  /// 回调不进键：它们在**调用时**才去读 `widget.onEdit` 一类的最新值，所以父组件
  /// 换一批回调下来也不需要让缓存失效。只有可空的那几个要记住"当时是不是 null"，
  /// 因为它决定按钮画不画。
  Widget _obtainQuoteItem({
    required String quoteId,
    required Quote quote,
    required int index,
    required Map<String, NoteTag> tagMap,
    required bool isExpanded,
    required bool isSelected,
    required bool selectionMode,
    required ValueNotifier<bool> expansionNotifier,
    required GlobalKey? favoriteGuideKey,
    required GlobalKey? moreGuideKey,
    required GlobalKey? foldGuideKey,
  }) {
    final isFirstItem = index == 0;
    final cached = _quoteItemMemos[quoteId];
    if (cached != null &&
        cached.matches(
          quote: quote,
          isFirstItem: isFirstItem,
          tagMap: tagMap,
          selectedTagIds: widget.selectedTagIds,
          isExpanded: isExpanded,
          isSelected: isSelected,
          selectionMode: selectionMode,
          hasGenerateCard: widget.onGenerateCard != null,
          hasFavorite: widget.onFavorite != null,
          hasLongPressFavorite: widget.onLongPressFavorite != null,
          favoriteGuideKey: favoriteGuideKey,
          moreGuideKey: moreGuideKey,
          foldGuideKey: foldGuideKey,
        )) {
      _quoteItemMemoHits++;
      return cached.widget;
    }

    _quoteItemMemoMisses++;
    final selectedTagIdsSnapshot = List<String>.of(widget.selectedTagIds);
    final built = QuoteItemWidget(
      quote: quote,
      tagMap: tagMap,
      selectedTagIds: selectedTagIdsSnapshot,
      isExpanded: isExpanded,
      isSelected: isSelected,
      selectionMode: selectionMode,
      // 首条与搜索框之间只隔这一层卡片上边距。
      topMarginOverride:
          isFirstItem ? QuoteItemWidget.firstItemTopMargin : null,
      onToggleExpanded: (expanded) {
        if (expansionNotifier.value != expanded) {
          expansionNotifier.value = expanded;
        }
        _expandedItems[quoteId] = expanded;

        final bool requiresAlignment = QuoteItemWidget.needsExpansionFor(quote);

        if (expanded) {
          _collapseAlignFallbackTimers.remove(quoteId)?.cancel();
        } else if (requiresAlignment) {
          _scheduleCollapseAlignment(quoteId, index);
        }
      },
      onCollapseCompleted: () => _triggerCollapseAlignment(quoteId, index),
      onEdit: () => widget.onEdit(quote),
      // 折叠动画播完后才真正删除：时序由 [NoteItemMotion] 的完成
      // 回调驱动，不再用挂钟定时器猜动画什么时候结束。
      onDelete: () => _beginNoteDelete(quote),
      onAskAI: () => widget.onAskAI(quote),
      onGenerateCard: widget.onGenerateCard != null
          ? () => widget.onGenerateCard!(quote)
          : null,
      onExportPdf: () => unawaited(_exportSingleNoteToPdf(quote)),
      onEnterSelectionMode: () => _enterSelectionMode(quote.id),
      onFavorite:
          widget.onFavorite != null ? () => widget.onFavorite!(quote) : null,
      onLongPressFavorite: widget.onLongPressFavorite != null
          ? () => widget.onLongPressFavorite!(quote)
          : null,
      favoriteButtonGuideKey: favoriteGuideKey,
      moreButtonGuideKey: moreGuideKey,
      foldToggleGuideKey: foldGuideKey,
    );

    _quoteItemMemos[quoteId] = _QuoteItemMemo(
      widget: built,
      quote: quote,
      isFirstItem: isFirstItem,
      tagMap: tagMap,
      selectedTagIds: selectedTagIdsSnapshot,
      isExpanded: isExpanded,
      isSelected: isSelected,
      selectionMode: selectionMode,
      hasGenerateCard: widget.onGenerateCard != null,
      hasFavorite: widget.onFavorite != null,
      hasLongPressFavorite: widget.onLongPressFavorite != null,
      favoriteGuideKey: favoriteGuideKey,
      moreGuideKey: moreGuideKey,
      foldGuideKey: foldGuideKey,
    );
    return built;
  }

  /// 登记收起对齐的超时兜底：优先等待 [QuoteItemWidget.onCollapseCompleted] 在
  /// 170ms 尺寸补间结束时即刻触发对齐，超时后自动补齐并避免重复执行。
  void _scheduleCollapseAlignment(String quoteId, int fallbackIndex) {
    _collapseAlignFallbackTimers.remove(quoteId)?.cancel();
    final fallbackDuration = QuoteItemWidget.expandCollapseDuration +
        const Duration(milliseconds: 80);
    _collapseAlignFallbackTimers[quoteId] = Timer(
      fallbackDuration,
      () => _triggerCollapseAlignment(quoteId, fallbackIndex),
    );
  }

  void _triggerCollapseAlignment(String quoteId, int fallbackIndex) {
    final pendingTimer = _collapseAlignFallbackTimers.remove(quoteId);
    if (pendingTimer == null) {
      return;
    }
    pendingTimer.cancel();
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final dynamicIndex = _quotes.indexWhere((q) => q.id == quoteId);
      final targetIndex = dynamicIndex != -1 ? dynamicIndex : fallbackIndex;
      unawaited(
        _positionAndAlignQuote(quoteId, targetIndex, forceAlignToTop: false),
      );
    });
  }

  void _updatePlainKeepAliveWindow({bool force = false}) {
    if (!mounted) return;
    if (_quotes.length <=
        NoteListViewState.plainKeepAliveWindowRadius * 2 + 1) {
      if (!_plainKeepAliveWindowNotifier.value.isKeepAll) {
        _plainKeepAliveWindowNotifier.value = _PlainKeepAliveWindow.keepAll;
      }
      return;
    }

    final centerIndex = _estimatedScrollCenterIndex();
    final current = _plainKeepAliveWindowNotifier.value;
    if (force ||
        current.isKeepAll ||
        (centerIndex - current.centerIndex).abs() >=
            NoteListViewState.plainKeepAliveWindowStep) {
      _plainKeepAliveWindowNotifier.value = _PlainKeepAliveWindow(
        isKeepAll: false,
        centerIndex: centerIndex,
      );
    }
  }

  int _estimatedScrollCenterIndex() {
    if (_quotes.isEmpty || !_scrollController.hasClients) {
      return 0;
    }

    final position = _safeScrollPosition;
    if (position == null) {
      return 0;
    }
    if (!position.hasContentDimensions) {
      return 0;
    }
    final maxExtent = position.maxScrollExtent;
    if (maxExtent <= 0) {
      return 0;
    }

    final viewportCenter = (position.pixels + position.viewportDimension / 2)
        .clamp(0.0, maxExtent);
    final fraction = (viewportCenter / maxExtent).clamp(0.0, 1.0);
    return (fraction * (_quotes.length - 1)).round();
  }

  Widget _traceNoteListItemBuild({
    required int index,
    required Quote quote,
    required Widget Function() builder,
  }) {
    _recordNoteListItemBuild(index: index, quote: quote);
    if (!_firstOpenScrollPerfEnabled || !kDebugMode) {
      return builder();
    }

    developer.Timeline.startSync(
      'ThoughtEcho.NoteListView.itemBuilder',
      arguments: <String, Object>{
        'index': index,
        'quoteId': quote.id ?? 'null',
        'kind': _noteListPerfKindFor(quote),
        if (_scrollSessionId != null) 'session': _scrollSessionId!,
      },
    );
    try {
      return builder();
    } finally {
      developer.Timeline.finishSync();
    }
  }

  void _recordNoteListItemBuild({required int index, required Quote quote}) {
    if (!_scrollSessionPerfRecording) {
      return;
    }

    _scrollSessionItemBuildCount++;
    if (index < _scrollSessionMinBuiltIndex) {
      _scrollSessionMinBuiltIndex = index;
    }
    if (index > _scrollSessionMaxBuiltIndex) {
      _scrollSessionMaxBuiltIndex = index;
    }

    final kind = _noteListPerfKindFor(quote);
    if (kind == 'plain') {
      _scrollSessionBuiltPlain++;
    } else if (kind == 'rich') {
      _scrollSessionBuiltRich++;
    } else {
      _scrollSessionBuiltMedia++;
    }
  }

  Widget _wrapNoteListItemPerfProbe({
    required Quote quote,
    required int index,
    required Widget child,
  }) {
    if (!_firstOpenScrollPerfEnabled) {
      return child;
    }

    return _NoteListItemPerfProbe(
      index: index,
      quoteId: quote.id ?? 'null',
      kind: _noteListPerfKindFor(quote),
      sessionId: _scrollSessionId,
      onLayout: _recordNoteListItemLayout,
      onMount: _recordNoteListItemMount,
      child: child,
    );
  }

  /// 性能日志里给条目分类用的标签。
  ///
  /// 走 [DeltaMediaCache]，不再自己 `contains`：这个方法每次条目构建要被调两次
  /// （记账一次、探针一次），全量扫描整份 delta 的话**监控本身**就会把它想测的
  /// 帧撑大，测出来的绝对值全部偏高。
  ///
  /// 只问一次 `of`：`hasMediaOf` 会顺手填好摘要缓存，但在这里先问 bool 再问摘要
  /// 是白跑一趟——分类本来就要用到三个计数。
  String _noteListPerfKindFor(Quote quote) {
    final deltaContent = quote.deltaContent;
    if (deltaContent == null || quote.editSource != 'fullscreen') {
      return 'plain';
    }
    final media = DeltaMediaCache.of(deltaContent);
    if (media.imageCount > 0) {
      return 'rich-image';
    }
    if (media.videoCount > 0) {
      return 'rich-video';
    }
    if (media.audioCount > 0) {
      return 'rich-audio';
    }
    return 'rich';
  }

  // 优化：搜索内容变化回调，添加防抖机制
  void _onSearchChanged(String value) {
    // 取消之前的防抖定时器
    _searchDebounceTimer?.cancel();

    // 性能优化：搜索时不设置 _isLoading，避免无视觉变化的 setState 引起 jank。
    // 旧结果保持可见，新结果到达后由 AnimatedOpacity 平滑淡入。
    // 仅在清空搜索时重置 loading 标志（防止之前残留状态卡住）。
    if (value.isEmpty && _isLoading) {
      _updateState(() {
        _isLoading = false;
      });
      logDebug('搜索内容被清空，重置加载状态');
    }

    // 对于清空操作，立即执行
    if (value.isEmpty) {
      _performSearch(value);
      return;
    }

    // 优化：只有当搜索内容长度>=2时才使用防抖延迟
    if (value.length >= AppConstants.minSearchLength) {
      _searchDebounceTimer = Timer(AppConstants.searchDebounceDelay, () {
        if (mounted) {
          _performSearch(value);
        }
      });
    } else {
      // 长度小于2时直接执行，不触发实际搜索
      _performSearch(value);
    }
  }

  /// 设置搜索过渡动画状态。
  /// - updating=true：延迟 120ms 再变淡，避免快速搜索（< 120ms 就返回结果）引起闪烁。
  /// - updating=false：立即取消延迟定时器并恢复透明度。
  /// - 内置 800ms 安全定时器，防止 stream 回调丢失导致列表卡在变淡状态。
  void _setSearchUpdating(bool updating) {
    if (!mounted) return;
    _searchUpdatingTimer?.cancel();
    if (!updating) {
      // 立即取消延迟定时器，结果已回来就不需要变淡了
      _searchDimTimer?.cancel();
      if (_isSearchUpdating) {
        _updateState(() {
          _isSearchUpdating = false;
        });
      }
      return;
    }
    // updating=true：延迟 120ms 再变淡
    _searchDimTimer?.cancel();
    _searchDimTimer = Timer(const Duration(milliseconds: 120), () {
      if (!mounted) return;
      if (!_isSearchUpdating) {
        _updateState(() {
          _isSearchUpdating = true;
        });
      }
      // 800ms 安全定时器，防止卡在变淡状态
      _searchUpdatingTimer = Timer(const Duration(milliseconds: 800), () {
        if (mounted && _isSearchUpdating) {
          _updateState(() {
            _isSearchUpdating = false;
          });
        }
      });
    });
  }

  /// 优化：执行搜索的统一方法
  void _performSearch(String value) {
    if (!mounted) return;

    logDebug('执行搜索: "$value"', source: 'NoteListView');

    // 绑定当前搜索版本（超时 SnackBar 用）
    _searchTimeoutVersion++;
    final capturedVersion = _searchTimeoutVersion;

    // 仅在有效搜索（长度达到阈值）时才显示“更新中”过渡，
    // 避免快速删字（2→1→0）触发重复变淡闪烁。
    final shouldShowSearchUpdating =
        value.length >= AppConstants.minSearchLength;
    _setSearchUpdating(shouldShowSearchUpdating);

    // 如果是非空搜索且长度>=2，通知搜索控制器开始搜索
    if (value.isNotEmpty && value.length >= AppConstants.minSearchLength) {
      AptabaseHelper.trackEvent('feature_used', {'action': 'search_performed'});
      try {
        final searchController = Provider.of<NoteSearchController>(
          context,
          listen: false,
        );
        searchController.setSearchState(true);
      } catch (e) {
        logDebug('设置搜索状态失败: $e');
      }
    }

    // 直接调用父组件的搜索回调
    widget.onSearchChanged(value);

    // 超时保护：绑定版本号，过期的超时不弹提示
    if (value.isNotEmpty && value.length >= AppConstants.minSearchLength) {
      Timer(AppConstants.searchTimeout, () {
        // 版本号不匹配说明用户已开始搜索其他内容，不弹过期的超时提示
        if (capturedVersion != _searchTimeoutVersion) return;
        if (mounted && _isLoading) {
          _updateState(() {
            _isLoading = false;
          });
          _setSearchUpdating(false);
          try {
            final searchController = Provider.of<NoteSearchController>(
              context,
              listen: false,
            );
            searchController.resetSearchState();
          } catch (e) {
            logDebug('重置搜索状态失败: $e');
          }
          logDebug('搜索超时，已重置加载状态');

          // 弹超时提示（版本号匹配才弹）
          if (mounted) {
            final l10n = AppLocalizations.of(context);
            final semantic = AppSemanticColors.of(context);
            AppSnackBar.show(
              context,
              l10n.noteSearchTimeoutMessage,
              duration: AppConstants.snackBarDurationImportant,
              backgroundColor: semantic.warningContainer,
              foregroundColor: semantic.onWarningContainer,
              action: SnackBarAction(
                label: l10n.retry,
                textColor: semantic.onWarningContainer,
                onPressed: () => _performSearch(value),
              ),
            );
          }
        }
      });
    }
  }

  void _showLoadingDialog(String message) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            children: [
              const CircularProgressIndicator(),
              const SizedBox(width: 16),
              Expanded(child: Text(message)),
            ],
          ),
        ),
      ),
    );
  }
}

@immutable
class _NoteItemMotionState {
  const _NoteItemMotionState({
    this.insertVersion,
    this.animateInsertLayout = false,
    this.isDeleting = false,
  });

  static const _NoteItemMotionState idle = _NoteItemMotionState();

  final int? insertVersion;
  final bool animateInsertLayout;
  final bool isDeleting;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _NoteItemMotionState &&
          other.insertVersion == insertVersion &&
          other.animateInsertLayout == animateInsertLayout &&
          other.isDeleting == isDeleting;

  @override
  int get hashCode =>
      Object.hash(insertVersion, animateInsertLayout, isDeleting);
}

@immutable
class _PlainKeepAliveWindow {
  const _PlainKeepAliveWindow({
    required this.isKeepAll,
    required this.centerIndex,
  });

  static const _PlainKeepAliveWindow keepAll = _PlainKeepAliveWindow(
    isKeepAll: true,
    centerIndex: 0,
  );

  final bool isKeepAll;
  final int centerIndex;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _PlainKeepAliveWindow &&
          other.isKeepAll == isKeepAll &&
          other.centerIndex == centerIndex;

  @override
  int get hashCode => Object.hash(isKeepAll, centerIndex);
}

/// 局部多选状态监听作用域：仅在「多选模式开关」或「本行选中态」实际翻转时
/// 重建本行子树，避免多选模式下点选单卡唤醒全部已挂载及保活行。
class _NoteRowSelectionScope extends StatefulWidget {
  const _NoteRowSelectionScope({
    required this.quoteId,
    required this.controller,
    required this.builder,
  });

  final String quoteId;
  final NoteSelectionController controller;
  final Widget Function(
    BuildContext context,
    bool selectionMode,
    bool isSelected,
    GlobalKey cardSubtreeKey,
  ) builder;

  @override
  State<_NoteRowSelectionScope> createState() => _NoteRowSelectionScopeState();
}

class _NoteRowSelectionScopeState extends State<_NoteRowSelectionScope> {
  /// 行级独占 GlobalKey，用于在进出多选模式时原位重挂卡片子树，避免重建与丢失状态。
  final GlobalKey _cardSubtreeKey = GlobalKey();
  late bool _selectionMode;
  late bool _isSelected;

  @override
  void initState() {
    super.initState();
    _syncCurrentState();
    _attachListeners();
  }

  @override
  void didUpdateWidget(covariant _NoteRowSelectionScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller) ||
        oldWidget.quoteId != widget.quoteId) {
      _detachListeners(oldWidget.controller, oldWidget.quoteId);
      _syncCurrentState();
      _attachListeners();
    }
  }

  void _syncCurrentState() {
    _selectionMode = widget.controller.isSelectionMode;
    _isSelected =
        _selectionMode && widget.controller.isSelected(widget.quoteId);
  }

  void _attachListeners() {
    widget.controller.isSelectionModeListenable.addListener(
      _handleSelectionChanged,
    );
    widget.controller.addItemSelectionListener(
      widget.quoteId,
      _handleSelectionChanged,
    );
  }

  void _detachListeners(NoteSelectionController controller, String quoteId) {
    controller.isSelectionModeListenable.removeListener(
      _handleSelectionChanged,
    );
    controller.removeItemSelectionListener(quoteId, _handleSelectionChanged);
  }

  void _handleSelectionChanged() {
    if (!mounted) return;
    final nextMode = widget.controller.isSelectionMode;
    final nextSelected =
        nextMode && widget.controller.isSelected(widget.quoteId);
    if (nextMode == _selectionMode && nextSelected == _isSelected) {
      return;
    }
    setState(() {
      _selectionMode = nextMode;
      _isSelected = nextSelected;
    });
  }

  @override
  void dispose() {
    _detachListeners(widget.controller, widget.quoteId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return widget.builder(
      context,
      _selectionMode,
      _isSelected,
      _cardSubtreeKey,
    );
  }
}

class _NoteListItemKeepAlive extends StatefulWidget {
  const _NoteListItemKeepAlive({
    required this.quoteId,
    required this.isRichTier,
    required this.expansionListenable,
    required this.windowListenable,
    required this.resolveIndex,
    required this.onKeepAliveChanged,
    required this.child,
  });

  final String quoteId;
  final bool isRichTier;
  final ValueListenable<bool> expansionListenable;
  final ValueListenable<_PlainKeepAliveWindow> windowListenable;
  final int Function() resolveIndex;
  final void Function(String quoteId, Object owner, bool keptAlive)
      onKeepAliveChanged;
  final Widget child;

  @override
  State<_NoteListItemKeepAlive> createState() => _NoteListItemKeepAliveState();
}

class _NoteListItemKeepAliveState extends State<_NoteListItemKeepAlive>
    with AutomaticKeepAliveClientMixin<_NoteListItemKeepAlive> {
  late bool _keepAlive;

  @override
  bool get wantKeepAlive => _keepAlive;

  @override
  void initState() {
    _keepAlive = _computeKeepAlive(currentlyKeptAlive: false);
    super.initState();
    widget.onKeepAliveChanged(widget.quoteId, this, _keepAlive);
    widget.windowListenable.addListener(_handleKeepAliveInputsChanged);
    widget.expansionListenable.addListener(_handleKeepAliveInputsChanged);
  }

  @override
  void didUpdateWidget(covariant _NoteListItemKeepAlive oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.windowListenable, widget.windowListenable)) {
      oldWidget.windowListenable.removeListener(_handleKeepAliveInputsChanged);
      widget.windowListenable.addListener(_handleKeepAliveInputsChanged);
    }
    if (!identical(oldWidget.expansionListenable, widget.expansionListenable)) {
      oldWidget.expansionListenable.removeListener(
        _handleKeepAliveInputsChanged,
      );
      widget.expansionListenable.addListener(_handleKeepAliveInputsChanged);
    }
    final quoteIdChanged = oldWidget.quoteId != widget.quoteId;
    if (quoteIdChanged) {
      oldWidget.onKeepAliveChanged(oldWidget.quoteId, this, false);
    }
    final nextKeepAlive = _computeKeepAlive(
      currentlyKeptAlive: quoteIdChanged ? false : _keepAlive,
    );
    if (nextKeepAlive != _keepAlive) {
      _keepAlive = nextKeepAlive;
      widget.onKeepAliveChanged(widget.quoteId, this, _keepAlive);
      updateKeepAlive();
    } else if (quoteIdChanged) {
      widget.onKeepAliveChanged(widget.quoteId, this, _keepAlive);
    }
  }

  bool _computeKeepAlive({required bool currentlyKeptAlive}) {
    final window = widget.windowListenable.value;
    return NoteListView.computeKeepAliveForItem(
      isExpanded: widget.expansionListenable.value,
      isRichTier: widget.isRichTier,
      isKeepAll: window.isKeepAll,
      itemIndex: widget.resolveIndex(),
      centerIndex: window.centerIndex,
      currentlyKeptAlive: currentlyKeptAlive,
    );
  }

  void _handleKeepAliveInputsChanged() {
    if (!mounted) return;
    final nextKeepAlive = _computeKeepAlive(currentlyKeptAlive: _keepAlive);
    if (nextKeepAlive != _keepAlive) {
      _keepAlive = nextKeepAlive;
      widget.onKeepAliveChanged(widget.quoteId, this, _keepAlive);
      updateKeepAlive();
    }
  }

  @override
  void dispose() {
    widget.windowListenable.removeListener(_handleKeepAliveInputsChanged);
    widget.expansionListenable.removeListener(_handleKeepAliveInputsChanged);
    widget.onKeepAliveChanged(widget.quoteId, this, false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

class _NoteListItemPerfProbe extends SingleChildRenderObjectWidget {
  const _NoteListItemPerfProbe({
    required this.index,
    required this.quoteId,
    required this.kind,
    required this.sessionId,
    required this.onLayout,
    required this.onMount,
    required super.child,
  });

  final int index;
  final String quoteId;
  final String kind;
  final String? sessionId;
  final _NoteListItemLayoutCallback onLayout;
  final _NoteListItemMountCallback onMount;

  @override
  SingleChildRenderObjectElement createElement() =>
      _NoteListItemPerfProbeElement(this);

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _NoteListItemPerfProbeRenderObject(
      index: index,
      quoteId: quoteId,
      kind: kind,
      sessionId: sessionId,
      onLayout: onLayout,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _NoteListItemPerfProbeRenderObject renderObject,
  ) {
    renderObject
      ..index = index
      ..quoteId = quoteId
      ..kind = kind
      ..sessionId = sessionId
      ..onLayout = onLayout;
  }
}

/// 计量「这张卡片的子树第一次被建出来」花了多久。
///
/// `itemLayout` 那个探针只盖到布局：`LayoutBuilder` 里的折叠判定和折叠排版被算
/// 在里面，**挂载**（构造 widget、建 element 与 RenderObject）却一直没有任何
/// 计数器。而一张最小卡片就有 90 个 element，首滑一次要建三十多张 —— 这一项拆
/// 不出来，就只能继续猜首滑的成本落在哪。
///
/// `mount` 只在真正新建时走一次：被 keepAlive 留住、或被记忆化短路掉的重建都
/// 不会进这里，正好就是「第一次」的定义。
class _NoteListItemPerfProbeElement extends SingleChildRenderObjectElement {
  _NoteListItemPerfProbeElement(_NoteListItemPerfProbe super.widget);

  @override
  void mount(Element? parent, Object? newSlot) {
    final probe = widget as _NoteListItemPerfProbe;
    final stopwatch = Stopwatch()..start();
    try {
      super.mount(parent, newSlot);
    } finally {
      stopwatch.stop();
    }
    probe.onMount(
      index: probe.index,
      quoteId: probe.quoteId,
      kind: probe.kind,
      durationMicros: stopwatch.elapsedMicroseconds,
    );
  }
}

class _NoteListItemPerfProbeRenderObject extends RenderProxyBox {
  _NoteListItemPerfProbeRenderObject({
    required int index,
    required String quoteId,
    required String kind,
    required String? sessionId,
    required _NoteListItemLayoutCallback onLayout,
  })  : _index = index,
        _quoteId = quoteId,
        _kind = kind,
        _sessionId = sessionId,
        _onLayout = onLayout;

  int _index;
  String _quoteId;
  String _kind;
  String? _sessionId;
  _NoteListItemLayoutCallback _onLayout;
  Size? _previousSize;

  set index(int value) => _index = value;
  set quoteId(String value) => _quoteId = value;
  set kind(String value) => _kind = value;
  set sessionId(String? value) => _sessionId = value;
  set onLayout(_NoteListItemLayoutCallback value) => _onLayout = value;

  @override
  void performLayout() {
    final previousSize = _previousSize;
    final stopwatch = Stopwatch()..start();
    if (kDebugMode) {
      developer.Timeline.startSync(
        'ThoughtEcho.NoteListView.itemLayout',
        arguments: <String, Object>{
          'index': _index,
          'quoteId': _quoteId,
          'kind': _kind,
          'oldHeight': previousSize?.height.toStringAsFixed(1) ?? 'none',
          if (_sessionId != null) 'session': _sessionId!,
        },
      );
    }
    try {
      super.performLayout();
    } finally {
      if (kDebugMode) {
        developer.Timeline.finishSync();
      }
      stopwatch.stop();
    }

    _onLayout(
      index: _index,
      quoteId: _quoteId,
      kind: _kind,
      durationMicros: stopwatch.elapsedMicroseconds,
      height: size.height,
      oldHeight: previousSize?.height,
    );

    if (previousSize == null ||
        (size.height - previousSize.height).abs() >= 1) {
      if (kDebugMode) {
        developer.Timeline.instantSync(
          'ThoughtEcho.NoteListView.itemSizeChanged',
          arguments: <String, Object>{
            'index': _index,
            'quoteId': _quoteId,
            'kind': _kind,
            'oldHeight': previousSize?.height.toStringAsFixed(1) ?? 'none',
            'newHeight': size.height.toStringAsFixed(1),
            'deltaHeight':
                (size.height - (previousSize?.height ?? 0)).toStringAsFixed(1),
            if (_sessionId != null) 'session': _sessionId!,
          },
        );
      }
    }
    _previousSize = size;
  }
}

typedef _NoteListItemLayoutCallback = void Function({
  required int index,
  required String quoteId,
  required String kind,
  required int durationMicros,
  required double height,
  required double? oldHeight,
});

typedef _NoteListItemMountCallback = void Function({
  required int index,
  required String quoteId,
  required String kind,
  required int durationMicros,
});

class _SlowItemLayoutSample {
  const _SlowItemLayoutSample({
    required this.index,
    required this.quoteId,
    required this.kind,
    required this.durationMicros,
    required this.height,
    required this.oldHeight,
  });

  final int index;
  final String quoteId;
  final String kind;
  final int durationMicros;
  final double height;
  final double? oldHeight;

  String toCompactText() {
    final oldHeightText = oldHeight?.toStringAsFixed(0) ?? 'none';
    return '$index:$quoteId:$kind:'
        '${(durationMicros / 1000.0).toStringAsFixed(1)}ms:'
        'h=$oldHeightText→${height.toStringAsFixed(0)}';
  }
}

/// [_NoteListItemsExtension._obtainQuoteItem] 的记忆化条目。
///
/// 存的是"上次用什么入参建出了哪个 widget"。字段就是那张键 —— 加参数时必须同步
/// 加到这里，漏一个就会让卡片停在旧数据上。
@visibleForTesting
@immutable
class QuoteItemMemo {
  const QuoteItemMemo({
    required this.widget,
    required this.quote,
    required this.isFirstItem,
    required this.tagMap,
    required this.selectedTagIds,
    required this.isExpanded,
    required this.isSelected,
    required this.selectionMode,
    required this.hasGenerateCard,
    required this.hasFavorite,
    required this.hasLongPressFavorite,
    required this.favoriteGuideKey,
    required this.moreGuideKey,
    required this.foldGuideKey,
  });

  final Widget widget;
  final Quote quote;
  final bool isFirstItem;
  final Map<String, NoteTag> tagMap;
  final List<String> selectedTagIds;
  final bool isExpanded;
  final bool isSelected;
  final bool selectionMode;
  final bool hasGenerateCard;
  final bool hasFavorite;
  final bool hasLongPressFavorite;
  final GlobalKey? favoriteGuideKey;
  final GlobalKey? moreGuideKey;
  final GlobalKey? foldGuideKey;

  /// [quote] 按实例比：[Quote] 全字段 final，同一实例就是同样的内容。
  /// [selectedTagIds] 按内容比：父组件常常传一份等价的新列表下来，按身份比会让
  /// 每次父级重建都全部失效 —— 而那正是最需要命中的场合。
  bool matches({
    required Quote quote,
    required bool isFirstItem,
    required Map<String, NoteTag> tagMap,
    required List<String> selectedTagIds,
    required bool isExpanded,
    required bool isSelected,
    required bool selectionMode,
    required bool hasGenerateCard,
    required bool hasFavorite,
    required bool hasLongPressFavorite,
    required GlobalKey? favoriteGuideKey,
    required GlobalKey? moreGuideKey,
    required GlobalKey? foldGuideKey,
  }) {
    if (!identical(this.quote, quote) ||
        this.isFirstItem != isFirstItem ||
        !_relevantTagsMatch(quote.tagIds, this.tagMap, tagMap) ||
        this.isExpanded != isExpanded ||
        this.isSelected != isSelected ||
        this.selectionMode != selectionMode ||
        this.hasGenerateCard != hasGenerateCard ||
        this.hasFavorite != hasFavorite ||
        this.hasLongPressFavorite != hasLongPressFavorite ||
        !identical(this.favoriteGuideKey, favoriteGuideKey) ||
        !identical(this.moreGuideKey, moreGuideKey) ||
        !identical(this.foldGuideKey, foldGuideKey)) {
      return false;
    }
    if (identical(this.selectedTagIds, selectedTagIds)) return true;
    if (this.selectedTagIds.length != selectedTagIds.length) return false;
    for (var i = 0; i < selectedTagIds.length; i++) {
      if (this.selectedTagIds[i] != selectedTagIds[i]) return false;
    }
    return true;
  }

  /// 仅比对当前笔记实际关联标签在前后 [tagMap] 中的展示内容，避免无关标签修改导致整表失效。
  static bool _relevantTagsMatch(
    List<String> quoteTagIds,
    Map<String, NoteTag> previousTagMap,
    Map<String, NoteTag> nextTagMap,
  ) {
    if (identical(previousTagMap, nextTagMap) || quoteTagIds.isEmpty) {
      return true;
    }
    for (var i = 0; i < quoteTagIds.length; i++) {
      final tagId = quoteTagIds[i];
      final prevTag = previousTagMap[tagId];
      final nextTag = nextTagMap[tagId];
      if (identical(prevTag, nextTag)) continue;
      if (prevTag == null ||
          nextTag == null ||
          !prevTag.hasSameDisplayContentAs(nextTag)) {
        return false;
      }
    }
    return true;
  }

  /// 仅比对当前笔记实际关联标签在前后筛选高亮集合中的命中状态。
  static bool _relevantSelectedTagsMatch(
    List<String> quoteTagIds,
    List<String> previousSelectedTagIds,
    List<String> nextSelectedTagIds,
  ) {
    if (identical(previousSelectedTagIds, nextSelectedTagIds) ||
        quoteTagIds.isEmpty) {
      return true;
    }
    for (var i = 0; i < quoteTagIds.length; i++) {
      final tagId = quoteTagIds[i];
      if (previousSelectedTagIds.contains(tagId) !=
          nextSelectedTagIds.contains(tagId)) {
        return false;
      }
    }
    return true;
  }
}

typedef _QuoteItemMemo = QuoteItemMemo;

/// 列表行根级记忆化条目，覆盖委托产出的完整行级根组件。
@immutable
class _NoteListRowMemo {
  const _NoteListRowMemo({
    required this.widget,
    required this.quote,
    required this.isFirstItem,
    required this.tagMap,
    required this.selectedTagIds,
    required this.positioningKey,
    required this.firstOpenScrollPerfEnabled,
    required this.insertAnimationType,
    required this.hasGenerateCard,
    required this.hasFavorite,
    required this.hasLongPressFavorite,
    required this.favoriteGuideKey,
    required this.moreGuideKey,
    required this.foldGuideKey,
    required this.multiselectGuideKey,
  });

  final Widget widget;
  final Quote quote;
  final bool isFirstItem;
  final Map<String, NoteTag> tagMap;
  final List<String> selectedTagIds;
  final GlobalKey? positioningKey;
  final bool firstOpenScrollPerfEnabled;
  final String insertAnimationType;
  final bool hasGenerateCard;
  final bool hasFavorite;
  final bool hasLongPressFavorite;
  final GlobalKey? favoriteGuideKey;
  final GlobalKey? moreGuideKey;
  final GlobalKey? foldGuideKey;
  final GlobalKey? multiselectGuideKey;

  bool matches({
    required Quote quote,
    required bool isFirstItem,
    required Map<String, NoteTag> tagMap,
    required List<String> selectedTagIds,
    required GlobalKey? positioningKey,
    required bool firstOpenScrollPerfEnabled,
    required String insertAnimationType,
    required bool hasGenerateCard,
    required bool hasFavorite,
    required bool hasLongPressFavorite,
    required GlobalKey? favoriteGuideKey,
    required GlobalKey? moreGuideKey,
    required GlobalKey? foldGuideKey,
    required GlobalKey? multiselectGuideKey,
  }) {
    if (!identical(this.quote, quote) ||
        this.isFirstItem != isFirstItem ||
        !identical(this.positioningKey, positioningKey) ||
        this.firstOpenScrollPerfEnabled != firstOpenScrollPerfEnabled ||
        this.insertAnimationType != insertAnimationType ||
        this.hasGenerateCard != hasGenerateCard ||
        this.hasFavorite != hasFavorite ||
        this.hasLongPressFavorite != hasLongPressFavorite ||
        !identical(this.favoriteGuideKey, favoriteGuideKey) ||
        !identical(this.moreGuideKey, moreGuideKey) ||
        !identical(this.foldGuideKey, foldGuideKey) ||
        !identical(this.multiselectGuideKey, multiselectGuideKey)) {
      return false;
    }
    if (!QuoteItemMemo._relevantTagsMatch(quote.tagIds, this.tagMap, tagMap)) {
      return false;
    }
    return QuoteItemMemo._relevantSelectedTagsMatch(
      quote.tagIds,
      this.selectedTagIds,
      selectedTagIds,
    );
  }
}

/// 笔记列表重建令牌，封装决定列表子项展示状态的数据版本标识。
@immutable
class _NoteListRebuildToken {
  const _NoteListRebuildToken({
    required this.quotes,
    required this.hasMore,
    required this.tagMap,
    required this.selectedTagIds,
    this.positioningQuoteId,
    required this.positioningItemKey,
    required this.firstOpenScrollPerfEnabled,
    required this.insertAnimationType,
    required this.exportCardRadius,
    required this.hasFavoriteCallback,
    required this.hasGenerateCardCallback,
    required this.hasLongPressFavoriteCallback,
    this.favoriteButtonGuideKey,
    this.moreButtonGuideKey,
    this.foldToggleGuideKey,
    this.multiselectGuideKey,
    this.favoriteGuideQuoteId,
    this.moreGuideQuoteId,
    this.foldGuideQuoteId,
    this.multiselectGuideQuoteId,
  });

  final List<Quote> quotes;
  final bool hasMore;
  final Map<String, NoteTag> tagMap;
  final List<String> selectedTagIds;
  final String? positioningQuoteId;
  final GlobalKey? positioningItemKey;
  final bool firstOpenScrollPerfEnabled;
  final String insertAnimationType;
  final double exportCardRadius;
  final bool hasFavoriteCallback;
  final bool hasGenerateCardCallback;
  final bool hasLongPressFavoriteCallback;
  final GlobalKey? favoriteButtonGuideKey;
  final GlobalKey? moreButtonGuideKey;
  final GlobalKey? foldToggleGuideKey;
  final GlobalKey? multiselectGuideKey;
  final String? favoriteGuideQuoteId;
  final String? moreGuideQuoteId;
  final String? foldGuideQuoteId;
  final String? multiselectGuideQuoteId;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _NoteListRebuildToken) return false;
    if (hasMore != other.hasMore) return false;
    if (firstOpenScrollPerfEnabled != other.firstOpenScrollPerfEnabled) {
      return false;
    }
    if (insertAnimationType != other.insertAnimationType) return false;
    if (exportCardRadius != other.exportCardRadius) return false;
    if (hasFavoriteCallback != other.hasFavoriteCallback) return false;
    if (hasGenerateCardCallback != other.hasGenerateCardCallback) return false;
    if (hasLongPressFavoriteCallback != other.hasLongPressFavoriteCallback) {
      return false;
    }
    if (!identical(positioningItemKey, other.positioningItemKey)) {
      return false;
    }
    if (!identical(favoriteButtonGuideKey, other.favoriteButtonGuideKey)) {
      return false;
    }
    if (!identical(moreButtonGuideKey, other.moreButtonGuideKey)) return false;
    if (!identical(foldToggleGuideKey, other.foldToggleGuideKey)) return false;
    if (!identical(multiselectGuideKey, other.multiselectGuideKey)) {
      return false;
    }
    if (positioningQuoteId != other.positioningQuoteId) return false;
    if (favoriteGuideQuoteId != other.favoriteGuideQuoteId) return false;
    if (moreGuideQuoteId != other.moreGuideQuoteId) return false;
    if (foldGuideQuoteId != other.foldGuideQuoteId) return false;
    if (multiselectGuideQuoteId != other.multiselectGuideQuoteId) return false;

    if (!listEquals(selectedTagIds, other.selectedTagIds)) return false;
    if (!_isSameTagMap(tagMap, other.tagMap)) return false;
    if (!_quotesEqual(quotes, other.quotes)) return false;
    return true;
  }

  static bool _isSameTagMap(Map<String, NoteTag> a, Map<String, NoteTag> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!identical(entry.value, b[entry.key])) return false;
    }
    return true;
  }

  static bool _quotesEqual(List<Quote> a, List<Quote> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i]) && !a[i].hasSameContentAs(b[i])) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
        quotes.length,
        hasMore,
        firstOpenScrollPerfEnabled,
        insertAnimationType,
        exportCardRadius,
        tagMap.length,
        favoriteGuideQuoteId,
        moreGuideQuoteId,
        foldGuideQuoteId,
      );
}

/// 受控的笔记列表代理子类，覆写 [shouldRebuild] 进行数据脏检查拦截。
/// 仅当笔记数据源、选中态或排版标签变化时返回 true，缓存区单纯步进时返回 false。
class _NoteListChildBuilderDelegate extends SliverChildBuilderDelegate {
  final _NoteListRebuildToken rebuildToken;
  final Set<int> _builtIndices = <int>{};
  int _mountedItemRebuildCount = 0;

  int get mountedItemRebuildCount => _mountedItemRebuildCount;

  _NoteListChildBuilderDelegate(
    super.builder, {
    super.findChildIndexCallback,
    super.childCount,
    super.addAutomaticKeepAlives = true,
    super.addRepaintBoundaries = true,
    super.addSemanticIndexes = true,
    required this.rebuildToken,
  });

  @override
  Widget? build(BuildContext context, int index) {
    if (_builtIndices.contains(index)) {
      _mountedItemRebuildCount++;
    } else {
      _builtIndices.add(index);
    }
    if (index < 0 || (childCount != null && index >= childCount!)) {
      return null;
    }
    try {
      return builder(context, index);
    } catch (exception, stackTrace) {
      return ErrorWidget.builder(
        FlutterErrorDetails(
          exception: exception,
          stack: stackTrace,
          library: 'widgets library',
          context: ErrorDescription('building note list item $index'),
        ),
      );
    }
  }

  @override
  bool shouldRebuild(covariant SliverChildBuilderDelegate oldDelegate) {
    if (oldDelegate is _NoteListChildBuilderDelegate) {
      return rebuildToken != oldDelegate.rebuildToken;
    }
    return super.shouldRebuild(oldDelegate);
  }
}
