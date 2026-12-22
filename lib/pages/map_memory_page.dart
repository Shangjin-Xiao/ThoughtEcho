import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_marker_cluster/flutter_map_marker_cluster.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';

import '../gen_l10n/app_localizations.dart';
import '../models/note_tag.dart';
import '../models/quote_map_point.dart';
import '../models/quote_model.dart';
import '../models/thoughter_entry.dart';
import '../services/database_service.dart';
import '../services/location_service.dart';
import '../utils/app_logger.dart';
import '../utils/aptabase_helper.dart';
import '../widgets/app_error_view.dart';
import '../widgets/app_loading_view.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/map/osm_map_layers.dart';
import '../widgets/quote_item_widget.dart';
import 'note_full_editor_page.dart';
import 'thoughter_page.dart';

part 'map_memory/map_memory_sheet.dart';

/// 地图回忆：把所有带坐标的笔记摆在一张地图上。
///
/// 和 [MapLocationPickerPage] 的分工：选点页是「给这条笔记打一个地点」的工具，
/// 这里是纯浏览——不筛时间、不筛标签，永远显示全部足迹，缩小时靠聚合。
class MapMemoryPage extends StatefulWidget {
  const MapMemoryPage({super.key});

  @override
  State<MapMemoryPage> createState() => _MapMemoryPageState();
}

class _MapMemoryPageState extends State<MapMemoryPage> {
  /// 一条笔记都没有、又拿不到设备位置时的兜底中心。
  static const LatLng _fallbackCenter = LatLng(39.9042, 116.4074);
  static const double _emptyStateZoom = 11;

  /// 全局总览时最多放大到这一级。
  ///
  /// 所有笔记都在同一个街区时，不设上限会一路推到街道级，看着像"只有一条"；
  /// 停在城市级才看得出这是一片足迹。
  static const double _overviewMaxZoom = 14;

  static const EdgeInsets _overviewPadding = EdgeInsets.all(48);

  /// 取景框每个方向的最小跨度（度）：零跨度遇上小于 padding 的视口时，
  /// flutter_map 会算出 NaN 缩放。
  static const double _minOverviewSpan = 0.005;

  final MapController _mapController = MapController();

  List<QuoteMapPoint> _points = const [];
  List<Marker> _cachedMarkers = const [];
  CameraFit? _initialCameraFit;
  Map<String, NoteTag> _tagMap = const {};
  bool _initialLoading = true;
  bool _hasLoadedOnce = false;
  bool _failed = false;

  int _loadGeneration = 0;

  /// 没有任何坐标笔记时，地图落在设备位置附近，而不是给一张空的世界地图。
  LatLng? _deviceCenter;

  @override
  void initState() {
    super.initState();
    AptabaseHelper.trackPageView('map_memory');
    _load();
  }

  @override
  void dispose() {
    _mapController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    final database = context.read<DatabaseService>();
    final locationService = context.read<LocationService>();
    if (mounted && !_hasLoadedOnce && (!_initialLoading || _failed)) {
      setState(() {
        _initialLoading = true;
        _failed = false;
      });
    }

    try {
      final points = await database.getQuotesWithCoordinates();
      final tags = _tagMap.isEmpty ? await database.getTags() : null;

      // 一条坐标笔记都没有时才去问设备位置——有足迹的话地图按足迹取景，
      // 多问一次没有意义。
      final deviceCenter = points.isEmpty && _deviceCenter == null
          ? await _resolveDeviceCenter(locationService)
          : null;

      if (!mounted || generation != _loadGeneration) return;
      final markers = List<Marker>.unmodifiable(points.map(_buildMarker));
      setState(() {
        _points = points;
        _cachedMarkers = markers;
        if (!_hasLoadedOnce && points.isNotEmpty) {
          _initialCameraFit = _overviewFit(points);
        }
        if (tags != null) {
          _tagMap = {for (final tag in tags) tag.id: tag};
        }
        if (deviceCenter != null) {
          _deviceCenter = deviceCenter;
        }
        _hasLoadedOnce = true;
        _initialLoading = false;
        _failed = false;
      });
    } catch (e, stack) {
      logError(
        '加载地图回忆数据失败',
        error: e,
        stackTrace: stack,
        source: 'MapMemoryPage',
      );
      if (!mounted || generation != _loadGeneration) return;
      if (_hasLoadedOnce) {
        AppSnackBar.error(
          context,
          AppLocalizations.of(context).mapMemoryLoadFailed,
        );
        return;
      }
      setState(() {
        _initialLoading = false;
        _failed = true;
      });
    }
  }

  /// 空状态下地图落在哪儿。
  ///
  /// 缓存里没有位置时补取一次：[LocationService.getCurrentLocation] 只
  /// `checkPermission` 不 `requestPermission`，所以这里不会凭空弹权限框，
  /// 没授权就返回 null，落到兜底中心。
  ///
  /// 取不到位置不算这一页加载失败——地图照样能看，所以异常在这里就地咽下，
  /// 不往上抛去触发错误态。
  Future<LatLng?> _resolveDeviceCenter(LocationService locationService) async {
    try {
      final position =
          locationService.currentPosition ??
          await locationService.getCurrentLocation(highAccuracy: false);
      if (position == null) return null;
      return LatLng(position.latitude, position.longitude);
    } catch (e) {
      logDebug('地图空状态取设备位置失败: $e', source: 'MapMemoryPage');
      return null;
    }
  }

