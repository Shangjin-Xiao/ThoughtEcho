// ignore_for_file: depend_on_referenced_packages

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:geocoding_platform_interface/geocoding_platform_interface.dart';
import 'package:geolocator_platform_interface/geolocator_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:thoughtecho/services/local_geocoding_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/network_service.dart';
import 'package:thoughtecho/utils/http_response.dart';

class _FakeNetworkService implements NetworkService {
  final Map<String, Duration> delays;
  final Map<String, String> responses;

  _FakeNetworkService({
    required this.delays,
    required this.responses,
  });

  @override
  Future<HttpResponse> get(
    String url, {
    Map<String, String>? headers,
    int? timeoutSeconds,
  }) async {
    for (final entry in delays.entries) {
      if (url.contains(entry.key)) {
        await Future.delayed(entry.value);
        final body = responses[entry.key] ?? '[]';
        return HttpResponse(body, 200);
      }
    }
    return HttpResponse('[]', 200);
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SlowMockGeocodingPlatform extends GeocodingPlatform
    with MockPlatformInterfaceMixin {
  final Duration delay;
  _SlowMockGeocodingPlatform(this.delay);

  @override
  Future<void> setLocaleIdentifier(String localeIdentifier) async {
    if (delay > Duration.zero) await Future.delayed(delay);
  }

  @override
  Future<List<Placemark>> placemarkFromCoordinates(
    double latitude,
    double longitude, {
    String? localeIdentifier,
  }) async {
    if (delay > Duration.zero) await Future.delayed(delay);
    return [
      Placemark(
        name: '故宫博物院',
        locality: '北京市',
        subLocality: '东城区',
      ),
    ];
  }
}

void main() {
  group('LocationService Tests', () {
    late LocationService locationService;

    setUp(() {
      locationService = LocationService();
    });

    test('should create LocationService instance', () {
      expect(locationService, isNotNull);
    });

    test('should have basic functionality', () {
      expect(() => locationService.toString(), returnsNormally);
    });

    test('zh display should not append 市 for ward-style city names', () {
      locationService.currentLocaleCode = 'zh';
      locationService.parseLocationString('日本,东京,新宿区,');

      expect(locationService.getDisplayLocation(), '东京·新宿区');
    });

    test('zh display should keep latin ward names without 市 suffix', () {
      locationService.currentLocaleCode = 'zh';
      locationService.parseLocationString('Japan,Kanagawa,Naka ward,');

      expect(locationService.getDisplayLocation(), 'Kanagawa·Naka ward');
    });

    test('zh display should prefer province and city style output', () {
      locationService.currentLocaleCode = 'zh';
      locationService.parseLocationString('中国,浙江省,杭州,');

      expect(locationService.getDisplayLocation(), '浙江省·杭州市');
    });

    test('LocalGeocodingService 超时时安全中断并返回 null，不挂起队列', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      GeocodingPlatform? original;
      try {
        original = GeocodingPlatform.instance;
      } catch (_) {
        original = null;
      }

      try {
        // 设置慢速平台实例（200ms），强行触发 20ms 超时
        GeocodingPlatform.instance =
            _SlowMockGeocodingPlatform(const Duration(milliseconds: 200));

        final result = await LocalGeocodingService.getAddressFromCoordinates(
          39.9042,
          116.4074,
          bypassCache: true,
          timeout: const Duration(milliseconds: 20),
        );

        // 验证超时安全返回 null，不抛异常
        expect(result, isNull);

        // 验证队列未被挂起：后续正常任务可继续执行
        GeocodingPlatform.instance = _SlowMockGeocodingPlatform(Duration.zero);
        final normalResult =
            await LocalGeocodingService.getAddressFromCoordinates(
          39.9042,
          116.4074,
          bypassCache: true,
          timeout: const Duration(seconds: 1),
        );
        expect(normalResult, isNotNull);
        expect(normalResult!['city'], '北京市');
      } finally {
        if (original != null) {
          GeocodingPlatform.instance = original;
        }
      }
    });
  });

  group('LocationService Search Concurrency Tests', () {
    late LocationService locationService;

    setUp(() {
      locationService = LocationService();
      NetworkService.instanceForTesting = _FakeNetworkService(
        delays: {
          'slow_city': const Duration(milliseconds: 100),
          'fast_city': const Duration(milliseconds: 10),
        },
        responses: {
          'slow_city': '''
[
  {
    "name": "Slow City",
    "lat": 1.0,
    "lon": 1.0,
    "address": {
      "country": "CountryA",
      "city": "Slow City"
    }
  }
]
''',
          'fast_city': '''
[
  {
    "name": "Fast City",
    "lat": 2.0,
    "lon": 2.0,
    "address": {
      "country": "CountryB",
      "city": "Fast City"
    }
  }
]
''',
        },
      );
    });

    tearDown(() {
      NetworkService.instanceForTesting = null;
    });

    test('searchCity 乱序返回时，高延迟旧请求结果不应覆盖最新结果', () async {
      int notifyCount = 0;
      locationService.addListener(() => notifyCount++);

      final futureSlow = locationService.searchCity('slow_city');
      expect(locationService.isSearching, isTrue);

      await Future.delayed(const Duration(milliseconds: 5));

      final futureFast = locationService.searchCity('fast_city');
      expect(locationService.isSearching, isTrue);

      await futureFast;

      expect(locationService.searchResults.length, 1);
      expect(locationService.searchResults.first.name, 'Fast City');
      expect(locationService.isSearching, isFalse);
      final countAfterFast = notifyCount;

      await futureSlow;

      // 过期旧请求返回后，结果不应被覆盖，状态与通知次数应保持不变
      expect(locationService.searchResults.length, 1);
      expect(locationService.searchResults.first.name, 'Fast City');
      expect(locationService.isSearching, isFalse);
      expect(notifyCount, countAfterFast);
    });

    test('clearSearchResults 中途打断时，未完成的后台请求结果被丢弃', () async {
      int notifyCount = 0;
      locationService.addListener(() => notifyCount++);

      final futureSlow = locationService.searchCity('slow_city');
      expect(locationService.isSearching, isTrue);

      await Future.delayed(const Duration(milliseconds: 5));

      locationService.clearSearchResults();
      expect(locationService.searchResults, isEmpty);
      expect(locationService.isSearching, isFalse);
      final countAfterClear = notifyCount;

      await futureSlow;

      expect(locationService.searchResults, isEmpty);
      expect(locationService.isSearching, isFalse);
      expect(notifyCount, countAfterClear);
    });

    test('searchCity 传入空字符串打断时，未完成的后台请求结果被丢弃', () async {
      int notifyCount = 0;
      locationService.addListener(() => notifyCount++);

      final futureSlow = locationService.searchCity('slow_city');
      expect(locationService.isSearching, isTrue);

      await Future.delayed(const Duration(milliseconds: 5));

      final emptyFuture = locationService.searchCity('   ');
      await emptyFuture;

      expect(locationService.searchResults, isEmpty);
      expect(locationService.isSearching, isFalse);
      final countAfterEmpty = notifyCount;

      await futureSlow;

      expect(locationService.searchResults, isEmpty);
      expect(locationService.isSearching, isFalse);
      expect(notifyCount, countAfterEmpty);
    });
  });

  group('LocationService Parallel Address Loading Guard', () {
    test(
        'stale address resolution completion does not clear isLoading while a newer resolution is in flight',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});

      final originalGeolocator = GeolocatorPlatform.instance;
      GeocodingPlatform? originalGeocoding;
      try {
        originalGeocoding = GeocodingPlatform.instance;
      } catch (_) {
        originalGeocoding = null;
      }

      final gateA = Completer<void>();
      final gateB = Completer<void>();
      var positionCall = 0;

      GeolocatorPlatform.instance = _SequenceMockGeolocatorPlatform(() {
        positionCall++;
        final lat = positionCall == 1 ? 30.12345 : 31.54321;
        final lon = positionCall == 1 ? 120.12345 : 121.54321;
        return Position(
          latitude: lat,
          longitude: lon,
          timestamp: DateTime.utc(2026, 3, 1),
          accuracy: 5.0,
          altitude: 0.0,
          altitudeAccuracy: 0.0,
          heading: 0.0,
          headingAccuracy: 0.0,
          speed: 0.0,
          speedAccuracy: 0.0,
        );
      });
      GeocodingPlatform.instance = _GatedMockGeocodingPlatform([gateA, gateB]);

      try {
        final service = LocationService();
        final first = await service.acquirePositionWithParallelAddress(
          highAccuracy: false,
          skipPermissionRequest: false,
        );
        expect(first.position, isNotNull);
        expect(service.isLoading, isTrue);

        final second = await service.acquirePositionWithParallelAddress(
          highAccuracy: true,
          skipPermissionRequest: false,
        );
        expect(second.position, isNotNull);
        expect(service.isLoading, isTrue);

        // Complete the older address task while the newer task is still pending.
        gateA.complete();
        await first.addressResolution;
        expect(service.isLoading, isTrue);

        // Completing the current address task clears isLoading.
        gateB.complete();
        await second.addressResolution;
        expect(service.isLoading, isFalse);
      } finally {
        GeolocatorPlatform.instance = originalGeolocator;
        if (originalGeocoding != null) {
          GeocodingPlatform.instance = originalGeocoding;
        }
      }
    });

