import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/pages/nearby_location_picker.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/place_search_service.dart';
import 'package:thoughtecho/services/unified_log_service.dart';
import 'package:thoughtecho/widgets/app_empty_animation.dart';
import 'package:thoughtecho/widgets/app_empty_view.dart';
import 'package:thoughtecho/widgets/app_loading_view.dart';

import '../../test_harness.dart';

Position _mockPosition(
        {double latitude = 39.9042, double longitude = 116.4074}) =>
    Position(
      longitude: longitude,
      latitude: latitude,
      timestamp: DateTime(2026, 1, 1),
      accuracy: 0.0,
      altitude: 0.0,
      altitudeAccuracy: 0.0,
      heading: 0.0,
      headingAccuracy: 0.0,
      speed: 0.0,
      speedAccuracy: 0.0,
    );

class _FakePlaceSearchService implements PlaceSearchService {
  _FakePlaceSearchService({
    this.places = const [],
    this.searchResults = const [],
    this.shouldThrow = false,
    this.searchShouldThrow = false,
    this.onGetNearbyPlaces,
  });

  List<PlaceInfo> places;
  List<PlaceInfo> searchResults;
  bool shouldThrow;
  bool searchShouldThrow;
  int callCount = 0;
  int searchCallCount = 0;
  String? lastSearchQuery;
  double? lastLatitude;
  double? lastLongitude;
  String? lastLocaleCode;
  final List<int> requestedOffsets = [];
  Future<List<PlaceInfo>> Function(int offset, int limit)? onGetNearbyPlaces;
  Future<List<PlaceInfo>> Function(String query)? onSearchNearby;

  @override
  Future<List<PlaceInfo>> getNearbyPlaces(
    double latitude,
    double longitude, {
    String? categoryOrKeyword,
    String? localeCode,
    int limit = 20,
    int offset = 0,
  }) async {
    callCount++;
    requestedOffsets.add(offset);
    if (shouldThrow) {
      throw Exception('Network connection failed');
    }
    if (onGetNearbyPlaces != null) {
      return onGetNearbyPlaces!(offset, limit);
    }
    return places;
  }

