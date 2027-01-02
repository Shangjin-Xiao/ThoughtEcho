import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../gen_l10n/app_localizations.dart';
import '../services/location_service.dart';
import '../services/place_search_service.dart';
import '../theme/theme_style.dart';
import '../utils/app_logger.dart';
import '../widgets/app_empty_animation.dart';
import '../widgets/app_loading_view.dart';

/// 位置选择结果。
class LocationPickerResult {
  const LocationPickerResult({
    required this.latitude,
    required this.longitude,
    this.location,
    this.poiName,
  });

  final double latitude;
  final double longitude;

  /// 入库格式的行政区串 `国家,省份,城市,区县`；反查失败时为 null。
  final String? location;

  /// 用户选中的地点名（如"灵隐寺"、"科苑南路"）。
  /// 选了纯系统定位且无 POI 时为 null。
  final String? poiName;
}

/// 兼容别名：供旧引用平滑过渡
typedef MapPickerResult = LocationPickerResult;

/// 附近地点选择器（朋友圈模式，去除地图瓦片）。
///
/// 遵循真实发生地原则，不允许用户手工键入任意地名；
/// 第一项常驻设备当前定位，下方异步加载 5 公里范围内的周边候选 POI，
/// 支持滑动到底部分页加载。
class NearbyLocationPicker extends StatefulWidget {
  const NearbyLocationPicker({
    super.key,
    this.initialLatitude,
    this.initialLongitude,
    this.initialLocation,
    this.initialPoiName,
    this.placeSearchService,
    this.locationService,
  });

  final double? initialLatitude;
  final double? initialLongitude;
  final String? initialLocation;
  final String? initialPoiName;
  final PlaceSearchService? placeSearchService;
  final LocationService? locationService;

  @override
  State<NearbyLocationPicker> createState() => _NearbyLocationPickerState();
}

/// 兼容别名
typedef MapLocationPickerPage = NearbyLocationPicker;

/// 定位阶段状态机：就绪态由类型系统保证持有非空经纬度。
sealed class _LocationStage {
  const _LocationStage();
}

final class _LocationLoading extends _LocationStage {
  const _LocationLoading();
}

final class _LocationFailed extends _LocationStage {
  const _LocationFailed();
}

final class _LocationReady extends _LocationStage {
  const _LocationReady({
    required this.latitude,
    required this.longitude,
    this.locationString,
    this.poiName,
  });

  final double latitude;
  final double longitude;
  final String? locationString;
  final String? poiName;
}

/// 周边列表分页子状态：将正常空闲、加载中与分页失败显式隔离。
sealed class _NearbyPaginationState {
  const _NearbyPaginationState();
}

final class _NearbyPaginationIdle extends _NearbyPaginationState {
  const _NearbyPaginationIdle({required this.hasMore});

  final bool hasMore;
}

final class _NearbyPaginationLoadingMore extends _NearbyPaginationState {
  const _NearbyPaginationLoadingMore();
}

final class _NearbyPaginationFailed extends _NearbyPaginationState {
  const _NearbyPaginationFailed();
}

/// 周边候选地点列表状态机：首屏加载/首屏错误与已加载分页互不干扰。
sealed class _NearbyListState {
  const _NearbyListState();
}

final class _NearbyInitialLoading extends _NearbyListState {
  const _NearbyInitialLoading();
}

final class _NearbyInitialError extends _NearbyListState {
  const _NearbyInitialError();
}

final class _NearbyLoaded extends _NearbyListState {
  const _NearbyLoaded({
    required this.places,
    required this.nextOffset,
    required this.pagination,
  });

  final List<PlaceInfo> places;
  final int nextOffset;
  final _NearbyPaginationState pagination;
}

/// 关键词搜索阶段状态机。
sealed class _SearchState {
  const _SearchState();
}

final class _SearchIdle extends _SearchState {
  const _SearchIdle();
}

final class _SearchLoading extends _SearchState {
  const _SearchLoading();
}

final class _SearchError extends _SearchState {
  const _SearchError();
}

final class _SearchLoaded extends _SearchState {
  const _SearchLoaded(this.results);

