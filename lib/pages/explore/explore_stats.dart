part of '../explore_page.dart';

/// 最近笔记预览的预解析日期快照，避免 build 阶段重复调用 DateTime.parse。
class ExploreRecentNoteSnapshot {
  const ExploreRecentNoteSnapshot({
    required this.quote,
    required this.createdAt,
    this.lastModifiedAt,
  });

  final Quote quote;
  final DateTime createdAt;
  final DateTime? lastModifiedAt;
}

/// 探索页单周期派生统计快照：在周期数据加载后通过单遍 O(N) 扫描预计算，
/// 供 build 阶段 O(1) 读取，避免高频重建时重复遍历与排序。
class ExplorePeriodStatsSnapshot {
  const ExplorePeriodStatsSnapshot({
    this.totalWordCount = 0,
    this.avgWords = 0,
    this.activeDays = 0,
    this.topFavorites = const <Quote>[],
    this.recentNotes = const <ExploreRecentNoteSnapshot>[],
    this.contentFingerprint = 0,
    this.mostDayPeriod,
    this.mostWeather,
    this.topTagId,
    this.notesPreview,
  });

  static const ExplorePeriodStatsSnapshot empty = ExplorePeriodStatsSnapshot();

  final int totalWordCount;
  final int avgWords;
  final int activeDays;
  final List<Quote> topFavorites;
  final List<ExploreRecentNoteSnapshot> recentNotes;
  final int contentFingerprint;
  final String? mostDayPeriod;
  final String? mostWeather;
  final String? topTagId;
  final String? notesPreview;

  /// 单遍 O(N) 计算全部周期派生统计字段。
  ///
  /// - `activeDays` 通过 `DateTime.parse(q.date)` 保持与原本地日期归并口径一致；
  /// - `topFavorites` 仅筛选 `favoriteCount > 0`，按降序保留前 3 条并在同分时保持原列表相对顺序；
  /// - `recentNotes` 复用已解析的 `DateTime` 并预解析 `lastModified`。
  static ExplorePeriodStatsSnapshot compute(List<Quote> quotes) {
    if (quotes.isEmpty) return empty;

    var totalWords = 0;
    var contentFingerprint = 0;
    final activeDayKeys = <int>{};
    final topFavorites = <Quote>[];
    final recentNotes = <ExploreRecentNoteSnapshot>[];
    final periodCounts = <String, int>{};
    final weatherCategoryCounts = <String, int>{};
    final tagCounts = <String, int>{};
    final previewLines = <String>[];

    for (var i = 0; i < quotes.length; i++) {
      final q = quotes[i];
      totalWords += q.content.length;
      contentFingerprint ^= Object.hash(q.id, q.content);

      final parsedDate = DateTime.parse(q.date);
      activeDayKeys.add(
        parsedDate.year * 10000 + parsedDate.month * 100 + parsedDate.day,
      );

      if (i < 3) {
        recentNotes.add(
          ExploreRecentNoteSnapshot(
            quote: q,
            createdAt: parsedDate,
            lastModifiedAt: q.lastModified != null
                ? DateTime.tryParse(q.lastModified!)
                : null,
          ),
        );
      }

      if (i < 5) {
        var t = q.content.trim().replaceAll('\n', ' ');
        if (t.length > 80) t = '${t.substring(0, 80)}…';
        previewLines.add('- $t');
      }

      final favCount = q.favoriteCount;
      if (favCount > 0) {
        if (topFavorites.isEmpty) {
          topFavorites.add(q);
        } else {
          var inserted = false;
          for (var j = 0; j < topFavorites.length; j++) {
            if (favCount > topFavorites[j].favoriteCount) {
              topFavorites.insert(j, q);
              inserted = true;
              break;
            }
          }
          if (!inserted && topFavorites.length < 3) {
            topFavorites.add(q);
          } else if (topFavorites.length > 3) {
            topFavorites.removeLast();
          }
        }
      }

      final p = q.dayPeriod?.trim();
      if (p != null && p.isNotEmpty) {
        periodCounts[p] = (periodCounts[p] ?? 0) + 1;
      }

      final w = q.weather?.trim();
      if (w != null && w.isNotEmpty) {
        // 先尝试通过key获取分类，如果失败则直接用原值
        String? category = WeatherService.getFilterCategoryByWeatherKey(w);
        if (category == null) {
          // 如果是中文描述，尝试反查key再获取分类
          final key = WeatherCodeMapper.getKeyByDescription(w);
          if (key != null) {
            category = WeatherService.getFilterCategoryByWeatherKey(key);
          }
        }
        final finalCategory = category ?? w; // 如果找不到分类就用原值
        weatherCategoryCounts[finalCategory] =
            (weatherCategoryCounts[finalCategory] ?? 0) + 1;
      }

      for (final tagId in q.tagIds) {
        tagCounts[tagId] = (tagCounts[tagId] ?? 0) + 1;
      }
    }

    final mostDayPeriod = periodCounts.entries.isNotEmpty
        ? periodCounts.entries.reduce((a, b) => a.value >= b.value ? a : b).key
        : null;
    final mostWeather = weatherCategoryCounts.entries.isNotEmpty
        ? weatherCategoryCounts.entries
            .reduce((a, b) => a.value >= b.value ? a : b)
            .key
        : null;
    final topTagId = tagCounts.entries.isNotEmpty
        ? tagCounts.entries.reduce((a, b) => a.value >= b.value ? a : b).key
        : null;

    return ExplorePeriodStatsSnapshot(
      totalWordCount: totalWords,
      avgWords: (totalWords / quotes.length).round(),
      activeDays: activeDayKeys.length,
      topFavorites: List<Quote>.unmodifiable(topFavorites),
      recentNotes: List<ExploreRecentNoteSnapshot>.unmodifiable(recentNotes),
      contentFingerprint: contentFingerprint,
      mostDayPeriod: mostDayPeriod,
      mostWeather: mostWeather,
      topTagId: topTagId,
      notesPreview: previewLines.isEmpty ? null : previewLines.join('\n'),
    );
  }
}