  @override
  Future<List<PlaceInfo>> searchNearby(
    double latitude,
    double longitude, {
    required String query,
    String? localeCode,
    int limit = 20,
    int offset = 0,
  }) async {
    searchCallCount++;
    lastSearchQuery = query;
    lastLatitude = latitude;
    lastLongitude = longitude;
    lastLocaleCode = localeCode;
    if (searchShouldThrow) {
      throw Exception('Search network failed');
    }
    if (onSearchNearby != null) {
      return onSearchNearby!(query);
    }
    return searchResults;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeLocationService extends ChangeNotifier implements LocationService {
  _FakeLocationService({
    Position? position,
    this.formattedLocation = '中国,北京市,北京市,东城区',
    this.poiName,
    this.reverseResult,
    this.onReverseGeocodePoint,
  }) : _position = position ?? _mockPosition();

  final Position? _position;
  final String formattedLocation;
  final String? poiName;
  final Map<String, String>? reverseResult;
  final Future<Map<String, String>?> Function(
      double latitude, double longitude)? onReverseGeocodePoint;
  bool? lastHighAccuracyRequested;

  @override
  Position? get currentPosition => _position;

  @override
  String? get currentPoiName => poiName;

  @override
  String? get district => '东城区';

  @override
  String? get city => '北京市';

  @override
  Future<Position?> getCurrentLocation({
    bool highAccuracy = false,
    bool skipPermissionRequest = false,
  }) async {
    lastHighAccuracyRequested = highAccuracy;
    return _position;
  }

  @override
  String getFormattedLocation() => formattedLocation;

  @override
  Future<Map<String, String>?> reverseGeocodePoint(
    double latitude,
    double longitude,
  ) async {
    if (onReverseGeocodePoint != null) {
      return onReverseGeocodePoint!(latitude, longitude);
    }
    return reverseResult;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _wrapPicker({
  required Widget child,
  bool disableAnimations = false,
}) {
  return MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('zh'),
    builder: (context, wrapped) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: disableAnimations,
      ),
      child: wrapped!,
    ),
    home: child,
  );
}

Future<void> _pumpPickerWithNavigation(
  WidgetTester tester, {
  required NearbyLocationPicker picker,
  void Function(LocationPickerResult? result)? onResult,
}) async {
  await tester.pumpWidget(MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('zh'),
    home: Builder(
      builder: (context) => TextButton(
        onPressed: () async {
          final res = await Navigator.of(context).push<LocationPickerResult>(
            MaterialPageRoute(builder: (_) => picker),
          );
          onResult?.call(res);
        },
        child: const Text('Open'),
      ),
    ),
  ));

  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await TestHarness.initialize();
  });

  tearDownAll(() {
    UnifiedLogService.instance.dispose();
  });

  testWidgets('朋友圈模式：渲染顶部搜索框，第一项常驻当前系统行政区位置', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final fakeSearch = _FakePlaceSearchService(places: [
      const PlaceInfo(
        name: '景山公园',
        latitude: 39.9242,
        longitude: 116.4014,
        address: '景山西街44号',
        distanceMeters: 800,
      ),
    ]);

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));

    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('所在位置'), findsOneWidget);

    expect(find.text('北京市·东城区'), findsOneWidget);
    expect(find.text('只记城市和区县，不记具体地点'), findsNothing);
    expect(find.byIcon(Icons.check), findsWidgets);

    expect(find.text('景山公园'), findsOneWidget);
    expect(find.text('景山西街44号'), findsOneWidget);
    expect(find.text('800 米'), findsOneWidget);
  });

  testWidgets('点击候选地点可返回选中的 POI 信息', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final candidatePlace = const PlaceInfo(
      name: '天安门广场',
      latitude: 39.9037,
      longitude: 116.3976,
      address: '东长安街',
      distanceMeters: 450,
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    await tester.tap(find.text('天安门广场'));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '天安门广场');
    expect(selectedResult!.latitude, candidatePlace.latitude);
    expect(selectedResult!.longitude, candidatePlace.longitude);
  });

  testWidgets('点击系统位置项所见即所得返回设备物理位置与行政区（不暗中注入 POI）',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final fakeSearch = _FakePlaceSearchService(places: []);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_system_location_tile')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, isNull);
    expect(selectedResult!.location, '中国,北京市,北京市,东城区');
    expect(selectedResult!.latitude, 39.9042);
    expect(selectedResult!.longitude, 116.4074);
  });

  testWidgets('系统定位含详细街道或 POI 时，第一项展示并返回该详细地名', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      poiName: '北京街道',
      formattedLocation: '中国,广东省,广州市,越秀区',
    );
    final fakeSearch = _FakePlaceSearchService(places: []);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    expect(find.textContaining('越秀区·北京街道'), findsOneWidget);

    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_system_location_tile')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '北京街道');
    expect(selectedResult!.location, '中国,广东省,广州市,越秀区');
  });

  testWidgets('在线地点服务不可用时，第一项仍然可用，且展示轻量重试横条', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final fakeSearch = _FakePlaceSearchService(shouldThrow: true);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    expect(find.text('在线地点服务不可用'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    expect(find.byKey(const ValueKey('nearby_picker_system_location_tile')),
        findsOneWidget);
    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_system_location_tile')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, isNull);
    expect(selectedResult!.latitude, 39.9042);
  });

  testWidgets('离线环境下反查为空时，第一项回退为精确经纬度物理坐标', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      formattedLocation: '',
      poiName: null,
      reverseResult: null,
    );
    final fakeSearch = _FakePlaceSearchService(shouldThrow: true);

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));

    await tester.pumpAndSettle();

    expect(find.text('离线坐标'), findsOneWidget);
    expect(find.textContaining('39.9042°N'), findsOneWidget);
  });

  testWidgets('传入已有 initialPoiName 时，第一项仍保留真实系统定位且未被覆盖，可点击切回系统位置',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final candidatePlace = const PlaceInfo(
      name: '天安门广场',
      latitude: 39.9037,
      longitude: 116.3976,
      address: '东长安街',
      distanceMeters: 450,
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: candidatePlace.latitude,
        initialLongitude: candidatePlace.longitude,
        initialLocation: '中国,北京市,北京市,东城区',
        initialPoiName: '天安门广场',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    expect(find.byKey(const ValueKey('nearby_picker_system_location_tile')),
        findsOneWidget);
    expect(find.text('天安门广场'), findsOneWidget);

    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_system_location_tile')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, isNull);
    expect(selectedResult!.location, '中国,北京市,北京市,东城区');
    expect(selectedResult!.latitude, 39.9042);
    expect(selectedResult!.longitude, 116.4074);
  });

  testWidgets('选点器进入时向系统请求 highAccuracy: true 高精度定位',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final fakeSearch = _FakePlaceSearchService(places: []);

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    expect(fakeLoc.lastHighAccuracyRequested, isTrue);
  });

  testWidgets('顶部搜索栏支持输入实时搜索 POI，防抖触发 searchNearby 并展示搜索结果，点击可确认',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    const searchResultPlace = PlaceInfo(
      name: '奥林匹克森林公园',
      latitude: 40.0182,
      longitude: 116.3920,
      address: '科荟路33号',
      distanceMeters: 12500,
    );
    final fakeSearch = _FakePlaceSearchService(
      places: [
        const PlaceInfo(
          name: '近处普通地点',
          latitude: 39.9050,
          longitude: 116.4080,
        ),
      ],
      searchResults: [searchResultPlace],
    );

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    expect(find.text('近处普通地点'), findsOneWidget);

    // 输入搜索词
    await tester.enterText(find.byType(TextField), '奥森');
    await tester.pump(const Duration(milliseconds: 200));
    // 防抖中，尚未触发 searchNearby
    expect(fakeSearch.searchCallCount, equals(0));

    // 超过防抖间隔 400ms
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(fakeSearch.searchCallCount, equals(1));
    expect(fakeSearch.lastSearchQuery, equals('奥森'));
    expect(fakeSearch.lastLatitude, equals(39.9042));
    expect(fakeSearch.lastLongitude, equals(116.4074));
    expect(find.text('奥林匹克森林公园'), findsOneWidget);

    // 点选搜索结果并确认返回
    await tester.tap(find.text('奥林匹克森林公园'));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '奥林匹克森林公园');
    expect(selectedResult!.latitude, searchResultPlace.latitude);
    expect(selectedResult!.longitude, searchResultPlace.longitude);
  });

  testWidgets('清空搜索框后恢复周边 POI 列表与系统定位项', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    const searchResultPlace = PlaceInfo(
      name: '远方美术馆',
      latitude: 40.0000,
      longitude: 116.5000,
    );
    final fakeSearch = _FakePlaceSearchService(
      places: [
        const PlaceInfo(
          name: '常驻周边地点',
          latitude: 39.9050,
          longitude: 116.4080,
        ),
      ],
      searchResults: [searchResultPlace],
    );

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('常驻周边地点'), findsOneWidget);

    // 输入搜索关键词并等待触发
    await tester.enterText(find.byType(TextField), '美术馆');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    expect(find.text('远方美术馆'), findsOneWidget);
    expect(find.text('常驻周边地点'), findsNothing);

    // 点击清除按钮
    await tester.tap(find.byIcon(Icons.clear_rounded));
    await tester.pumpAndSettle();

    expect(find.text('常驻周边地点'), findsOneWidget);
    expect(find.byKey(const ValueKey('nearby_picker_system_location_tile')),
        findsOneWidget);
  });

  testWidgets('搜索失败时展示错误提示，点击重试可重新请求', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final fakeSearch = _FakePlaceSearchService(
      searchShouldThrow: true,
      searchResults: [
        const PlaceInfo(
          name: '故宫角楼',
          latitude: 39.9200,
          longitude: 116.4000,
        ),
      ],
    );

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '角楼');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.cloud_off_outlined), findsOneWidget);
    expect(find.text('在线地点服务不可用'), findsOneWidget);

    // 恢复服务并点击重试
    fakeSearch.searchShouldThrow = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.text('故宫角楼'), findsOneWidget);
  });

  testWidgets('搜索无匹配结果时展示 AppEmptyAnimation 与 mapPickerNoResults 提示',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final fakeSearch = _FakePlaceSearchService(
      places: [
        const PlaceInfo(
          name: '常驻周边地点',
          latitude: 39.9050,
          longitude: 116.4080,
        ),
      ],
      searchResults: [],
    );

    await tester.pumpWidget(_wrapPicker(
      disableAnimations: true,
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '火星基地');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    expect(find.byType(AppEmptyAnimation), findsOneWidget);
    expect(find.byType(AppEmptyView), findsNothing);
    expect(find.text('没有找到相关地点'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('短视口下搜索地点无结果不发生溢出', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 420);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final fakeLoc = _FakeLocationService();
    final fakeSearch = _FakePlaceSearchService(searchResults: []);

    await tester.pumpWidget(_wrapPicker(
      disableAnimations: true,
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '火星基地');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    expect(find.byType(AppEmptyAnimation), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('键盘提交 searchAction 立即触发搜索，无需等待 400ms 防抖延迟',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final fakeSearch = _FakePlaceSearchService(
      searchResults: [
        const PlaceInfo(
          name: '立即搜索结果',
          latitude: 39.9100,
          longitude: 116.4100,
        ),
      ],
    );

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '立即');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    await tester.pumpAndSettle();

    expect(fakeSearch.searchCallCount, equals(1));
    expect(fakeSearch.lastSearchQuery, equals('立即'));
    expect(find.text('立即搜索结果'), findsOneWidget);
  });

  testWidgets('连续输入不同搜索词时，旧请求返回不覆盖新请求结果', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final completer1 = Completer<List<PlaceInfo>>();
    final completer2 = Completer<List<PlaceInfo>>();

    final fakeSearch = _FakePlaceSearchService();
    fakeSearch.onSearchNearby = (query) {
      if (query == '旧词') return completer1.future;
      if (query == '新词') return completer2.future;
      return Future.value([]);
    };

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    // 输入旧词并触发
    await tester.enterText(find.byType(TextField), '旧词');
    await tester.pump(const Duration(milliseconds: 500));

    // 立即输入新词并触发
    await tester.enterText(find.byType(TextField), '新词');
    await tester.pump(const Duration(milliseconds: 500));

    // 让新词先返回
    completer2.complete([
      const PlaceInfo(
        name: '新词命中地点',
        latitude: 39.9200,
        longitude: 116.4200,
      ),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('新词命中地点'), findsOneWidget);

    // 旧词慢速返回，不应覆盖新词结果
    completer1.complete([
      const PlaceInfo(
        name: '旧词命中地点',
        latitude: 39.9100,
        longitude: 116.4100,
      ),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('新词命中地点'), findsOneWidget);
    expect(find.text('旧词命中地点'), findsNothing);
  });

  testWidgets('滑动列表到底部触发 getNearbyPlaces 分页加载更多', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final page1 = List.generate(
      20,
      (i) => PlaceInfo(
        name: '地点 $i',
        latitude: 39.9000 + (i * 0.001),
        longitude: 116.4000 + (i * 0.001),
        address: '测试街道 $i 号',
        distanceMeters: 100 + i * 10,
      ),
    );
    final page2 = List.generate(
      5,
      (i) => PlaceInfo(
        name: '次页地点 $i',
        latitude: 39.9500 + (i * 0.001),
        longitude: 116.4500 + (i * 0.001),
        address: '次页街道 $i 号',
        distanceMeters: 500 + i * 10,
      ),
    );

    final fakeSearch = _FakePlaceSearchService(
      onGetNearbyPlaces: (offset, limit) async {
        if (offset == 0) return page1;
        return page2;
      },
    );

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    expect(fakeSearch.callCount, 1);
    expect(fakeSearch.requestedOffsets, [0]);
    expect(find.text('地点 0'), findsOneWidget);
    expect(find.text('次页地点 0'), findsNothing);

    await tester.drag(find.byType(ListView), const Offset(0, -1500));
    await tester.pumpAndSettle();

    expect(fakeSearch.callCount, 2);
    expect(fakeSearch.requestedOffsets, [0, 20]);

    await tester.scrollUntilVisible(
      find.text('次页地点 0'),
      100,
      scrollable: find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      ),
    );
    expect(find.text('次页地点 0'), findsOneWidget);
  });

  testWidgets('在线地点服务故障时点击错误横幅重试按钮重新拉取', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final fakeSearch = _FakePlaceSearchService(shouldThrow: true);

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('在线地点服务不可用'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(fakeSearch.callCount, 1);

    fakeSearch.shouldThrow = false;
    fakeSearch.places = [
      const PlaceInfo(
        name: '景山公园',
        latitude: 39.9242,
        longitude: 116.4014,
        address: '景山西街44号',
        distanceMeters: 800,
      ),
    ];

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(fakeSearch.callCount, 2);
    expect(find.text('在线地点服务不可用'), findsNothing);
    expect(find.text('景山公园'), findsOneWidget);
  });

  testWidgets('保留初始 POI（无论是否在候选列表中）时，点击确认统一返回初始位置与坐标',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    // 候选列表包含 initialPoiName
    final candidatePlace = const PlaceInfo(
      name: '天安门广场',
      latitude: 39.9037,
      longitude: 116.3976,
      address: '东长安街16号',
      distanceMeters: 450,
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: 39.9037,
        initialLongitude: 116.3976,
        initialLocation: '初始区县地址',
        initialPoiName: '天安门广场',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 点击右上角确认按钮（此时天安门广场自动匹配为选中国项）
    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_confirm_button')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '天安门广场');
    expect(selectedResult!.location, '初始区县地址');
    expect(selectedResult!.latitude, 39.9037);
    expect(selectedResult!.longitude, 116.3976);
  });

  testWidgets('候选地点未出现在列表中时，点击确认仍统一返回初始位置与坐标', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final fakeSearch = _FakePlaceSearchService(places: []);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: 39.9037,
        initialLongitude: 116.3976,
        initialLocation: '初始区县地址',
        initialPoiName: '天安门广场',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 点击右上角确认按钮
    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_confirm_button')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '天安门广场');
    expect(selectedResult!.location, '初始区县地址');
    expect(selectedResult!.latitude, 39.9037);
    expect(selectedResult!.longitude, 116.3976);
  });

  testWidgets('点选候选 POI 时，若同坐标复用设备四级行政区', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
      formattedLocation: '中国,北京市,北京市,东城区',
    );
    final candidatePlace = const PlaceInfo(
      name: '故宫角楼',
      latitude: 39.9042,
      longitude: 116.4074,
      address: '景山前街4号',
      distanceMeters: 50,
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    await tester.tap(find.text('故宫角楼'));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '故宫角楼');
    expect(selectedResult!.location, '中国,北京市,北京市,东城区');
    expect(selectedResult!.latitude, 39.9042);
    expect(selectedResult!.longitude, 116.4074);
  });

  testWidgets('点选候选 POI 时，不同坐标尝试反查四级行政区（反查成功）', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
      formattedLocation: '中国,北京市,北京市,东城区',
      reverseResult: {
        'country': '中国',
        'province': '北京市',
        'city': '北京市',
        'district': '西城区',
      },
    );
    final candidatePlace = const PlaceInfo(
      name: '景山公园',
      latitude: 39.9242,
      longitude: 116.4014,
      address: '景山西街44号',
      distanceMeters: 800,
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    await tester.tap(find.text('景山公园'));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '景山公园');
    expect(selectedResult!.location, '中国,北京市,北京市,西城区');
    expect(selectedResult!.latitude, 39.9242);
    expect(selectedResult!.longitude, 116.4014);
  });

  testWidgets('点选候选 POI 时，不同坐标反查失败返回 null，不写入非规范的街道门牌串',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
      formattedLocation: '中国,北京市,北京市,东城区',
      reverseResult: null,
    );
    final candidatePlace = const PlaceInfo(
      name: '景山公园',
      latitude: 39.9242,
      longitude: 116.4014,
      address: '景山西街44号',
      distanceMeters: 800,
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    await tester.tap(find.text('景山公园'));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '景山公园');
    expect(selectedResult!.location, isNull,
        reason: '反查失败返回 null，不写入非规范的街道门牌串 place.address');
    expect(selectedResult!.latitude, 39.9242);
    expect(selectedResult!.longitude, 116.4014);
  });

  testWidgets('实时定位反查失败时，不回退为 widget.initialLocation，避免绑定错误旧地址',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      formattedLocation: '',
      poiName: null,
      reverseResult: null,
    );
    final fakeSearch = _FakePlaceSearchService(places: []);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: 31.2304,
        initialLongitude: 121.4737,
        initialLocation: '上海市黄浦区',
        initialPoiName: '人民广场',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 点击系统位置项（北京坐标，反查为空）
    await tester.tap(find.text('离线坐标'));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    // 应该使用设备定位结果，不应该回退为旧的「上海市黄浦区」
    expect(selectedResult!.location, isNot(equals('上海市黄浦区')));
    expect(selectedResult!.latitude, 39.9042);
    expect(selectedResult!.longitude, 116.4074);
  });

  testWidgets('候选 POI 反查未完成期间，锁定状态生效，并发二次点选或确认按钮被禁用',
      (WidgetTester tester) async {
    final reverseCompleter = Completer<Map<String, String>?>();
    int reverseCallCount = 0;

    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
      formattedLocation: '中国,北京市,北京市,东城区',
      onReverseGeocodePoint: (lat, lon) async {
        reverseCallCount++;
        return reverseCompleter.future;
      },
    );

    const placeA = PlaceInfo(
      name: '景山公园',
      latitude: 39.9242,
      longitude: 116.4014,
      address: '景山西街44号',
      distanceMeters: 800,
    );
    const placeB = PlaceInfo(
      name: '北海公园',
      latitude: 39.9280,
      longitude: 116.3880,
      address: '文津街1号',
      distanceMeters: 1200,
    );
    final fakeSearch = _FakePlaceSearchService(places: [placeA, placeB]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 1. 点选候选地点 A，触发反查
    await tester.tap(find.text('景山公园'));
    // 渲染一帧使 setState 生效
    await tester.pump();

    // 验证反查被触发
    expect(reverseCallCount, equals(1));

    // 验证 _isConfirming 处于激活状态：
    // - AbsorbPointer 处于 absorbing 状态
    final absorbPointer = tester.widget<AbsorbPointer>(
      find.byKey(const ValueKey('nearby_picker_body_absorb_pointer')),
    );
    expect(absorbPointer.absorbing, isTrue);

    // - AppBar 确认按钮处于禁用状态，且展示 AppInlineLoadingIndicator
    final confirmButton = tester.widget<IconButton>(
      find.byKey(const ValueKey('nearby_picker_confirm_button')),
    );
    expect(confirmButton.onPressed, isNull);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('nearby_picker_confirm_button')),
        matching: find.byType(AppInlineLoadingIndicator),
      ),
      findsOneWidget,
    );

    // 2. 在反查等待期间，尝试并发二次点选地点 B 和系统定位项，以及点击 AppBar 确认按钮
    await tester.tap(find.text('北海公园'), warnIfMissed: false);
    await tester.pump();

    await tester.tap(
      find.byKey(const ValueKey('nearby_picker_system_location_tile')),
      warnIfMissed: false,
    );
    await tester.pump();

    await tester.tap(
      find.byKey(const ValueKey('nearby_picker_confirm_button')),
      warnIfMissed: false,
    );
    await tester.pump();

    // 确认反查调用依然只有 1 次，没有发起新的并发反查
    expect(reverseCallCount, equals(1));
    // 页面尚未 pop
    expect(selectedResult, isNull);

    // 3. 完成首次反查
    reverseCompleter.complete({
      'country': '中国',
      'province': '北京市',
      'city': '北京市',
      'district': '西城区',
    });
    await tester.pumpAndSettle();

    // 4. 验证成功返回地点 A 的结果，没有被并发点选干扰
    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, equals('景山公园'));
    expect(selectedResult!.location, equals('中国,北京市,北京市,西城区'));
    expect(selectedResult!.latitude, equals(placeA.latitude));
    expect(selectedResult!.longitude, equals(placeA.longitude));
  });

  testWidgets('候选 POI 反查未完成期间，页面被主动关闭（unmount），反查完成时不抛出异常且不二次 pop',
      (WidgetTester tester) async {
    final reverseCompleter = Completer<Map<String, String>?>();

    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
      formattedLocation: '中国,北京市,北京市,东城区',
      onReverseGeocodePoint: (lat, lon) async => reverseCompleter.future,
    );

    const placeA = PlaceInfo(
      name: '景山公园',
      latitude: 39.9242,
      longitude: 116.4014,
      address: '景山西街44号',
      distanceMeters: 800,
    );
    final fakeSearch = _FakePlaceSearchService(places: [placeA]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 1. 点选候选地点 A，触发异步反查
    await tester.tap(find.text('景山公园'));
    await tester.pump();

    // 2. 模拟用户直接点击系统返回键或导航关闭页面
    Navigator.of(tester.element(find.byType(NearbyLocationPicker))).pop();
    await tester.pumpAndSettle();

    // 此时页面已关闭退出
    expect(find.byType(NearbyLocationPicker), findsNothing);
    expect(selectedResult, isNull);

    // 3. 此时异步反查才返回结果，验证不会出现 unmounted setState 或对上一级路由二次 pop
    reverseCompleter.complete({
      'country': '中国',
      'province': '北京市',
      'city': '北京市',
      'district': '西城区',
    });
    await tester.pumpAndSettle();

    // 结果依然为 null，且无任何异常抛出
    expect(selectedResult, isNull);
  });

  testWidgets('候选 POI 反查未完成期间，路由开始退出（动画期间尚未完全 unmount），反查完成时不误 pop 上级路由',
      (WidgetTester tester) async {
    final reverseCompleter = Completer<Map<String, String>?>();

    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
      formattedLocation: '中国,北京市,北京市,东城区',
      onReverseGeocodePoint: (lat, lon) async => reverseCompleter.future,
    );

    const placeA = PlaceInfo(
      name: '景山公园',
      latitude: 39.9242,
      longitude: 116.4014,
      address: '景山西街44号',
      distanceMeters: 800,
    );
    final fakeSearch = _FakePlaceSearchService(places: [placeA]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 1. 点选候选地点 A，触发异步反查
    await tester.tap(find.text('景山公园'));
    await tester.pump();

    // 2. 模拟用户点击返回键开始退出路由
    await tester.tap(find.byType(BackButton));
    // 渲染一帧使退出动画启动，此时路由正在退出，但 State 依然处于 mounted 状态
    await tester.pump();
    expect(find.byType(NearbyLocationPicker), findsOneWidget);

    // 3. 在退出动画进行期间，反查才异步返回结果
    reverseCompleter.complete({
      'country': '中国',
      'province': '北京市',
      'city': '北京市',
      'district': '西城区',
    });
    await tester.pump();

    // 4. 等待动画完全结束，退出完成
    await tester.pumpAndSettle();

    // 验证选择器页面已退出，且父级页面（包含 Open 按钮）依然存在，没有被误 pop 掉
    expect(find.byType(NearbyLocationPicker), findsNothing);
    expect(find.text('Open'), findsOneWidget);
    expect(selectedResult, isNull);
  });

  testWidgets('返回候选地点少于 pageSize 但非空时，hasMore 保持为 true；返回空列表后终止翻页',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final firstPage = List.generate(
      15,
      (i) => PlaceInfo(
        name: '地点$i',
        latitude: 39.9042 + i * 0.001,
        longitude: 116.4074 + i * 0.001,
        distanceMeters: 500 + i * 10,
      ),
    );

    // 第一次调用返回 15 项（小于 pageSize 20，但内容产生足够滚动距离），第二次调用返回空列表
    final fakeSearch = _FakePlaceSearchService(
      onGetNearbyPlaces: (offset, limit) async {
        if (offset == 0) {
          return firstPage;
        }
        return [];
      },
    );

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    );

    expect(find.text('地点0'), findsOneWidget);

    // 1. 模拟触底滚动触发加载更多（验证 hasMore 保持为 true）
    final scrollFinder = find.byType(ListView);
    await tester.drag(scrollFinder, const Offset(0, -1000));
    await tester.pumpAndSettle();

    // 验证第二次请求被发起，且 offset 准确递增为 15
    expect(fakeSearch.callCount, 2);
    expect(fakeSearch.requestedOffsets, [0, 15]);

    // 2. 再次尝试触底滚动，验证因收到空列表导致 hasMore 翻为 false，不再发起第三次请求
    await tester.drag(scrollFinder, const Offset(0, -1000));
    await tester.pumpAndSettle();

    expect(fakeSearch.callCount, 2);
    expect(fakeSearch.requestedOffsets, [0, 15]);
  });

  testWidgets('候选列表中存在多个同名不同坐标 POI 时，初始选中项仅严格匹配同名且同坐标的候选地点',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    const branchA = PlaceInfo(
      name: '星巴克',
      latitude: 39.9100,
      longitude: 116.4000,
      distanceMeters: 200,
    );
    const branchB = PlaceInfo(
      name: '星巴克',
      latitude: 39.9200,
      longitude: 116.4100,
      distanceMeters: 800,
    );
    final fakeSearch = _FakePlaceSearchService(places: [branchA, branchB]);

    LocationPickerResult? selectedResult;

    // 传入的初始 POI 为 branchB 的坐标
    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: branchB.latitude,
        initialLongitude: branchB.longitude,
        initialPoiName: '星巴克',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 点击右上角确认按钮
    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_confirm_button')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '星巴克');
    expect(selectedResult!.latitude, branchB.latitude);
    expect(selectedResult!.longitude, branchB.longitude);
  });

  testWidgets('候选 POI 与初始坐标存在微小浮点误差（< 0.0001）时，确认保留原始行政区地址串',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    // 候选列表项与传入的初始坐标存在 0.00005 偏差
    const candidatePlace = PlaceInfo(
      name: '故宫博物院',
      latitude: 39.91635,
      longitude: 116.39715,
      distanceMeters: 50,
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: 39.9163,
        initialLongitude: 116.3971,
        initialLocation: '中国,北京市,北京市,东城区',
        initialPoiName: '故宫博物院',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 点击右上角确认按钮
    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_confirm_button')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '故宫博物院');
    // 验证保留了原始行政区，没有被作为新地点重新反查为 null
    expect(selectedResult!.location, '中国,北京市,北京市,东城区');
    expect(selectedResult!.latitude, 39.9163);
    expect(selectedResult!.longitude, 116.3971);
  });

  testWidgets('初始 POI 坐标为空时，点选列表中同名候选 POI 重新反查行政区而不复用旧地址',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      reverseResult: {
        'country': '中国',
        'province': '上海市',
        'city': '上海市',
        'district': '黄浦区',
      },
    );
    const candidatePlace = PlaceInfo(
      name: '同名地标',
      latitude: 31.2304,
      longitude: 121.4737,
      distanceMeters: 100,
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: null,
        initialLongitude: null,
        initialLocation: '中国,北京市,北京市,东城区',
        initialPoiName: '同名地标',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 点击候选列表中的「同名地标」
    await tester.tap(find.text('同名地标'));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '同名地标');
    // 验证重新反查解析了上海市的行政区，而不是错误地复用旧的北京市东城区
    expect(selectedResult!.location, '中国,上海市,上海市,黄浦区');
    expect(selectedResult!.latitude, 31.2304);
    expect(selectedResult!.longitude, 121.4737);
  });

  testWidgets('初始 POI 坐标为空时，未点选候选直接点击确认仍保留原始初始地址与 POI',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
    );
    const candidatePlace = PlaceInfo(
      name: '同名地标',
      latitude: 31.2304,
      longitude: 121.4737,
      distanceMeters: 100,
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: null,
        initialLongitude: null,
        initialLocation: '中国,北京市,北京市,东城区',
        initialPoiName: '同名地标',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 直接点击右上角确认按钮（未点选候选列表项）
    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_confirm_button')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '同名地标');
    // 保留原始初始地址
    expect(selectedResult!.location, '中国,北京市,北京市,东城区');
  });

  testWidgets('仅传入初始经度或纬度之一且与设备同名时，不误判定为系统当前位置', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
      formattedLocation: '系统设备地址',
      poiName: '故宫博物院',
    );
    final fakeSearch = _FakePlaceSearchService(places: []);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: null,
        initialLongitude: 116.3971,
        initialLocation: '中国,北京市,北京市,东城区',
        initialPoiName: '故宫博物院',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 点击右上角确认按钮（未点选系统位置，保持原初始 POI）
    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_confirm_button')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '故宫博物院');
    // 保留原始初始地址，而不是被误判为系统位置（系统地址为「系统设备地址」）
    expect(selectedResult!.location, '中国,北京市,北京市,东城区');
    // 保留原本传入的经度，而不是被覆盖为系统设备经度 116.4074
    expect(selectedResult!.longitude, 116.3971);
  });

  testWidgets('初始经纬度均为空且与设备同名时，不误判定为系统当前位置', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
      formattedLocation: '系统设备地址',
      poiName: '故宫博物院',
    );
    final fakeSearch = _FakePlaceSearchService(places: []);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: null,
        initialLongitude: null,
        initialLocation: '中国,北京市,北京市,东城区',
        initialPoiName: '故宫博物院',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    // 点击右上角确认按钮（未点选系统位置，保持原初始 POI）
    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_confirm_button')));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '故宫博物院');
    // 验证保留原始初始地址，而不是被误判为系统位置覆盖为「系统设备地址」
    expect(selectedResult!.location, '中国,北京市,北京市,东城区');
  });

  testWidgets('点选自带四级串的候选时直接复用，不再二次反查', (WidgetTester tester) async {
    var reverseCalls = 0;
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
      formattedLocation: '中国,北京市,北京市,东城区',
      onReverseGeocodePoint: (lat, lng) async {
        reverseCalls++;
        return {
          'country': '中国',
          'province': '北京市',
          'city': '北京市',
          'district': '不该出现的区',
        };
      },
    );
    // 候选坐标与设备不同：旧逻辑会走反查并转圈等待。
    const candidatePlace = PlaceInfo(
      name: '景山公园',
      latitude: 39.9242,
      longitude: 116.4014,
      address: '景山西街44号',
      distanceMeters: 800,
      storageLocation: '中国,北京市,北京市,西城区',
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    await tester.tap(find.text('景山公园'));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '景山公园');
    expect(selectedResult!.location, '中国,北京市,北京市,西城区');
    expect(reverseCalls, 0, reason: '自带四级串时不应再触发反查等待');
  });

  testWidgets('跨类别分页累积后按距离全局排序', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService();
    final farPage = List.generate(
      20,
      (i) => PlaceInfo(
        name: '远处地点 $i',
        latitude: 39.9400 + (i * 0.0001),
        longitude: 116.4074,
        address: '远街 $i 号',
        distanceMeters: 4000 + i * 10,
      ),
    );
    const nearPlace = PlaceInfo(
      name: '近处公园',
      latitude: 39.9052,
      longitude: 116.4074,
      address: '近街1号',
      distanceMeters: 100,
    );
    final fakeSearch = _FakePlaceSearchService(
      onGetNearbyPlaces: (offset, limit) async {
        if (offset == 0) return farPage;
        return [nearPlace];
      },
    );

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('远处地点 0'), findsOneWidget);
    expect(find.text('近处公园'), findsNothing);

    await tester.drag(find.byType(ListView), const Offset(0, -1500));
    await tester.pumpAndSettle();
    // 回到顶部再比较两者上下关系
    await tester.drag(find.byType(ListView), const Offset(0, 1500));
    await tester.pumpAndSettle();

    expect(find.text('近处公园'), findsOneWidget);
    expect(find.text('远处地点 0'), findsOneWidget);
    final nearDy = tester.getTopLeft(find.text('近处公园')).dy;
    final farDy = tester.getTopLeft(find.text('远处地点 0')).dy;
    expect(nearDy, lessThan(farDy), reason: '近处候选应排在远处候选之前');
  });

  testWidgets('同坐标但设备行政区为空时，回退自带四级串而不是 null', (WidgetTester tester) async {
    var reverseCalls = 0;
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 39.9042, longitude: 116.4074),
      formattedLocation: '',
      onReverseGeocodePoint: (lat, lng) async {
        reverseCalls++;
        return null;
      },
    );
    const candidatePlace = PlaceInfo(
      name: '故宫角楼',
      latitude: 39.9042,
      longitude: 116.4074,
      address: '景山前街4号',
      distanceMeters: 50,
      storageLocation: '中国,北京市,北京市,东城区',
    );
    final fakeSearch = _FakePlaceSearchService(places: [candidatePlace]);

    LocationPickerResult? selectedResult;

    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => selectedResult = res,
    );

    await tester.tap(find.text('故宫角楼'));
    await tester.pumpAndSettle();

    expect(selectedResult, isNotNull);
    expect(selectedResult!.poiName, '故宫角楼');
    expect(selectedResult!.location, '中国,北京市,北京市,东城区');
    // 设备地址为空时初始化会有一次设备反查；点选确认不得再发起第二次
    expect(reverseCalls, 1);
  });

  testWidgets('分页失败不触发滚动请求风暴，底部展示重试并在点击后恢复加载', (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 30.0000, longitude: 120.0000),
      formattedLocation: '示例国,示例省,示例市,示例区',
    );
    final page1 = List.generate(
      20,
      (i) => PlaceInfo(
        name: 'MockPOI-$i',
        latitude: 30.0000 + (i * 0.0005),
        longitude: 120.0000 + (i * 0.0005),
        address: '示例街道 $i 号',
        distanceMeters: 100 + i * 20,
      ),
    );
    final page2 = [
      const PlaceInfo(
        name: 'MockPOI-Page2-0',
        latitude: 30.0200,
        longitude: 120.0200,
        address: '示例二期街道 1 号',
        distanceMeters: 900,
      ),
    ];

    var failPage2 = true;
    final fakeSearch = _FakePlaceSearchService(
      onGetNearbyPlaces: (offset, limit) async {
        if (offset == 0) return page1;
        if (failPage2) {
          throw Exception('Page 2 network error');
        }
        return page2;
      },
    );

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    expect(fakeSearch.callCount, 1);
    expect(fakeSearch.requestedOffsets, [0]);

    // 首次滑到底部触发第 2 页加载并失败
    await tester.drag(find.byType(ListView), const Offset(0, -2000));
    await tester.pumpAndSettle();

    expect(fakeSearch.callCount, 2);
    expect(fakeSearch.requestedOffsets, [0, 20]);

    // 继续滚动到底部使底部重试横条可见，同时验证多次向下滑动不会触发请求风暴
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('nearby_picker_load_more_error')),
      200,
      scrollable: find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      ),
    );
    expect(
      find.byKey(const ValueKey('nearby_picker_load_more_error')),
      findsOneWidget,
    );

    for (var i = 0; i < 4; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -800));
      await tester.pumpAndSettle();
    }
    expect(fakeSearch.callCount, 2);
    expect(fakeSearch.requestedOffsets, [0, 20]);

    // 恢复网络并点击底部重试按钮
    failPage2 = false;
    final retryFinder = find.descendant(
      of: find.byKey(const ValueKey('nearby_picker_load_more_error')),
      matching: find.text('重试'),
    );
    await tester.ensureVisible(retryFinder);
    await tester.tap(retryFinder);
    await tester.pumpAndSettle();

    expect(fakeSearch.callCount, 3);
    expect(fakeSearch.requestedOffsets, [0, 20, 20]);
    expect(
      find.byKey(const ValueKey('nearby_picker_load_more_error')),
      findsNothing,
    );

    await tester.scrollUntilVisible(
      find.text('MockPOI-Page2-0'),
      100,
      scrollable: find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      ),
    );
    expect(find.text('MockPOI-Page2-0'), findsOneWidget);
  });

  testWidgets('刷新与分页并发竞态隔离：旧代次响应被丢弃，列表排序与 nextOffset 以最新代次为准',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 30.0000, longitude: 120.0000),
      formattedLocation: '示例国,示例省,示例市,示例区',
    );
    final initPage = List.generate(
      20,
      (i) => PlaceInfo(
        name: 'MockPOI-Init-$i',
        latitude: 30.0000 + (i * 0.0005),
        longitude: 120.0000 + (i * 0.0005),
        distanceMeters: 500 + i * 10,
      ),
    );
    // 刷新结果故意包含乱序距离与首屏同名同坐标条目，验证刷新路径排序与去重顺序
    final freshPage = <PlaceInfo>[
      const PlaceInfo(
        name: 'MockPOI-Init-0',
        latitude: 30.0000,
        longitude: 120.0000,
        distanceMeters: 200,
      ),
      const PlaceInfo(
        name: 'MockPOI-Fresh-Near',
        latitude: 30.0010,
        longitude: 120.0010,
        distanceMeters: 120,
      ),
      ...List.generate(
        18,
        (i) => PlaceInfo(
          name: 'MockPOI-Fresh-$i',
          latitude: 30.0100 + (i * 0.0005),
          longitude: 120.0100 + (i * 0.0005),
          distanceMeters: 300 + i * 15,
        ),
      ),
    ];

    final stalePage2Completer = Completer<List<PlaceInfo>>();
    final refreshCompleter = Completer<List<PlaceInfo>>();
    final stalePage2AfterRefreshCompleter = Completer<List<PlaceInfo>>();

    var callIndex = 0;
    final fakeSearch = _FakePlaceSearchService(
      onGetNearbyPlaces: (offset, limit) {
        callIndex++;
        if (callIndex == 1) {
          return Future.value(initPage);
        }
        if (callIndex == 2) {
          // 第一次分页请求（将在刷新开始后晚到）
          return stalePage2Completer.future;
        }
        if (callIndex == 3) {
          // 刷新请求
          return refreshCompleter.future;
        }
        if (callIndex == 4) {
          // 刷新完成后的新一轮分页请求
          return stalePage2AfterRefreshCompleter.future;
        }
        return Future.value(const []);
      },
    );

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    expect(fakeSearch.requestedOffsets, [0]);

    // 1. 滑动到底部发起在途分页请求（offset=20）
    await tester.drag(find.byType(ListView), const Offset(0, -2000));
    await tester.pump();
    expect(fakeSearch.callCount, 2);
    expect(fakeSearch.requestedOffsets, [0, 20]);

    // 2. 分页尚未返回时触发刷新（offset=0）
    final dynamic state = tester.state(find.byType(NearbyLocationPicker));
    unawaited(state.debugRefreshNearbyPlacesForTest() as Future<void>);
    await tester.pump();
    expect(fakeSearch.callCount, 3);
    expect(fakeSearch.requestedOffsets, [0, 20, 0]);

    // 3. 旧分页响应先返回：必须被 _placesEpoch 丢弃，且不得提前解锁滚动加载
    stalePage2Completer.complete(const [
      PlaceInfo(
        name: 'MockPOI-Stale-Page2',
        latitude: 30.0001,
        longitude: 120.0001,
        distanceMeters: 50,
      ),
    ]);
    await tester.pump();
    expect(find.text('MockPOI-Stale-Page2'), findsNothing);
    expect(find.byType(AppInlineLoadingIndicator), findsOneWidget);

    // 4. 新刷新响应返回：列表内容、排序与去重以最新代次为准
    refreshCompleter.complete(freshPage);
    await tester.pumpAndSettle();

    expect(find.text('MockPOI-Stale-Page2'), findsNothing);
    expect(find.text('MockPOI-Fresh-Near'), findsOneWidget);
    expect(find.text('MockPOI-Init-0'), findsOneWidget);
    final nearDy = tester.getTopLeft(find.text('MockPOI-Fresh-Near')).dy;
    final init0Dy = tester.getTopLeft(find.text('MockPOI-Init-0')).dy;
    expect(nearDy, lessThan(init0Dy), reason: '刷新后列表应按距离升序排列');

    // 5. 再次滑到底部：验证 nextOffset 严格按最新刷新结果计数（20），发起第 4 次请求
    await tester.drag(find.byType(ListView), const Offset(0, -2500));
    await tester.pump();
    expect(fakeSearch.callCount, 4);
    expect(fakeSearch.requestedOffsets, [0, 20, 0, 20]);

    // 清理未完成的 Completer 并在反向交错（刷新先回、旧分页后回）中验证不污染
    final secondRefreshCompleter = Completer<List<PlaceInfo>>();
    fakeSearch.onGetNearbyPlaces = (offset, limit) {
      return secondRefreshCompleter.future;
    };
    unawaited(state.debugRefreshNearbyPlacesForTest() as Future<void>);
    await tester.pump();

    secondRefreshCompleter.complete(const [
      PlaceInfo(
        name: 'MockPOI-Latest-Only',
        latitude: 30.0020,
        longitude: 120.0020,
        distanceMeters: 150,
      ),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('MockPOI-Latest-Only'), findsOneWidget);

    // 第 4 次旧分页在最新刷新完成后才返回，必须被丢弃
    stalePage2AfterRefreshCompleter.complete(const [
      PlaceInfo(
        name: 'MockPOI-Late-Ghost',
        latitude: 30.0025,
        longitude: 120.0025,
        distanceMeters: 60,
      ),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('MockPOI-Latest-Only'), findsOneWidget);
    expect(find.text('MockPOI-Late-Ghost'), findsNothing);
  });

  testWidgets('定位缺失时搜索早退不永久卡死在搜索中态，定位恢复后可正常搜索', (WidgetTester tester) async {
    final fakeLoc = _MutableLocationService();
    final fakeSearch = _FakePlaceSearchService(
      searchResults: const [
        PlaceInfo(
          name: 'MockPOI-SearchHit',
          latitude: 30.0030,
          longitude: 120.0030,
          address: '示例搜索街道 8 号',
          distanceMeters: 220,
        ),
      ],
    );

    await tester.pumpWidget(_wrapPicker(
      child: NearbyLocationPicker(
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
    ));
    await tester.pumpAndSettle();

    // 定位失败且无初始坐标，进入失败界面
    expect(find.text('重试'), findsOneWidget);

    // 在定位未就绪状态下触发搜索输入与防抖、以及直接提交搜索，均不得卡死在搜索中态
    final dynamic state = tester.state(find.byType(NearbyLocationPicker));
    state.debugOnSearchChangedForTest('MockKeyword');
    await tester.pump(const Duration(milliseconds: 500));

    expect(state.debugIsSearchingForTest, isFalse);
    expect(state.debugIsSearchErrorForTest, isTrue);
    expect(fakeSearch.searchCallCount, 0);
    expect(find.text('正在搜索地点...'), findsNothing);

    await (state.debugExecuteSearchForTest('MockKeyword') as Future<void>);
    await tester.pump();
    expect(state.debugIsSearchingForTest, isFalse);
    expect(state.debugIsSearchErrorForTest, isTrue);
    expect(fakeSearch.searchCallCount, 0);

    // 清空关键词可正常复位为空闲态
    state.debugOnSearchChangedForTest('');
    await tester.pump();
    expect(state.debugIsSearchingForTest, isFalse);
    expect(state.debugIsSearchErrorForTest, isFalse);

    // 定位恢复后点击重试，进入就绪态并正常完成搜索
    fakeLoc.position = _mockPosition(latitude: 30.0000, longitude: 120.0000);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'MockKeyword');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    expect(fakeSearch.searchCallCount, 1);
    expect(find.text('MockPOI-SearchHit'), findsOneWidget);
  });

  testWidgets('选中态互斥与初始 POI 匹配不变量：自动匹配、切回系统定位与点选候选路径一致',
      (WidgetTester tester) async {
    final fakeLoc = _FakeLocationService(
      position: _mockPosition(latitude: 30.0000, longitude: 120.0000),
      formattedLocation: '示例国,示例省,示例市,示例区',
    );
    const matchedInitialPlace = PlaceInfo(
      name: 'MockPOI-Initial',
      latitude: 30.0010,
      longitude: 120.0010,
      address: '示例初始街道 1 号',
      distanceMeters: 150,
    );
    const otherPlace = PlaceInfo(
      name: 'MockPOI-Other',
      latitude: 30.0020,
      longitude: 120.0020,
      address: '示例候选街道 2 号',
      distanceMeters: 300,
      storageLocation: '示例国,示例省,示例市,示例新区',
    );
    final fakeSearch = _FakePlaceSearchService(
      places: const [matchedInitialPlace, otherPlace],
    );

    // 场景 A：初始 POI 自动匹配候选列表项，系统定位项与其它候选保持未选中，直接确认保留初始信息
    LocationPickerResult? resultA;
    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: 30.0010,
        initialLongitude: 120.0010,
        initialLocation: '示例国,示例省,示例市,示例区',
        initialPoiName: 'MockPOI-Initial',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => resultA = res,
    );

    final systemTile = tester.widget<ListTile>(
      find.byKey(const ValueKey('nearby_picker_system_location_tile')),
    );
    final initialTile = tester.widget<ListTile>(
      find.ancestor(
        of: find.text('MockPOI-Initial'),
        matching: find.byType(ListTile),
      ),
    );
    final otherTile = tester.widget<ListTile>(
      find.ancestor(
        of: find.text('MockPOI-Other'),
        matching: find.byType(ListTile),
      ),
    );
    expect(systemTile.selected, isFalse);
    expect(initialTile.selected, isTrue);
    expect(otherTile.selected, isFalse);

    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_confirm_button')));
    await tester.pumpAndSettle();

    expect(resultA, isNotNull);
    expect(resultA!.poiName, 'MockPOI-Initial');
    expect(resultA!.location, '示例国,示例省,示例市,示例区');
    expect(resultA!.latitude, 30.0010);
    expect(resultA!.longitude, 120.0010);

    // 场景 B：点选另一候选 POI，互斥切换并返回候选信息
    LocationPickerResult? resultB;
    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: 30.0010,
        initialLongitude: 120.0010,
        initialLocation: '示例国,示例省,示例市,示例区',
        initialPoiName: 'MockPOI-Initial',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => resultB = res,
    );

    await tester.tap(find.text('MockPOI-Other'));
    await tester.pumpAndSettle();

    expect(resultB, isNotNull);
    expect(resultB!.poiName, 'MockPOI-Other');
    expect(resultB!.location, '示例国,示例省,示例市,示例新区');
    expect(resultB!.latitude, 30.0020);
    expect(resultB!.longitude, 120.0020);

    // 场景 C：点击第一项切回系统定位，返回设备坐标且不残留初始 POI
    LocationPickerResult? resultC;
    await _pumpPickerWithNavigation(
      tester,
      picker: NearbyLocationPicker(
        initialLatitude: 30.0010,
        initialLongitude: 120.0010,
        initialLocation: '示例国,示例省,示例市,示例区',
        initialPoiName: 'MockPOI-Initial',
        locationService: fakeLoc,
        placeSearchService: fakeSearch,
      ),
      onResult: (res) => resultC = res,
    );

    await tester
        .tap(find.byKey(const ValueKey('nearby_picker_system_location_tile')));
    await tester.pumpAndSettle();

    expect(resultC, isNotNull);
    expect(resultC!.poiName, isNull);
    expect(resultC!.location, '示例国,示例省,示例市,示例区');
    expect(resultC!.latitude, 30.0000);
    expect(resultC!.longitude, 120.0000);
  });
}

class _MutableLocationService extends ChangeNotifier
    implements LocationService {
  Position? position;
  String formattedLocation = '示例国,示例省,示例市,示例区';

  @override
  Position? get currentPosition => position;

  @override
  String? get currentPoiName => null;

  @override
  Future<Position?> getCurrentLocation({
    bool highAccuracy = false,
    bool skipPermissionRequest = false,
  }) async {
    return position;
  }

  @override
  String getFormattedLocation() => formattedLocation;

  @override
  Future<Map<String, String>?> reverseGeocodePoint(
    double latitude,
    double longitude,
  ) async =>
      null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