  final List<PlaceInfo> results;
}

/// 选中态不变量：系统当前定位、候选 POI 与初始传入 POI 三者严格互斥。
sealed class _PickerSelection {
  const _PickerSelection();
}

final class _SystemLocationSelection extends _PickerSelection {
  const _SystemLocationSelection();
}

final class _CandidatePlaceSelection extends _PickerSelection {
  const _CandidatePlaceSelection(this.place);

  final PlaceInfo place;
}

final class _InitialPoiSelection extends _PickerSelection {
  const _InitialPoiSelection({
    required this.poiName,
    this.latitude,
    this.longitude,
  });

  final String poiName;
  final double? latitude;
  final double? longitude;
}

class _NearbyLocationPickerState extends State<NearbyLocationPicker> {
  LocationService? _locationService;
  late final PlaceSearchService _placeSearch;
  final ScrollController _scrollController = ScrollController();

  _LocationStage _locationStage = const _LocationLoading();

  bool _isConfirming = false;
  int _confirmEpoch = 0;

  _NearbyListState _nearbyListState = const _NearbyInitialLoading();
  int _placesEpoch = 0;

  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounceTimer;
  int _searchEpoch = 0;
  _SearchState _searchState = const _SearchIdle();

  static const int _pageSize = 20;

  late _PickerSelection _selection;
  Animation<double>? _routeAnimation;

  static bool _coordsMatch(
    double? aLat,
    double? aLng,
    double? bLat,
    double? bLng,
  ) {
    if (aLat == null || aLng == null || bLat == null || bLng == null) {
      return false;
    }
    return (aLat - bLat).abs() < 0.0001 && (aLng - bLng).abs() < 0.0001;
  }

  /// 仅供测试：在已有分页请求在途时主动触发刷新，验证代次竞态隔离。
  @visibleForTesting
  Future<void> debugRefreshNearbyPlacesForTest() =>
      _fetchNearbyPlaces(isLoadMore: false);

  /// 仅供测试：在定位未就绪场景下触发搜索输入变化，验证不会永久卡死在搜索中态。
  @visibleForTesting
  void debugOnSearchChangedForTest(String query) {
    _searchController.text = query;
    _onSearchChanged(query);
  }

  /// 仅供测试：在定位未就绪场景下触发搜索提交，验证早退复位行为。
  @visibleForTesting
  Future<void> debugExecuteSearchForTest(String query) => _executeSearch(query);

  /// 仅供测试：检查当前是否处于搜索加载中状态。
  @visibleForTesting
  bool get debugIsSearchingForTest => _searchState is _SearchLoading;

  /// 仅供测试：检查当前是否处于搜索错误状态。
  @visibleForTesting
  bool get debugIsSearchErrorForTest => _searchState is _SearchError;

  @override
  void initState() {
    super.initState();
    _placeSearch = widget.placeSearchService ?? NominatimPlaceSearchService();
    _scrollController.addListener(_onScroll);

    final trimmedInitialPoi = widget.initialPoiName?.trim();
    final hasInitialPoi =
        trimmedInitialPoi != null && trimmedInitialPoi.isNotEmpty;
    _selection = hasInitialPoi
        ? _InitialPoiSelection(
            poiName: trimmedInitialPoi,
            latitude: widget.initialLatitude,
            longitude: widget.initialLongitude,
          )
        : const _SystemLocationSelection();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _initServicesAndLoad();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final animation = ModalRoute.of(context)?.animation;
    if (_routeAnimation != animation) {
      _routeAnimation?.removeStatusListener(_onRouteAnimationStatusChanged);
      _routeAnimation = animation;
      _routeAnimation?.addStatusListener(_onRouteAnimationStatusChanged);
    }
  }

  void _onRouteAnimationStatusChanged(AnimationStatus status) {
    if (status == AnimationStatus.reverse ||
        status == AnimationStatus.dismissed) {
      _confirmEpoch++;
    }
  }

  bool get _isCurrentRouteActive {
    if (!mounted) return false;
    final route = ModalRoute.of(context);
    return route != null && route.isActive && route.isCurrent;
  }

