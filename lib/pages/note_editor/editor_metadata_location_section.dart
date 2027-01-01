part of '../note_full_editor_page.dart';

/// Location and weather section of the metadata dialog.
extension _NoteEditorMetadataLocationSection on _NoteFullEditorPageState {
  /// Builds the location/weather section for the metadata dialog.
  ///
  /// [setDialogState] is the StatefulBuilder's setState for refreshing
  /// the dialog UI, while [setState] on [this] refreshes the page state.
  Widget _buildMetadataLocationWeatherSection(
    ThemeData theme,
    AppLocalizations l10n,
    StateSetter setDialogState,
  ) {
    return ListenableBuilder(
      listenable: _metadataState,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 位置和天气
          Row(
            children: [
              Text(
                l10n.locationAndWeather,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const Spacer(),
              // 编辑模式提示
              if (widget.initialQuote != null)
                Text(
                  l10n.recordedOnFirstSave,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),

          // 位置和天气选择容器
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerLow,
              borderRadius:
                  BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
              border: Border.all(color: theme.colorScheme.outlineVariant),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 位置和天气开关
                RepaintBoundary(
                  child: Row(
                    children: [
                      // 位置信息按钮：单击开关自动定位，长按进地图选一个精确地点
                      Expanded(
                        child: Stack(
                          children: [
                            Tooltip(
                              message: widget.initialQuote?.id != null
                                  ? l10n.recordedOnFirstSave
                                  : l10n.longPressForNearbyPicker,
                              child: GestureDetector(
                                onLongPress: () {
                                  if (widget.initialQuote?.id != null) {
                                    if (context.mounted) {
                                      AppSnackBar.info(
                                        context,
                                        l10n.editModeMetadataReadOnlyHint,
                                      );
                                    }
                                    return;
                                  }
                                  _openNearbyLocationPicker(setDialogState);
                                },
                                child: FilterChip(
                                  key: const ValueKey(
                                      'full_editor_location_chip'),
                                  avatar: Icon(
                                    Icons.location_on,
                                    color: _metadataState.showLocation
                                        ? theme.colorScheme.primary
                                        : Theme.of(context)
                                            .colorScheme
                                            .onSurfaceVariant,
                                    size: 18,
                                  ),
                                  label: Text(l10n.locationLabel),
                                  selected: _metadataState.showLocation,
                                  onSelected: (value) async {
                                    // 编辑模式下弹对话框（查看/移除/更新地址）
                                    if (widget.initialQuote?.id != null) {
                                      await _showLocationDialogInEditor(
                                        context,
                                        theme,
                                      );
                                      setDialogState(() {});
                                      return;
                                    }
                                    // 新建模式
                                    if (value &&
                                        _metadataState.location == null &&
                                        _metadataState.latitude == null) {
                                      // 先设置为选中，获取失败后会在回调中取消
                                      _metadataState.showLocation = true;
                                      setDialogState(() {});
                                      await _fetchLocationForNewNoteWithFailCallback(
                                        () {
                                          // 失败回调：取消选中
                                          _metadataState.showLocation = false;
                                          setDialogState(() {});
                                        },
                                      );
                                    } else {
                                      _metadataState.showLocation = value;
                                      setDialogState(() {});
                                    }
                                  },
                                  selectedColor:
                                      theme.colorScheme.primaryContainer,
                                ),
                              ),
                            ),
                            // 小红点：有坐标但没地址时提示可更新（仅已保存笔记）
                            if (widget.initialQuote?.id != null &&
                                _metadataState.originalLocation == null &&
                                _metadataState.originalLatitude != null &&
                                _metadataState.originalLongitude != null)
                              Positioned(
                                right: 0,
                                top: 0,
                                child: Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    color: theme.colorScheme.error,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      // 天气信息按钮
                      Expanded(
                        child: FilterChip(
                          key: const ValueKey('full_editor_weather_chip'),
                          avatar: Icon(
                            _metadataState.weather != null
                                ? _getWeatherIcon(_metadataState.weather!)
                                : Icons.cloud,
                            color: _metadataState.showWeather
                                ? theme.colorScheme.primary
                                : Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                            size: 18,
                          ),
                          label: Text(l10n.weatherLabel),
                          selected: _metadataState.showWeather,
                          onSelected: (value) async {
                            // 编辑模式下弹对话框（查看/移除）
                            if (widget.initialQuote?.id != null) {
                              await _showWeatherDialogInEditor(
                                context,
                                theme,
                              );
                              setDialogState(() {});
                              return;
                            }
                            // 新建模式
                            if (value && _metadataState.weather == null) {
                              // 先设置为选中，获取失败后会在回调中取消
                              _metadataState.showWeather = true;
                              setDialogState(() {});
                              await _fetchLocationWeatherWithFailCallback(() {
                                // 失败回调：取消选中
                                _metadataState.showWeather = false;
                                setDialogState(() {});
                              });
                            } else {
                              _metadataState.showWeather = value;
                              setDialogState(() {});
                            }
                          },
                          selectedColor: theme.colorScheme.primaryContainer,
                        ),
                      ),
                      // 刷新按钮 - 仅新建模式显示（未保存的笔记）
                      if (widget.initialQuote?.id == null)
                        IconButton(
                          icon: const Icon(Icons.refresh, size: 20),
                          tooltip: l10n.refreshLocationWeather,
                          onPressed: () {
                            // ListenableBuilder listens to _metadataState so both
                            // location and asynchronous weather updates refresh
                            // the dialog UI as soon as they arrive.
                            _fetchLocationWeather();
                          },
                        ),
                    ],
                  ),
                ),

                // 显示位置和天气信息
                if (_metadataState.location != null ||
                    _metadataState.latitude != null ||
                    _metadataState.weather != null) ...[
                  const SizedBox(height: 12),
                  const Divider(height: 1),
                  const SizedBox(height: 12),
                  if (_metadataState.location != null ||
                      _metadataState.latitude != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        children: [
                          Icon(
                            Icons.location_on,
                            size: 16,
                            color: theme.colorScheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _buildLocationDisplayText(l10n),
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (_metadataState.weather != null)
                    Row(
                      children: [
                        Icon(
                          _getWeatherIcon(_metadataState.weather!),
                          size: 16,
                          color: theme.colorScheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          WeatherService.getLocalizedWeatherDescription(
                            AppLocalizations.of(context),
                            _metadataState.weather!,
                          ),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        if (_metadataState.temperature != null)
                          Text(
                            ' ${_metadataState.temperature}',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                ],

                // 编辑模式下无数据时的提示（只有真正编辑已保存的笔记时才显示）
                // initialQuote.id 不为空表示是已保存的笔记
                if (widget.initialQuote?.id != null &&
                    _metadataState.originalLocation == null &&
                    _metadataState.originalLatitude == null &&
                    _metadataState.originalWeather == null) ...[
                  const SizedBox(height: 8),
                  Text(
                    l10n.noteNoLocationWeatherInfo,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _buildLocationDisplayText(AppLocalizations l10n) {
    // 和笔记卡片同一套优先级：地点名（拼上行政区）> 行政区 > 坐标
    final display = LocationService.formatPoiForDisplay(
      _metadataState.poiName,
      _metadataState.location,
    );
    if (display.isNotEmpty) {
      return display;
    }

    if (_metadataState.latitude != null && _metadataState.longitude != null) {
      return LocationService.formatCoordinates(
          _metadataState.latitude, _metadataState.longitude);
    }

    return l10n.gettingLocationHint;
  }
}
