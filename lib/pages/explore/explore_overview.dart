part of '../explore_page.dart';

extension _ExploreOverview on _ExplorePageState {
  /// 构建数据概览
  Widget _buildDataOverview() {
    final l10n = AppLocalizations.of(context);
    if (_isLoadingData) {
      return const Center(child: CircularProgressIndicator());
    }

    final totalNotes = _periodQuotes.length;
    final totalWords = _periodStats.totalWordCount;
    final avgWords = _periodStats.avgWords;

    // 必须在 build 期间读取；下面的“最近笔记”预览是在动画回调里构建的，
    // 那里不允许 context.select。没有笔记时不订阅，省掉无谓的重建。
    final showExactTime = totalNotes > 0
        ? context.select<SettingsService, bool>((s) => s.showExactTime)
        : false;
    final showNoteEditTime = totalNotes > 0
        ? context.select<SettingsService, bool>((s) => s.showNoteEditTime)
        : false;

    // 整页一次入场，不再逐块交错。
    // 之前七到十个 TweenAnimationBuilder 用 400~1000ms 错开，最后一块要 1.4 秒
    // 才落位——数据早就到了，用户还得等动画演完才能看清页面。
    return _buildEntrance(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildOverviewHeader(l10n),
            const SizedBox(height: 16),

            // 数据摘要带 + 三个「最多」chip
            _buildSummaryBand(
              totalNotes: totalNotes,
              totalWords: totalWords,
              avgWords: avgWords,
              activeDays: _activeDays,
            ),
            // 空周期不摆三个「暂无」chip：下面的空状态已经说过一次了。
            // 摘要带保留——四个 0 是紧凑的事实，也让切换周期时布局不跳。
            if (totalNotes > 0) ...[
              const SizedBox(height: 10),
              _buildHighlightChips(),
            ],
            const SizedBox(height: 20),

            // 洞察 + Thoughter 入口：洞察本身就是 Thoughter 生成的，
            // 让它直接长出追问入口，而不是下面再单独摆一张「与 Thoughter 对话」卡
            _buildInsightBulbBar(),
            const SizedBox(height: 10),
            _buildThoughterQuickAsks(),
            const SizedBox(height: 20),
            _buildRecentSessionsSection(),
            const SizedBox(height: 4),

            // 按地点读笔记的入口，和上面按时间读的 Thoughter 并列
            _buildMapMemoryEntry(),
            const SizedBox(height: 20),

            if (_periodQuotes.isNotEmpty) ...[
              _buildPeriodTopFavoritesSection(),
              const SizedBox(height: 20),
              _buildRecentNotesSection(
                l10n,
                showExactTime: showExactTime,
                showNoteEditTime: showNoteEditTime,
              ),
            ] else
              _buildEmptyState(),
          ],
        ),
      ),
    );
  }

  /// 统一的入场动画：一层 300ms 的淡入 + 轻微上移。
  ///
  /// 使用稳定的组件层级（Opacity + Transform + RepaintBoundary），避免动效落位时
  /// 切换根节点导致子树重建与内部状态丢失（如用户在入场期间展开的周期选择菜单）。
  Widget _buildEntrance({required Widget child}) {
    if (!_shouldAnimateOverview) return child;
    return TweenAnimationBuilder<double>(
      key: ValueKey('overview_$_dataKey'),
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
      tween: Tween(begin: 0.0, end: 1.0),
      child: RepaintBoundary(child: child),
      builder: (context, value, child) {
        return Opacity(
          opacity: value,
          child: Transform.translate(
            offset: Offset(0, 8 * (1 - value)),
            child: child,
          ),
        );
      },
    );
  }

  Widget _buildOverviewHeader(AppLocalizations l10n) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: theme.colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(
            Icons.analytics_outlined,
            color: theme.colorScheme.onPrimaryContainer,
            size: 20,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.dataOverview, style: theme.textTheme.titleLarge),
              Text(
                _getDateRangeText(l10n),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        // 周期选择就挂在这里：日期范围已经由上面的副标题给出，
        // 不需要再有一个单独的选择器把同一个日期再说一遍
        _buildPeriodPicker(),
      ],
    );
  }

  Widget _buildRecentNotesSection(
    AppLocalizations l10n, {
    required bool showExactTime,
    required bool showNoteEditTime,
  }) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.history, size: 20, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
            Text(l10n.recentNotes, style: theme.textTheme.titleMedium),
          ],
        ),
        const SizedBox(height: 12),
        ..._periodStats.recentNotes.map(
          (item) => _buildQuotePreview(
            item.quote,
            createdAt: item.createdAt,
            lastModifiedAt: item.lastModifiedAt,
            showExactTime: showExactTime,
            showNoteEditTime: showNoteEditTime,
          ),
        ),
      ],
    );
  }

  // 构建“本周期收藏最多”的展示区域
  Widget _buildPeriodTopFavoritesSection() {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final List<Quote> favorited = _periodStats.topFavorites;

    if (favorited.isEmpty) {
      // 若本周期没有心形点击，显示一个轻量提示
      return Row(
        children: [
          Icon(
            Icons.favorite_outline,
            size: 20,
            color: theme.colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              l10n.noFavoritesInPeriod,
              style: theme.textTheme.bodyMedium,
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              Icons.favorite,
              size: 20,
              color: AppSemanticColors.of(context).favorite,
            ),
            const SizedBox(width: 8),
            Text(
              l10n.mostFavoritedInPeriod,
              style: theme.textTheme.titleMedium,
            ),
          ],
        ),
        const SizedBox(height: 12),
        ...favorited.map(_buildFavoritePreviewChip),
      ],
    );
  }

  // 一个紧凑的收藏预览块
  Widget _buildFavoritePreviewChip(Quote quote) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final blockRadius =
        BorderRadius.circular(AppShapeTokens.of(context).buttonRadius);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: theme.colorScheme.surfaceContainerLowest,
        borderRadius: blockRadius,
        child: InkWell(
          borderRadius: blockRadius,
          onTap: () {
            HapticFeedback.lightImpact();
            _openNoteDetail(quote);
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: blockRadius,
              border: Border.all(
                color: theme.colorScheme.outlineVariant.withValues(alpha: 0.6),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: semantic.favorite,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.favorite,
                        color: semantic.onFavorite,
                        size: 12,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '${quote.favoriteCount}',
                        style: theme.textTheme.labelSmall
                            ?.copyWith(color: semantic.onFavorite),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    StringUtils.truncateForPreview(quote.content, 80),
                    style: theme.textTheme.bodyMedium?.copyWith(height: 1.3),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // 洞察小灯泡组件 - 真正的流式显示（AI生成一个字就立即显示）
  Widget _buildInsightBulbBar() {
    return RepaintBoundary(
      child: ValueListenableBuilder<_ExploreInsightState>(
        valueListenable: _insightNotifier,
        builder: (context, insightState, _) {
          final l10n = AppLocalizations.of(context);
          final insightText = insightState.text;
          // 判断是否正在等待首个响应（加载中但还没有文本）
          final isWaitingFirstResponse =
              insightState.isLoading && insightText.isEmpty;

          // 洞察是这一屏的主角：不用阴影抬升，改用比摘要带更高一档的容器色，
          // 让整页保持同一套扁平的层次语言。
          return Card(
            elevation: 0,
            color: Theme.of(context).colorScheme.surfaceContainerHigh,
            shape: RoundedRectangleBorder(
              borderRadius:
                  BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
            ),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 生成中由下面的进度条表达，图标保持稳定。
                  // 原来那个 0.8→1.0 的 amber 动画只跑一次就停了，本想做的"呼吸"
                  // 效果并没有实现，反而多出一层动画。
                  Icon(
                    Icons.lightbulb,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // 等待首个响应时显示加载提示
                        if (isWaitingFirstResponse) ...[
                          Text(
                            l10n.generatingInsightsForRange(
                              _getPeriodLabel(l10n),
                            ),
                            style: Theme.of(context)
                                .textTheme
                                .bodyMedium
                                ?.copyWith(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                ),
                          ),
                          const SizedBox(height: 8),
                          LinearProgressIndicator(
                            backgroundColor: Theme.of(
                              context,
                            ).colorScheme.surfaceContainerHighest,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              Theme.of(context).colorScheme.primary,
                            ),
                          ),
                        ]
                        // 有文本时直接显示（流式接收中或已完成）
                        else if (insightText.isNotEmpty)
                          // 直接显示实时文本，不使用打字机动画，流式接收时也不显示加载指示器
                          // 行高走令牌（纸墨 1.75 / 素笺 1.6），不要在这里写死，
                          // 否则手工风格下这段字和别处的正文对不上。
                          Text(
                            insightText,
                            style: Theme.of(context).textTheme.bodyMedium,
                          )
                        // 没有洞察内容且加载完成时显示空状态
                        else
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              // 卡片本身已经是 surfaceContainerHigh，这里必须再深一档，
                              // 否则内外同色、层次消失
                              color: Theme.of(
                                context,
                              ).colorScheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(
                                AppShapeTokens.of(context).buttonRadius,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.auto_awesome,
                                  size: 16,
                                  color: Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  l10n.noInsights,
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodySmall
                                      ?.copyWith(
                                        color: Theme.of(
                                          context,
                                        ).colorScheme.onSurfaceVariant,
                                      ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