  @override
  void dispose() {
    _searchDebounceTimer?.cancel();
    _searchController.dispose();
    _placesEpoch++;
    _searchEpoch++;
    _confirmEpoch++;
    _routeAnimation?.removeStatusListener(_onRouteAnimationStatusChanged);
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  void _initServicesAndLoad() {
    if (!mounted) return;
    try {
      _locationService = widget.locationService ??
          Provider.of<LocationService>(context, listen: false);
    } catch (_) {
      _locationService = widget.locationService ?? LocationService();
    }

    _locateDeviceAndFetchPlaces();
  }

  Future<void> _locateDeviceAndFetchPlaces() async {
    _placesEpoch++;
    setState(() {
      _locationStage = const _LocationLoading();
    });

    try {
      final locService = _locationService;
      if (locService == null) {
        _handleLocatingFallback();
        return;
      }

      final pos = await locService.getCurrentLocation(highAccuracy: true);
      if (!mounted) return;

      if (pos != null) {
        final fmt = locService.getFormattedLocation();
        _onDeviceLocationAcquired(
          _LocationReady(
            latitude: pos.latitude,
            longitude: pos.longitude,
            locationString: fmt.isNotEmpty ? fmt : null,
            poiName: locService.currentPoiName,
          ),
        );
      } else if (locService.currentPosition != null) {
        final cached = locService.currentPosition!;
        final fmt = locService.getFormattedLocation();
        _onDeviceLocationAcquired(
          _LocationReady(
            latitude: cached.latitude,
            longitude: cached.longitude,
            locationString: fmt.isNotEmpty ? fmt : null,
            poiName: locService.currentPoiName,
          ),
        );
      } else {
        _handleLocatingFallback();
      }
    } catch (e) {
      logDebug('获取当前设备位置失败: $e', source: 'NearbyLocationPicker');
      if (mounted) {
        _handleLocatingFallback();
      }
    }
  }

  void _handleLocatingFallback() {
    if (widget.initialLatitude != null && widget.initialLongitude != null) {
      _onDeviceLocationAcquired(
        _LocationReady(
          latitude: widget.initialLatitude!,
          longitude: widget.initialLongitude!,
          locationString: widget.initialLocation,
          poiName: _selection is _SystemLocationSelection
              ? widget.initialPoiName
              : null,
        ),
      );
    } else {
      setState(() {
        _locationStage = const _LocationFailed();
      });
    }
  }

  void _onDeviceLocationAcquired(_LocationReady ready) {
    var nextSelection = _selection;
    if (nextSelection
        case _InitialPoiSelection(
          :final poiName,
          :final latitude,
          :final longitude,
        )
        when ready.poiName != null &&
            poiName == ready.poiName &&
            _coordsMatch(
                latitude, longitude, ready.latitude, ready.longitude)) {
      nextSelection = const _SystemLocationSelection();
    }
    setState(() {
      _selection = nextSelection;
      _locationStage = ready;
    });
    _resolveAddressAndFetchPlaces(ready);
  }

  Future<void> _resolveAddressAndFetchPlaces(_LocationReady ready) async {
    // 若地址尚未就绪，尝试反查
    if (ready.locationString == null || ready.locationString!.isEmpty) {
      try {
        final rev = await _locationService?.reverseGeocodePoint(
          ready.latitude,
          ready.longitude,
        );
        if (mounted && rev != null && identical(_locationStage, ready)) {
          final resolvedPoiName =
              (ready.poiName == null || ready.poiName!.isEmpty) &&
                      rev['poi_name'] != null &&
                      rev['poi_name']!.trim().isNotEmpty
                  ? rev['poi_name']!.trim()
                  : ready.poiName;
          setState(() {
            _locationStage = _LocationReady(
              latitude: ready.latitude,
              longitude: ready.longitude,
              locationString: LocationService.buildStorageLocation(rev),
              poiName: resolvedPoiName,
            );
          });
        }
      } catch (e) {
        logDebug('反查地址失败（离线保存精确物理坐标）: $e', source: 'NearbyLocationPicker');
      }
    }

    if (!mounted) return;
    _fetchNearbyPlaces(isLoadMore: false);
  }

  void _onSearchChanged(String query) {
    _searchDebounceTimer?.cancel();
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      _searchEpoch++;
      setState(() {
        _searchState = const _SearchIdle();
      });
      return;
    }

    if (_locationStage is! _LocationReady) {
      _searchEpoch++;
      setState(() {
        _searchState = const _SearchError();
      });
      return;
    }

    _searchEpoch++;
    setState(() {
      _searchState = const _SearchLoading();
    });

    _searchDebounceTimer = Timer(const Duration(milliseconds: 400), () {
      _executeSearch(trimmed);
    });
  }