    test(
        'getCurrentLocation returns currentPosition after wait so position stays aligned with newer concurrent address',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});

      final originalGeolocator = GeolocatorPlatform.instance;
      GeocodingPlatform? originalGeocoding;
      try {
        originalGeocoding = GeocodingPlatform.instance;
      } catch (_) {
        originalGeocoding = null;
      }

      final gateA = Completer<void>();
      final gateB = Completer<void>();
      var positionCall = 0;

      GeolocatorPlatform.instance = _SequenceMockGeolocatorPlatform(() {
        positionCall++;
        final lat = positionCall == 1 ? 32.11111 : 33.22222;
        final lon = positionCall == 1 ? 122.11111 : 123.22222;
        return Position(
          latitude: lat,
          longitude: lon,
          timestamp: DateTime.utc(2026, 3, 1),
          accuracy: 5.0,
          altitude: 0.0,
          altitudeAccuracy: 0.0,
          heading: 0.0,
          headingAccuracy: 0.0,
          speed: 0.0,
          speedAccuracy: 0.0,
        );
      });
      GeocodingPlatform.instance = _GatedMockGeocodingPlatform([gateA, gateB]);

      try {
        final service = LocationService();
        var firstCompleted = false;
        final firstFuture = service
            .getCurrentLocation(
              highAccuracy: false,
              skipPermissionRequest: false,
            )
            .whenComplete(() => firstCompleted = true);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(firstCompleted, isFalse);

        final second = await service.acquirePositionWithParallelAddress(
          highAccuracy: true,
          skipPermissionRequest: false,
        );
        expect(second.position?.latitude, equals(33.22222));

        gateA.complete();
        gateB.complete();
        final firstPos = await firstFuture;
        await second.addressResolution;

        expect(firstPos?.latitude, equals(33.22222));
      } finally {
        GeolocatorPlatform.instance = originalGeolocator;
        if (originalGeocoding != null) {
          GeocodingPlatform.instance = originalGeocoding;
        }
      }
    });

    test(
        'getCurrentLocation falls back to result.position when a concurrent acquisition fails and clears _currentPosition',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});

      final originalGeolocator = GeolocatorPlatform.instance;
      GeocodingPlatform? originalGeocoding;
      try {
        originalGeocoding = GeocodingPlatform.instance;
      } catch (_) {
        originalGeocoding = null;
      }

      final gateA = Completer<void>();
      var positionCall = 0;

      GeolocatorPlatform.instance = _SequenceMockGeolocatorPlatform(() {
        positionCall++;
        if (positionCall == 1) {
          return Position(
            latitude: 34.33333,
            longitude: 124.33333,
            timestamp: DateTime.utc(2026, 3, 1),
            accuracy: 5.0,
            altitude: 0.0,
            altitudeAccuracy: 0.0,
            heading: 0.0,
            headingAccuracy: 0.0,
            speed: 0.0,
            speedAccuracy: 0.0,
          );
        }
        throw Exception('concurrent position lookup failed');
      });
      GeocodingPlatform.instance = _GatedMockGeocodingPlatform([gateA]);

      try {
        final service = LocationService();
        final firstFuture = service.getCurrentLocation(
          highAccuracy: false,
          skipPermissionRequest: false,
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));

        final failedConcurrent =
            await service.acquirePositionWithParallelAddress(
          highAccuracy: true,
          skipPermissionRequest: false,
        );
        expect(failedConcurrent.position, isNull);
        expect(service.currentPosition, isNull);

        gateA.complete();
        final firstPos = await firstFuture;
        expect(firstPos?.latitude, equals(34.33333));
      } finally {
        GeolocatorPlatform.instance = originalGeolocator;
        if (originalGeocoding != null) {
          GeocodingPlatform.instance = originalGeocoding;
        }
      }
    });
  });

  group('LocationService Offline Resolution Timeout', () {
    test(
        'resolveOfflineLocation returns false within timeout cap when Nominatim hangs',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});

      expect(
        LocationService.offlineLocationResolutionTimeoutForTesting,
        equals(const Duration(seconds: 8)),
      );

      GeocodingPlatform? originalGeocoding;
      try {
        originalGeocoding = GeocodingPlatform.instance;
      } catch (_) {
        originalGeocoding = null;
      }

      final hangingNetwork = _HangingNominatimNetworkService();
      NetworkService.instanceForTesting = hangingNetwork;
      GeocodingPlatform.instance = _EmptyMockGeocodingPlatform();
      LocationService.offlineLocationResolutionTimeoutForTesting =
          const Duration(milliseconds: 60);

      try {
        final service = LocationService();
        service.setCoordinates(
          30.25,
          120.15,
          address: LocationService.kAddressPending,
        );
        expect(service.isOfflineLocation, isTrue);

        final stopwatch = Stopwatch()..start();
        final resolved = await service.resolveOfflineLocation();
        stopwatch.stop();

        expect(resolved, isFalse);
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
        expect(hangingNetwork.lastTimeoutSeconds, equals(1));
        expect(service.isOfflineLocation, isTrue);
      } finally {
        LocationService.offlineLocationResolutionTimeoutForTesting =
            const Duration(seconds: 8);
        NetworkService.instanceForTesting = null;
        if (originalGeocoding != null) {
          GeocodingPlatform.instance = originalGeocoding;
        }
      }
    });

    test(
        'stale resolveOfflineLocation timeout does not invalidate a newer geocode query',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});

      GeocodingPlatform? originalGeocoding;
      try {
        originalGeocoding = GeocodingPlatform.instance;
      } catch (_) {
        originalGeocoding = null;
      }

      final firstNetworkCompleter = Completer<HttpResponse>();
      final secondNetworkCompleter = Completer<HttpResponse>();
      final network = _QueuedNominatimNetworkService([
        firstNetworkCompleter,
        secondNetworkCompleter,
      ]);

      NetworkService.instanceForTesting = network;
      GeocodingPlatform.instance = _EmptyMockGeocodingPlatform();
      LocationService.offlineLocationResolutionTimeoutForTesting =
          const Duration(milliseconds: 60);

      try {
        final service = LocationService();
        service.setCoordinates(
          30.25,
          120.15,
          address: LocationService.kAddressPending,
        );

        final firstResolveFuture = service.resolveOfflineLocation();
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // Start a newer geocode query before the first offline resolve times out
        service.setCoordinates(
          31.25,
          121.45,
          address: LocationService.kAddressPending,
        );
        final newerQueryFuture = service.getAddressFromLatLng();

        // Wait for the first offline resolve to hit its 60ms timeout
        final firstResolved = await firstResolveFuture;
        expect(firstResolved, isFalse);

        // Complete the newer query after the older one timed out
        secondNetworkCompleter.complete(
          HttpResponse(
            '{"address":{"country":"MockCountry","state":"MockProvince","city":"MockCity","suburb":"MockDistrict"}}',
            200,
            headers: {},
          ),
        );
        await newerQueryFuture;

        expect(service.isOfflineLocation, isFalse);
        expect(service.city, equals('MockCity'));
        expect(service.province, equals('MockProvince'));
      } finally {
        LocationService.offlineLocationResolutionTimeoutForTesting =
            const Duration(seconds: 8);
        NetworkService.instanceForTesting = null;
        if (originalGeocoding != null) {
          GeocodingPlatform.instance = originalGeocoding;
        }
      }
    });
  });
}

