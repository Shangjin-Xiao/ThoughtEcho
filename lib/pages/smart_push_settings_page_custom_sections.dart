part of 'smart_push_settings_page.dart';

extension _SmartPushSettingsPageCustomSections on _SmartPushSettingsPageState {
  /// 推送时间设置卡片
  Widget _buildTimeSettingsCard(
    AppLocalizations l10n,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
        side: BorderSide(color: colorScheme.outline.withValues(alpha: 0.2)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.schedule, color: colorScheme.primary, size: 20),
                const SizedBox(width: 8),
                Text(
                  l10n.smartPushTimeSettings,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: colorScheme.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            ..._settings.pushTimeSlots.asMap().entries.map((entry) {
              final index = entry.key;
              final slot = entry.value;
              return _buildTimeSlotTile(l10n, theme, colorScheme, index, slot);
            }),
            const SizedBox(height: 8),
            Center(
              child: TextButton.icon(
                onPressed: _addTimeSlot,
                icon: const Icon(Icons.add, size: 18),
                label: Text(l10n.smartPushAddTime),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTimeSlotTile(
    AppLocalizations l10n,
    ThemeData theme,
    ColorScheme colorScheme,
    int index,
    PushTimeSlot slot,
  ) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: slot.enabled
            ? colorScheme.surfaceContainerHighest.withValues(alpha: 0.5)
            : colorScheme.surfaceContainerHighest.withValues(alpha: 0.3),
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        leading: Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: slot.enabled
                ? colorScheme.primary.withValues(alpha: 0.15)
                : colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  _getPeriodDescription(l10n, slot),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: slot.enabled
                        ? colorScheme.primary
                        : colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
        title: Text(
          slot.formattedTime,
          style: theme.textTheme.titleMedium?.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        subtitle: slot.label != null
            ? Text(slot.label!, style: theme.textTheme.bodySmall)
            : null,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Switch(
              value: slot.enabled,
              onChanged: (value) {
                final slots = List<PushTimeSlot>.from(_settings.pushTimeSlots);
                slots[index] = slot.copyWith(enabled: value);
                _applySettingsChange(_settings.copyWith(pushTimeSlots: slots));
              },
            ),
            MenuAnchor(
              builder: (context, controller, child) {
                return IconButton(
                  icon: Icon(
                    Icons.more_vert,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  tooltip: AppLocalizations.of(context).moreOptions,
                  onPressed: () {
                    if (controller.isOpen) {
                      controller.close();
                    } else {
                      controller.open();
                    }
                  },
                );
              },
              menuChildren: [
                MenuItemButton(
                  leadingIcon: const Icon(Icons.edit_outlined, size: 20),
                  onPressed: () => _editTimeSlot(index, slot),
                  child: Text(l10n.edit),
                ),
                if (_settings.pushTimeSlots.length > 1)
                  MenuItemButton(
                    leadingIcon: Icon(
                      Icons.delete_outline,
                      size: 20,
                      color: colorScheme.error,
                    ),
                    onPressed: () {
                      final slots = List<PushTimeSlot>.from(
                        _settings.pushTimeSlots,
                      );
                      slots.removeAt(index);
                      _applySettingsChange(
                        _settings.copyWith(pushTimeSlots: slots),
                      );
                    },
                    child: Text(
                      l10n.delete,
                      style: TextStyle(color: colorScheme.error),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 推送频率卡片
  Widget _buildFrequencyCard(
    AppLocalizations l10n,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
        side: BorderSide(color: colorScheme.outline.withValues(alpha: 0.2)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.repeat, color: colorScheme.primary, size: 20),
                const SizedBox(width: 8),
                Text(
                  l10n.smartPushFrequency,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: colorScheme.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: PushFrequency.values.map((freq) {
                final isSelected = _settings.frequency == freq;
                return ChoiceChip(
                  label: Text(_getFrequencyLabel(l10n, freq)),
                  selected: isSelected,
                  onSelected: (selected) {
                    if (selected && _settings.frequency != freq) {
                      _applySettingsChange(_settings.copyWith(frequency: freq));
                    }
                  },
                );
              }).toList(),
            ),
            if (_settings.frequency == PushFrequency.custom) ...[
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: List.generate(7, (index) {
                  final weekday = index + 1;
                  final isSelected = _settings.selectedWeekdays.contains(
                    weekday,
                  );
                  return FilterChip(
                    label: Text(_getWeekdayLabel(l10n, weekday)),
                    selected: isSelected,
                    onSelected: (selected) {
                      final weekdays = Set<int>.from(
                        _settings.selectedWeekdays,
                      );
                      if (selected) {
                        if (!weekdays.add(weekday)) return;
                      } else if (weekdays.length > 1) {
                        if (!weekdays.remove(weekday)) return;
                      } else {
                        return;
                      }
                      _applySettingsChange(
                        _settings.copyWith(selectedWeekdays: weekdays),
                      );
                    },
                  );
                }),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 高级选项卡片
  Widget _buildAdvancedOptionsCard(
    AppLocalizations l10n,
    ThemeData theme,
    ColorScheme colorScheme,
  ) {
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
        side: BorderSide(color: colorScheme.outline.withValues(alpha: 0.2)),
      ),
      child: Column(
        children: [
          InkWell(
            borderRadius: BorderRadius.vertical(
                top: Radius.circular(AppShapeTokens.of(context).cardRadius)),
            onTap: () {
              _updateState(() {
                _settings = _settings.copyWith(
                  showAdvancedOptions: !_settings.showAdvancedOptions,
                );
              });
            },
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Icon(Icons.tune, color: colorScheme.primary, size: 20),
                  const SizedBox(width: 8),
                  Text(
                    l10n.smartPushAdvancedOptions,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: colorScheme.primary,
                    ),
                  ),
                  const Spacer(),
                  AnimatedRotation(
                    turns: _settings.showAdvancedOptions ? 0.5 : 0,
                    duration: const Duration(milliseconds: 200),
                    child: Icon(
                      Icons.expand_more,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeInOut,
            alignment: Alignment.topCenter,
            child: _settings.showAdvancedOptions
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Divider(),
                        const SizedBox(height: 8),

                        // 回顾类型（仅在过去笔记模式下显示）
                        if (_settings.pushMode != PushMode.dailyQuote) ...[
                          Text(
                            l10n.smartPushPastNoteTypes,
                            style: theme.textTheme.bodyMedium,
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: PastNoteType.values.map((type) {
                              final isSelected =
                                  _settings.enabledPastNoteTypes.contains(type);
                              return FilterChip(
                                avatar:
                                    Icon(_getPastNoteTypeIcon(type), size: 16),
                                label: Text(_getPastNoteTypeLabel(l10n, type)),
                                selected: isSelected,
                                onSelected: (selected) {
                                  final types = Set<PastNoteType>.from(
                                    _settings.enabledPastNoteTypes,
                                  );
                                  if (selected) {
                                    if (!types.add(type)) return;
                                  } else if (types.length > 1) {
                                    if (!types.remove(type)) return;
                                  } else {
                                    return;
                                  }
                                  _applySettingsChange(
                                    _settings.copyWith(
                                      enabledPastNoteTypes: types,
                                    ),
                                  );
                                },
                              );
                            }).toList(),
                          ),
                          const SizedBox(height: 16),
                        ],

                        // 天气筛选
                        if (_settings.enabledPastNoteTypes.contains(
                          PastNoteType.sameWeather,
                        )) ...[
                          Text(
                            l10n.smartPushWeatherFilter,
                            style: theme.textTheme.bodyMedium,
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: WeatherFilterType.values.map((weather) {
                              final isSelected = _settings.filterWeatherTypes
                                  .contains(weather);
                              return FilterChip(
                                avatar: Text(_getWeatherEmoji(weather)),
                                label: Text(_getWeatherLabel(l10n, weather)),
                                selected: isSelected,
                                onSelected: (selected) {
                                  final types = Set<WeatherFilterType>.from(
                                    _settings.filterWeatherTypes,
                                  );
                                  if (selected) {
                                    types.add(weather);
                                  } else {
                                    types.remove(weather);
                                  }
                                  _applySettingsChange(
                                    _settings.copyWith(
                                      filterWeatherTypes: types,
                                    ),
                                  );
                                },
                              );
                            }).toList(),
                          ),
                          const SizedBox(height: 16),
                        ],

                        // 标签筛选
                        Text(
                          l10n.smartPushTagFilter,
                          style: theme.textTheme.bodyMedium,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          l10n.smartPushTagFilterDesc,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 8),
                        if (_availableTags.isEmpty)
                          Text(
                            l10n.noTagsAvailable,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          )
                        else
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: _availableTags.map((tag) {
                              final isSelected =
                                  _settings.filterTagIds.contains(
                                tag.id,
                              );
                              return FilterChip(
                                avatar: tag.icon != null && tag.icon!.isNotEmpty
                                    ? Text(
                                        tag.icon!,
                                        style: theme.textTheme.bodyMedium,
                                      )
                                    : null,
                                label: Text(tag.localizedName(l10n)),
                                selected: isSelected,
                                onSelected: (selected) {
                                  final tagIds = List<String>.from(
                                    _settings.filterTagIds,
                                  );
                                  if (selected) {
                                    tagIds.add(tag.id);
                                  } else {
                                    tagIds.remove(tag.id);
                                  }
                                  _applySettingsChange(
                                    _settings.copyWith(
                                      filterTagIds: tagIds,
                                    ),
                                  );
                                },
                              );
                            }).toList(),
                          ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  String _getPeriodDescription(AppLocalizations l10n, PushTimeSlot slot) {
    switch (slot.period) {
      case PushTimePeriod.earlyMorning:
        return l10n.smartPushPeriodEarlyMorning;
      case PushTimePeriod.morning:
        return l10n.smartPushPeriodMorning;
      case PushTimePeriod.noon:
        return l10n.smartPushPeriodNoon;
      case PushTimePeriod.afternoon:
        return l10n.smartPushPeriodAfternoon;
      case PushTimePeriod.evening:
        return l10n.smartPushPeriodEvening;
      case PushTimePeriod.night:
        return l10n.smartPushPeriodNight;
      case PushTimePeriod.invalid:
        return '';
    }
  }
}