  Future<void> _executeSearch(String query) async {
    if (!mounted) return;
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      _searchDebounceTimer?.cancel();
      _searchEpoch++;
      setState(() {
        _searchState = const _SearchIdle();
      });
      return;
    }

    final location = _locationStage;
    if (location is! _LocationReady) {
      _searchDebounceTimer?.cancel();
      _searchEpoch++;
      setState(() {
        _searchState = const _SearchError();
      });
      return;
    }

    final epoch = ++_searchEpoch;
    setState(() {
      _searchState = const _SearchLoading();
    });

    try {
      final localeCode = Localizations.localeOf(context).languageCode;
      final results = await _placeSearch.searchNearby(
        location.latitude,
        location.longitude,
        query: trimmed,
        localeCode: localeCode,
      );
      if (!mounted ||
          epoch != _searchEpoch ||
          _searchController.text.trim() != trimmed) {
        return;
      }
      setState(() {
        _searchState = _SearchLoaded(List.unmodifiable(results));
      });
    } catch (e, stack) {
      logError(
        '搜索地点失败',
        error: e,
        stackTrace: stack,
        source: 'NearbyLocationPicker',
      );
      if (!mounted ||
          epoch != _searchEpoch ||
          _searchController.text.trim() != trimmed) {
        return;
      }
      setState(() {
        _searchState = const _SearchError();
      });
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final maxScroll = _scrollController.position.maxScrollExtent;
    final currentScroll = _scrollController.position.pixels;
    if (maxScroll - currentScroll <= 150) {
      if (_nearbyListState
          case _NearbyLoaded(
            pagination: _NearbyPaginationIdle(hasMore: true),
          )) {
        _fetchNearbyPlaces(isLoadMore: true);
      }
    }
  }