extension _ExploreStats on _ExplorePageState {
  /// 数据摘要带：把四个计数指标压成一条，不再各占一张卡片。
  ///
  /// 之前四张 elevation:2 的卡片和下面三个「最多」卡片视觉权重相同，
  /// 七块同样重的内容并排等于没有重点，也把页面唯一的出口挤到了下方。
  Widget _buildSummaryBand({
    required int totalNotes,
    required int totalWords,
    required int avgWords,
    required int activeDays,
  }) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
      ),
      child: Row(
        children: [
          _buildSummaryMetric(
            value: '$totalNotes',
            unit: l10n.notesUnitPlain,
            label: l10n.noteCount,
          ),
          _buildSummaryDivider(),
          _buildSummaryMetric(
            value: '$totalWords',
            unit: l10n.wordsUnitPlain,
            label: l10n.totalWordCount,
          ),
          _buildSummaryDivider(),
          _buildSummaryMetric(
            value: '$activeDays',
            unit: l10n.daysUnitPlain,
            label: l10n.activeDays,
          ),
          _buildSummaryDivider(),
          _buildSummaryMetric(
            value: '$avgWords',
            unit: l10n.wordsUnitPlain,
            label: l10n.avgWords,
          ),
        ],
      ),
    );
  }

  Widget _buildSummaryMetric({
    required String value,
    required String unit,
    required String label,
  }) {
    final theme = Theme.of(context);
    return Expanded(
      child: Semantics(
        label: '$label $value $unit',
        excludeSemantics: true,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(
                    value,
                    maxLines: 1,
                    style: theme.textTheme.titleLarge?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 2),
                  Text(
                    unit,
                    maxLines: 1,
                    // 单位跟着数值走，不能用 labelSmall：那一级是黑体（界面标签留在
                    // 黑体是全局规则），而数值是 titleLarge，衬线风格下会渲染成宋体。
                    // 「15 字」两个字符一半宋体一半黑体，一个计量单位被劈成两种字体。
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSummaryDivider() {
    return Container(
      width: 1,
      height: 28,
      color: Theme.of(context).colorScheme.outlineVariant.withValues(
            alpha: 0.6,
          ),
    );
  }

  /// 三个「最多」指标：它们的值是分类而不是量，用 chip 比用数字卡片更贴切。
  Widget _buildHighlightChips() {
    final l10n = AppLocalizations.of(context);
    // 提到局部变量才能让类型提升生效，省掉重复的 is/as 判断
    final tagIcon = _mostTopTagIcon;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        _buildHighlightChip(
          label: l10n.commonPeriod,
          value: _mostDayPeriodDisplay ?? l10n.noDataYet,
          icon: _mostDayPeriodIcon ?? Icons.timelapse,
        ),
        _buildHighlightChip(
          label: l10n.commonWeather,
          value: _mostWeatherDisplay ?? l10n.noDataYet,
          icon: _mostWeatherIcon ?? Icons.cloud_queue,
        ),
        _buildHighlightChip(
          label: l10n.commonTag,
          value: _mostTopTag ?? l10n.noDataYet,
          icon: tagIcon is IconData ? tagIcon : null,
          emoji: tagIcon is IconData ? null : tagIcon?.toString(),
        ),
      ],
    );
  }

  Widget _buildHighlightChip({
    required String label,
    required String value,
    IconData? icon,
    String? emoji,
  }) {
    final theme = Theme.of(context);
    return Semantics(
      label: '$label $value',
      excludeSemantics: true,
      child: ConstrainedBox(
        // 标签名可以很长，不约束的话单个 chip 会把窄屏撑破
        constraints: const BoxConstraints(maxWidth: 180),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (emoji != null)
                Text(emoji, style: const TextStyle(fontSize: 14))
              else
                Icon(
                  icon ?? Icons.local_offer_outlined,
                  size: 15,
                  color: theme.colorScheme.primary,
                ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 空状态：整页只说一次「没有笔记」。
  /// 之前是七张全 0 的卡片 + 三个「暂无」+ 这段文案，同一件事说了三遍；
  /// 现在只保留紧凑的摘要带（四个 0 是事实，也让切换周期时布局不跳）加这段。
  Widget _buildEmptyState() {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.note_add_outlined,
              size: 56,
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
            ),
            const SizedBox(height: 16),
            Text(
              l10n.noNotesInRange(_getPeriodLabel(l10n)),
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              l10n.startRecordingThoughts,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 点开一条笔记：跳回记录页并定位到它。
  ///
  /// 以前是直接 push 全屏编辑器。但记录页自己开笔记是按 `editSource` 分流的
  /// （fullscreen 走全屏编辑器，其余走底部弹窗），探索页硬走一种就跟应用其余
  /// 地方对不上；而预览只截 120 字，用户点它多半是想看全文而不是就地编辑。
  /// 所以这里不开编辑器，交回记录页——想编辑再在那儿点开，类型分流由它负责。
  void _openNoteDetail(Quote quote) {
    final noteId = quote.id?.trim();
    if (noteId == null || noteId.isEmpty) {
      AppLogger.d('Note without id cannot be located in the list');
      return;
    }
    try {
      context.read<SmartPushService>().requestNoteLocation(noteId);
    } catch (e) {
      // 服务未注册（测试/裁剪构建）时不该让点击崩掉页面
      AppLogger.d('SmartPushService unavailable for note location: $e');
    }
  }

  /// 每条笔记预览上的「问 Thoughter」。
  ///
  /// 和洞察下的「追问这条」同一个模式：带着具体的笔记进去，
  /// 而不是让用户先打开助手再自己描述一遍要聊哪条。
  Widget _buildAskThoughterButton(Quote quote, AppLocalizations l10n) {
    final theme = Theme.of(context);
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          HapticFeedback.lightImpact();
          _openThoughterForNote(quote);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.auto_awesome,
                size: 14,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: 4),
              Text(
                l10n.askNote,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 构建笔记预览
  /// [showExactTime]/[showNoteEditTime] 由调用方在 build 期间读取后传入，
  /// 避免本方法被放进动画回调时再去 context.select。
  Widget _buildQuotePreview(
    Quote quote, {
    required DateTime createdAt,
    required DateTime? lastModifiedAt,
    required bool showExactTime,
    required bool showNoteEditTime,
  }) {
    final l10n = AppLocalizations.of(context);
    final formattedDate = TimeUtils.formatQuoteDateLocalized(
      context,
      createdAt,
      dayPeriod: quote.dayPeriod,
      showExactTime: showExactTime,
    );
    final bool shouldShowEditedAt = showNoteEditTime &&
        lastModifiedAt != null &&
        !lastModifiedAt.isAtSameMomentAs(createdAt);
    final String? formattedEditedAt = shouldShowEditedAt
        ? l10n.editedAtLabel(
            TimeUtils.formatQuoteDateLocalized(
              context,
              lastModifiedAt,
              showExactTime: showExactTime,
            ),
          )
        : null;

    final blockRadius =
        BorderRadius.circular(AppShapeTokens.of(context).buttonRadius);

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      child: Material(
        // 已经有描边了，不再叠阴影；页面统一走扁平分层
        color: Theme.of(context).colorScheme.surfaceContainerLowest,
        borderRadius: blockRadius,
        child: InkWell(
          borderRadius: blockRadius,
          onTap: () {
            HapticFeedback.lightImpact();
            _openNoteDetail(quote);
          },
          child: Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              borderRadius: blockRadius,
              border: Border.all(
                color: Theme.of(
                  context,
                ).colorScheme.outlineVariant.withValues(alpha: 0.6),
                width: 1,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  StringUtils.truncateForPreview(quote.content, 120),
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(height: 1.4),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.access_time,
                            size: 14,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  formattedDate,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(
                                    context,
                                  ).textTheme.bodySmall?.copyWith(
                                        color: Theme.of(
                                          context,
                                        ).colorScheme.onSurfaceVariant,
                                      ),
                                ),
                                if (formattedEditedAt != null) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    formattedEditedAt,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall?.copyWith(
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.onSurfaceVariant,
                                          fontSize: 11,
                                          height: 1.1,
                                        ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.primaryContainer,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${quote.content.length}${l10n.wordsUnitPlain}',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: Theme.of(
                                context,
                              ).colorScheme.onPrimaryContainer,
                            ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    _buildAskThoughterButton(quote, l10n),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