  /// 回到「看得见全部足迹」的取景。
  void _fitAllPoints() {
    if (_points.isEmpty) return;
    _mapController.fitCamera(_overviewFit(_points));
  }

  static CameraFit _overviewFit(List<QuoteMapPoint> points) {
    final bounds = LatLngBounds.fromPoints(
      points.map(_toLatLng).toList(growable: false),
    );
    final centerLat = (bounds.north + bounds.south) / 2;
    final centerLon = (bounds.east + bounds.west) / 2;
    final halfLat = math.max(bounds.north - bounds.south, _minOverviewSpan) / 2;
    final halfLon = math.max(bounds.east - bounds.west, _minOverviewSpan) / 2;
    return CameraFit.bounds(
      bounds: LatLngBounds.unsafe(
        north: math.min(centerLat + halfLat, 90.0),
        south: math.max(centerLat - halfLat, -90.0),
        east: math.min(centerLon + halfLon, 180.0),
        west: math.max(centerLon - halfLon, -180.0),
      ),
      padding: _overviewPadding,
      maxZoom: _overviewMaxZoom,
    );
  }

  static LatLng _toLatLng(QuoteMapPoint point) =>
      LatLng(point.latitude, point.longitude);

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(title: Text(l10n.exploreMapMemory)),
      body: _buildBody(theme, l10n),
      floatingActionButton: _points.isEmpty || _initialLoading || _failed
          ? null
          : FloatingActionButton(
              tooltip: l10n.mapMemoryResetView,
              onPressed: _fitAllPoints,
              child: const Icon(Icons.zoom_out_map),
            ),
    );
  }

  Widget _buildBody(ThemeData theme, AppLocalizations l10n) {
    if (_initialLoading) return const AppLoadingView();
    if (_failed) {
      return AppErrorView(text: l10n.mapMemoryLoadFailed, onRetry: _load);
    }

    return Stack(
      children: [
        RepaintBoundary(child: _buildMap(theme)),
        Positioned(
          left: 16,
          right: 16,
          top: 16,
          child: _buildHintCard(theme, l10n),
        ),
      ],
    );
  }

  Widget _buildMap(ThemeData theme) {
    return FlutterMap(
      mapController: _mapController,
      options: MapOptions(
        // 有足迹就按足迹取景，进来第一眼就是"我去过这些地方"。
        initialCameraFit: _initialCameraFit,
        initialCenter: _deviceCenter ?? _fallbackCenter,
        initialZoom: _emptyStateZoom,
        minZoom: 1.0,
        maxZoom: 18.5,
        backgroundColor: theme.colorScheme.surfaceContainerLow,
      ),
      children: [
        OsmMapLayers.tiles(context),
        if (_cachedMarkers.isNotEmpty)
          MarkerClusterLayerWidget(
            options: MarkerClusterLayerOptions(
              showPolygon: false,
              markers: _cachedMarkers,
              size: const Size(44, 44),
              maxClusterRadius: 48,
              padding: _overviewPadding,
              // 聚合展开的动画就是「放大相册」的那个手感，保持默认即可
              builder: (context, markers) =>
                  _buildClusterBadge(context, markers.length),
            ),
          ),
        OsmMapLayers.attribution(context),
      ],
    );
  }

  Marker _buildMarker(QuoteMapPoint point) {
    return Marker(
      key: ValueKey(point.id),
      point: _toLatLng(point),
      width: 36,
      height: 36,
      child: GestureDetector(
        onTap: () => _openNoteSheet(point.id),
        child: const _MapPin(child: Icon(Icons.edit_note, size: 20)),
      ),
    );
  }

  Widget _buildClusterBadge(BuildContext context, int count) {
    final theme = Theme.of(context);
    return _MapPin(
      child: Text(
        '$count',
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.onPrimary,
        ),
      ),
    );
  }

  Widget _buildHintCard(ThemeData theme, AppLocalizations l10n) {
    final hasPoints = _points.isNotEmpty;

    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Icon(
              hasPoints ? Icons.map_outlined : Icons.explore_outlined,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                hasPoints
                    ? l10n.mapMemoryPlaceCount(_points.length)
                    : l10n.mapMemoryEmptyHint,
                style: theme.textTheme.bodyMedium,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 地图上的标记底座：一个描边的实心圆。
///
/// marker 和 cluster 用同一个底座，缩放时聚合泡展开成单点不会换一副长相。
/// 描边取 surface，让标记在深浅不一的瓦片上都能从底图里跳出来。
class _MapPin extends StatelessWidget {
  const _MapPin({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.primary,
        shape: BoxShape.circle,
        border: Border.all(color: colorScheme.surface, width: 2),
        boxShadow: [
          BoxShadow(
            color: colorScheme.shadow.withValues(alpha: 0.24),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: IconTheme.merge(
        data: IconThemeData(color: colorScheme.onPrimary),
        child: Center(child: child),
      ),
    );
  }
}