  Future<void> _fetchNearbyPlaces({
    required bool isLoadMore,
    bool isRetry = false,
  }) async {
    if (!mounted) return;
    final location = _locationStage;
    if (location is! _LocationReady) return;

    final int epoch;
    final int requestOffset;
    final List<PlaceInfo> basePlaces;

    if (isLoadMore) {
      final current = _nearbyListState;
      if (current is! _NearbyLoaded) return;
      final canLoadMore = switch (current.pagination) {
        _NearbyPaginationIdle(:final hasMore) => hasMore,
        _NearbyPaginationFailed() => isRetry,
        _NearbyPaginationLoadingMore() => false,
      };
      if (!canLoadMore) return;

      epoch = ++_placesEpoch;
      requestOffset = current.nextOffset;
      basePlaces = current.places;
      setState(() {
        _nearbyListState = _NearbyLoaded(
          places: current.places,
          nextOffset: current.nextOffset,
          pagination: const _NearbyPaginationLoadingMore(),
        );
      });
    } else {
      epoch = ++_placesEpoch;
      requestOffset = 0;
      basePlaces = const [];
      setState(() {
        _nearbyListState = const _NearbyInitialLoading();
      });
    }

    try {
      final localeCode = Localizations.localeOf(context).languageCode;

      final results = await _placeSearch.getNearbyPlaces(
        location.latitude,
        location.longitude,
        localeCode: localeCode,
        limit: _pageSize,
        offset: requestOffset,
      );

      if (!mounted || epoch != _placesEpoch) return;

      // 严格保证在 5 公里半径之内
      final validPlaces =
          results.where((p) => (p.distanceMeters ?? 0) <= 5000).toList();

      String placeKey(PlaceInfo p) =>
          '${p.name}|${p.latitude.toStringAsFixed(4)}|${p.longitude.toStringAsFixed(4)}';
      final existingKeys =
          isLoadMore ? basePlaces.map(placeKey).toSet() : <String>{};
      final List<PlaceInfo> newUnique = [];
      for (final p in validPlaces) {
        if (existingKeys.add(placeKey(p))) {
          newUnique.add(p);
        }
      }

      // 服务端按类别轮询返回（attraction/park/museum/…），页与页之间不是全局
      // 按距离排的。这里对已累积的候选做一次全局按距离升序，保证无搜索时的
      // 列表所见即远近；距离缺失的沉底。
      final mergedPlaces = <PlaceInfo>[
        if (isLoadMore) ...basePlaces,
        ...newUnique,
      ]..sort(
          (a, b) => (a.distanceMeters ?? double.infinity).compareTo(
            b.distanceMeters ?? double.infinity,
          ),
        );

      // 如果当前选中的是之前传入的 POI，在候选列表中定位对应条目（同时匹配名称与坐标容差，防止同名不同分店误选）
      var nextSelection = _selection;
      if (nextSelection
          case _InitialPoiSelection(
            :final poiName,
            :final latitude,
            :final longitude,
          )) {
        for (final p in mergedPlaces) {
          final matchesCoords =
              _coordsMatch(p.latitude, p.longitude, latitude, longitude);
          if (p.name == poiName && matchesCoords) {
            nextSelection = _CandidatePlaceSelection(p);
            break;
          }
        }
      }

      setState(() {
        _selection = nextSelection;
        _nearbyListState = _NearbyLoaded(
          places: List.unmodifiable(mergedPlaces),
          nextOffset: requestOffset + results.length,
          pagination: _NearbyPaginationIdle(hasMore: results.isNotEmpty),
        );
      });
    } catch (e, stack) {
      logError(
        '加载周边地点失败',
        error: e,
        stackTrace: stack,
        source: 'NearbyLocationPicker',
      );
      if (!mounted || epoch != _placesEpoch) return;
      setState(() {
        if (isLoadMore) {
          _nearbyListState = _NearbyLoaded(
            places: basePlaces,
            nextOffset: requestOffset,
            pagination: const _NearbyPaginationFailed(),
          );
        } else {
          _nearbyListState = const _NearbyInitialError();
        }
      });
    }
  }