class _QueuedNominatimNetworkService implements NetworkService {
  _QueuedNominatimNetworkService(this._completers);

  final List<Completer<HttpResponse>> _completers;
  int _index = 0;

  @override
  Future<HttpResponse> get(
    String url, {
    Map<String, String>? headers,
    int? timeoutSeconds,
  }) {
    if (_index < _completers.length) {
      return _completers[_index++].future;
    }
    return Completer<HttpResponse>().future;
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HangingNominatimNetworkService implements NetworkService {
  int? lastTimeoutSeconds;

  @override
  Future<HttpResponse> get(
    String url, {
    Map<String, String>? headers,
    int? timeoutSeconds,
  }) {
    lastTimeoutSeconds = timeoutSeconds;
    return Completer<HttpResponse>().future;
  }

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _EmptyMockGeocodingPlatform extends GeocodingPlatform
    with MockPlatformInterfaceMixin {
  @override
  Future<void> setLocaleIdentifier(String localeIdentifier) async {}

  @override
  Future<List<Placemark>> placemarkFromCoordinates(
    double latitude,
    double longitude, {
    String? localeIdentifier,
  }) async =>
      const <Placemark>[];
}

class _SequenceMockGeolocatorPlatform extends GeolocatorPlatform
    with MockPlatformInterfaceMixin {
  _SequenceMockGeolocatorPlatform(this.nextPosition);

  final Position Function() nextPosition;

  @override
  Future<bool> isLocationServiceEnabled() async => true;

  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.whileInUse;

  @override
  Future<Position> getCurrentPosition({
    LocationSettings? locationSettings,
  }) async =>
      nextPosition();
}

class _GatedMockGeocodingPlatform extends GeocodingPlatform
    with MockPlatformInterfaceMixin {
  _GatedMockGeocodingPlatform(this.gates);

  final List<Completer<void>> gates;
  int _index = 0;

  @override
  Future<void> setLocaleIdentifier(String localeIdentifier) async {}

  @override
  Future<List<Placemark>> placemarkFromCoordinates(
    double latitude,
    double longitude, {
    String? localeIdentifier,
  }) async {
    final gate = _index < gates.length ? gates[_index++] : null;
    if (gate != null) {
      await gate.future;
    }
    return [
      Placemark(
        country: '示例国',
        administrativeArea: '示例省',
        locality: '示例市',
        subLocality: '示例区',
        name: 'MockPOI',
      ),
    ];
  }
}