  Future<void> _confirmSelection() async {
    if (_isConfirming) return;
    final location = _locationStage;
    if (location is! _LocationReady) return;
    final selection = _selection;
    final epoch = ++_confirmEpoch;
    setState(() {
      _isConfirming = true;
    });

    try {
      final LocationPickerResult result;
      switch (selection) {
        case _SystemLocationSelection():
          // 选中当前设备位置（所见即所得：保留系统定位/反查获取的最详细街道或 POI）
          result = LocationPickerResult(
            latitude: location.latitude,
            longitude: location.longitude,
            location: location.locationString,
            poiName: location.poiName,
          );
        case _InitialPoiSelection(
            :final poiName,
            :final latitude,
            :final longitude,
          ):
          // 未点选候选列表项（例如直接点击右上角确认）：
          // 保留传入的初始 POI 与坐标（包含初始坐标部分或全部为空的场景）。
          result = LocationPickerResult(
            latitude: widget.initialLatitude ?? latitude ?? location.latitude,
            longitude:
                widget.initialLongitude ?? longitude ?? location.longitude,
            location: widget.initialLocation,
            poiName: widget.initialPoiName ?? poiName,
          );
        case _CandidatePlaceSelection(:final place):
          // 用户点选了候选列表项（或已自动匹配为初始 POI 的候选地点）：
          // 仅在名称一致且坐标在容差范围内一致时，才视为确认初始 POI；
          // 若初始经纬度为空或坐标不匹配，候选点必须作为新选地点处理，重新解析行政区。
          final matchesInitial = widget.initialPoiName != null &&
              place.name == widget.initialPoiName &&
              _coordsMatch(
                place.latitude,
                place.longitude,
                widget.initialLatitude,
                widget.initialLongitude,
              );
          if (matchesInitial) {
            result = LocationPickerResult(
              latitude: widget.initialLatitude ?? location.latitude,
              longitude: widget.initialLongitude ?? location.longitude,
              location: widget.initialLocation,
              poiName: widget.initialPoiName,
            );
          } else {
            // 行政区必须为合规的四级结构串（国家,省份,城市,区县），不能直接保存街道门牌展示串。
            // 若与设备定位同坐标且设备行政区可用，复用设备行政区串；否则优先复用
            // 搜索响应自带的四级串（和列表副行同一份地址，不用再等一次在线反查，
            // 也不会存成另一条街）；两者都没有时尝试反查或设为 null，杜绝写入非标准格式。
            String? adminLocation;
            final deviceAdmin = _coordsMatch(
              place.latitude,
              place.longitude,
              location.latitude,
              location.longitude,
            )
                ? location.locationString
                : null;
            if (deviceAdmin != null && deviceAdmin.isNotEmpty) {
              adminLocation = deviceAdmin;
            } else if (place.storageLocation != null &&
                place.storageLocation!.trim().isNotEmpty) {
              adminLocation = place.storageLocation;
            } else if (_locationService != null) {
              try {
                final rev = await _locationService!
                    .reverseGeocodePoint(place.latitude, place.longitude);
                adminLocation = LocationService.buildStorageLocation(rev);
              } catch (_) {
                adminLocation = null;
              }
            }
            result = LocationPickerResult(
              latitude: place.latitude,
              longitude: place.longitude,
              location: adminLocation,
              poiName: place.name,
            );
          }
      }

      if (!mounted || epoch != _confirmEpoch || !_isCurrentRouteActive) {
        return;
      }
      Navigator.of(context).pop(result);
    } finally {
      if (mounted && epoch == _confirmEpoch) {
        setState(() {
          _isConfirming = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final isLocationReady = _locationStage is _LocationReady;

    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) {
          _confirmEpoch++;
        }
      },
      child: Scaffold(
        appBar: AppBar(
          leading: BackButton(
            onPressed: () {
              _confirmEpoch++;
              Navigator.maybePop(context);
            },
          ),
          title: Text(l10n.nearbyLocationTitle),
          actions: [
            IconButton(
              key: const ValueKey('nearby_picker_confirm_button'),
              icon: _isConfirming
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: AppInlineLoadingIndicator(size: 16),
                    )
                  : const Icon(Icons.check),
              tooltip: l10n.mapPickerConfirm,
              onPressed: (_isConfirming || !isLocationReady)
                  ? null
                  : _confirmSelection,
            ),
          ],
        ),
        body: _buildBody(theme, l10n),
      ),
    );
  }

  Widget _buildBody(ThemeData theme, AppLocalizations l10n) {
    final Widget content = switch (_locationStage) {
      _LocationLoading() => Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const AppInlineLoadingIndicator(),
              const SizedBox(height: 16),
              Text(
                l10n.gettingLocationHint,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      _LocationFailed() => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.location_off_outlined,
                  size: 48,
                  color: theme.colorScheme.error,
                ),
                const SizedBox(height: 16),
                Text(
                  l10n.locationServiceUnavailable,
                  style: theme.textTheme.titleMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: _locateDeviceAndFetchPlaces,
                  icon: const Icon(Icons.refresh),
                  label: Text(l10n.retry),
                ),
              ],
            ),
          ),
        ),
      final _LocationReady location => Column(
          children: [
            _buildSearchBar(theme, l10n),
            Expanded(
              child: _searchController.text.trim().isNotEmpty
                  ? _buildSearchResultsList(theme, l10n)
                  : _buildNearbyPlacesList(theme, l10n, location),
            ),
          ],
        ),
    };

    return AbsorbPointer(
      key: const ValueKey('nearby_picker_body_absorb_pointer'),
      absorbing: _isConfirming,
      child: content,
    );
  }

  Widget _buildSearchBar(ThemeData theme, AppLocalizations l10n) {
    final shapeTokens = AppShapeTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: TextField(
        controller: _searchController,
        style: theme.textTheme.bodyMedium,
        textInputAction: TextInputAction.search,
        onSubmitted: (value) {
          final trimmed = value.trim();
          if (trimmed.isNotEmpty) {
            _searchDebounceTimer?.cancel();
            _executeSearch(trimmed);
          }
        },
        decoration: InputDecoration(
          hintText: l10n.mapPickerSearchHint,
          hintStyle: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
          prefixIcon: Icon(
            Icons.search,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          suffixIcon: _searchController.text.isNotEmpty
              ? IconButton(
                  icon: const Icon(Icons.clear_rounded),
                  tooltip: l10n.clear,
                  onPressed: () {
                    _searchController.clear();
                    _onSearchChanged('');
                  },
                )
              : null,
          filled: true,
          fillColor: theme.colorScheme.surfaceContainerHigh,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 8,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(shapeTokens.inputRadius),
            borderSide: BorderSide.none,
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(shapeTokens.inputRadius),
            borderSide: BorderSide.none,
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(shapeTokens.inputRadius),
            borderSide: BorderSide(
              color: theme.colorScheme.primary,
              width: 1.5,
            ),
          ),
        ),
        onChanged: _onSearchChanged,
      ),
    );
  }

  Widget _buildSearchResultsList(ThemeData theme, AppLocalizations l10n) {
    return switch (_searchState) {
      _SearchIdle() => const SizedBox.shrink(),
      _SearchLoading() => Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const AppInlineLoadingIndicator(),
              const SizedBox(height: 16),
              Text(
                l10n.mapPickerSearching,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      _SearchError() => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.cloud_off_outlined,
                  size: 40,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(height: 12),
                Text(
                  l10n.onlinePlaceSearchUnavailable,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                TextButton(
                  onPressed: () =>
                      _executeSearch(_searchController.text.trim()),
                  child: Text(l10n.retry),
                ),
              ],
            ),
          ),
        ),
      _SearchLoaded(:final results) when results.isEmpty => Center(
          child: SingleChildScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const AppEmptyAnimation(width: 150),
                const SizedBox(height: 16),
                Text(
                  l10n.mapPickerNoResults,
                  style: theme.textTheme.titleMedium,
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      _SearchLoaded(:final results) => ListView.builder(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.symmetric(vertical: 8),
          itemCount: results.length,
          itemBuilder: (context, index) {
            final place = results[index];
            return _buildPlaceTile(theme, l10n, place);
          },
        ),
    };
  }

  Widget _buildNearbyPlacesList(
    ThemeData theme,
    AppLocalizations l10n,
    _LocationReady location,
  ) {
    return switch (_nearbyListState) {
      _NearbyInitialLoading() => ListView(
          controller: _scrollController,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            _buildSystemLocationTile(theme, l10n, location),
            const Padding(
              padding: EdgeInsets.all(16),
              child: Center(
                child: AppInlineLoadingIndicator(),
              ),
            ),
          ],
        ),
      _NearbyInitialError() => ListView(
          controller: _scrollController,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            _buildSystemLocationTile(theme, l10n, location),
            _buildErrorBanner(
              theme,
              l10n,
              onRetry: () => _fetchNearbyPlaces(isLoadMore: false),
            ),
          ],
        ),
      _NearbyLoaded(:final places, :final pagination) => ListView.builder(
          controller: _scrollController,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.symmetric(vertical: 8),
          itemCount: 1 +
              places.length +
              switch (pagination) {
                _NearbyPaginationIdle() => 0,
                _NearbyPaginationLoadingMore() => 1,
                _NearbyPaginationFailed() => 1,
              },
          itemBuilder: (context, index) {
            // 第 0 项：设备当前系统定位，永远可用
            if (index == 0) {
              return _buildSystemLocationTile(theme, l10n, location);
            }
            final placeIndex = index - 1;
            if (placeIndex < places.length) {
              return _buildPlaceTile(theme, l10n, places[placeIndex]);
            }
            return switch (pagination) {
              _NearbyPaginationLoadingMore() => const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(
                    child: AppInlineLoadingIndicator(),
                  ),
                ),
              _NearbyPaginationFailed() => _buildErrorBanner(
                  theme,
                  l10n,
                  key: const ValueKey('nearby_picker_load_more_error'),
                  onRetry: () => _fetchNearbyPlaces(
                    isLoadMore: true,
                    isRetry: true,
                  ),
                ),
              _NearbyPaginationIdle() => const SizedBox.shrink(),
            };
          },
        ),
    };
  }

  /// 第一项：设备当前系统定位
  Widget _buildSystemLocationTile(
    ThemeData theme,
    AppLocalizations l10n,
    _LocationReady location,
  ) {
    final isSystemSelected = _selection is _SystemLocationSelection;
    final String title;
    if (location.poiName != null && location.poiName!.isNotEmpty) {
      title = LocationService.formatPoiForDisplay(
        location.poiName,
        location.locationString,
      );
    } else if (location.locationString != null &&
        location.locationString!.isNotEmpty) {
      title = LocationService.formatLocationForDisplay(location.locationString);
    } else {
      title = LocationService.formatCoordinates(
        location.latitude,
        location.longitude,
        precision: 4,
      );
    }

    final String? subtitle;
    if (location.locationString != null &&
        location.locationString!.isNotEmpty) {
      subtitle = null;
    } else {
      subtitle = l10n.offlineCoordinates;
    }

    return ListTile(
      key: const ValueKey('nearby_picker_system_location_tile'),
      leading: Icon(
        Icons.my_location,
        color: isSystemSelected
            ? theme.colorScheme.primary
            : theme.colorScheme.onSurfaceVariant,
      ),
      title: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: subtitle != null
          ? Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            )
          : null,
      trailing: isSystemSelected
          ? Icon(Icons.check, color: theme.colorScheme.primary)
          : null,
      selected: isSystemSelected,
      onTap: _isConfirming
          ? null
          : () {
              setState(() {
                _selection = const _SystemLocationSelection();
              });
              _confirmSelection();
            },
    );
  }

  /// 在线地点服务故障提示（首屏与分页失败共用轻量重试横条）
  Widget _buildErrorBanner(
    ThemeData theme,
    AppLocalizations l10n, {
    required VoidCallback onRetry,
    Key? key,
  }) {
    return Container(
      key: key,
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
      ),
      child: Row(
        children: [
          Icon(
            Icons.cloud_off_outlined,
            size: 18,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              l10n.onlinePlaceSearchUnavailable,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          TextButton(
            onPressed: _isConfirming ? null : onRetry,
            child: Text(l10n.retry),
          ),
        ],
      ),
    );
  }

  /// 候选 POI 条目
  Widget _buildPlaceTile(
    ThemeData theme,
    AppLocalizations l10n,
    PlaceInfo place,
  ) {
    final selected = switch (_selection) {
      _CandidatePlaceSelection(place: final selectedPlace) =>
        selectedPlace == place,
      _SystemLocationSelection() || _InitialPoiSelection() => false,
    };
    final distance = _formatDistance(l10n, place.distanceMeters);

    return ListTile(
      leading: Icon(
        Icons.place_outlined,
        color: selected
            ? theme.colorScheme.primary
            : theme.colorScheme.onSurfaceVariant,
      ),
      title: Text(
        place.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: place.address != null
          ? Text(
              place.address!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            )
          : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (distance != null)
            Text(
              distance,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          if (selected) ...[
            const SizedBox(width: 8),
            Icon(Icons.check, color: theme.colorScheme.primary),
          ],
        ],
      ),
      selected: selected,
      onTap: _isConfirming
          ? null
          : () {
              setState(() {
                _selection = _CandidatePlaceSelection(place);
              });
              _confirmSelection();
            },
    );
  }

  String? _formatDistance(AppLocalizations l10n, double? meters) {
    if (meters == null) return null;
    if (meters < 1000) {
      return l10n.mapPickerDistanceMeters(meters.round().toString());
    }
    return l10n.mapPickerDistanceKilometers(
      (meters / 1000).toStringAsFixed(1),
    );
  }
}
