import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/pages/home/home_refresh_coordinator.dart';
import 'package:thoughtecho/services/connectivity_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/weather_service.dart';

class _Connectivity extends ChangeNotifier implements ConnectivityService {
  _Connectivity(this.events);

  final List<String> events;

  @override
  bool get isConnected => true;

  @override
  Future<bool> checkConnectionNow() async {
    events.add('connectivity');
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Location extends ChangeNotifier implements LocationService {
  _Location(this.events);

  final List<String> events;

  @override
  bool get hasLocationPermission => false;

  @override
  bool get isLocationServiceEnabled => false;

  @override
  Future<void> refreshServiceStatus() async {
    events.add('location');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Weather extends ChangeNotifier implements WeatherService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('refresh updates environment before refreshing page content', (
    tester,
  ) async {
    final events = <String>[];

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ConnectivityService>.value(
            value: _Connectivity(events),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _Location(events),
          ),
          ChangeNotifierProvider<WeatherService>.value(value: _Weather()),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                final coordinator = HomeRefreshCoordinator(
                  context: context,
                  isMounted: () => true,
                  refreshQuote: () async => events.add('quote'),
                  refreshPrompt: ({bool initialLoad = false}) async {
                    events.add(initialLoad ? 'prompt-initial' : 'prompt');
                  },
                );
                return ElevatedButton(
                  onPressed: () => unawaited(coordinator.refresh()),
                  child: const Text('refresh'),
                );
              },
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('refresh'));
    await tester.pump(const Duration(milliseconds: 600));

    expect(events.take(2), ['connectivity', 'location']);
    expect(events.sublist(2), containsAll(<String>['quote', 'prompt']));
  });

  testWidgets(
      'refresh runs daily quote concurrently with slow environment lookup and has zero hardcoded 500ms delay',
      (tester) async {
    final timeline = <String>[];
    final slowWeatherGate = Completer<void>();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ConnectivityService>.value(
            value: _Connectivity(timeline),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _SlowGrantedLocation(timeline, slowWeatherGate.future),
          ),
          ChangeNotifierProvider<WeatherService>.value(
            value: _RecordingWeather(timeline),
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                final coordinator = HomeRefreshCoordinator(
                  context: context,
                  isMounted: () => true,
                  refreshQuote: () async => timeline.add('quote-done'),
                  refreshPrompt: ({bool initialLoad = false}) async {
                    timeline.add('prompt-done');
                  },
                );
                return ElevatedButton(
                  onPressed: () => unawaited(coordinator.refresh()),
                  child: const Text('parallel-refresh'),
                );
              },
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('parallel-refresh'));
    await tester.pump(const Duration(milliseconds: 20));

    // Daily quote completes immediately while slow location/weather is still in flight
    expect(timeline, contains('quote-done'));
    expect(timeline, isNot(contains('weather-done')));

    slowWeatherGate.complete();
    await tester.pump(const Duration(milliseconds: 50));

    expect(timeline, containsAll(<String>['weather-done', 'prompt-done']));
  });

  testWidgets(
      'refreshEnvironment preserves default WeatherService timeout instead of shortening it',
      (tester) async {
    final events = <String>[];
    final weather = _RecordingWeather(events);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ConnectivityService>.value(
            value: _Connectivity(events),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _SlowGrantedLocation(events, Future<void>.value()),
          ),
          ChangeNotifierProvider<WeatherService>.value(value: weather),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                final coordinator = HomeRefreshCoordinator(
                  context: context,
                  isMounted: () => true,
                  refreshQuote: () async {},
                  refreshPrompt: ({bool initialLoad = false}) async {},
                );
                return ElevatedButton(
                  onPressed: () => unawaited(coordinator.refreshEnvironment()),
                  child: const Text('refresh-env'),
                );
              },
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('refresh-env'));
    await tester.pumpAndSettle();

    expect(events, contains('weather-done'));
    expect(weather.lastTimeout, isNull);
  });

  testWidgets(
      'initialize runs prompt immediately in fast environment and reads connectivity after location init',
      (tester) async {
    final timeline = <String>[];
    final connectivity = _MutableConnectivity(initialConnected: false);
    final weather =
        _GatedWeather(timeline, delay: const Duration(milliseconds: 10));

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ConnectivityService>.value(
              value: connectivity),
          ChangeNotifierProvider<LocationService>.value(
            value: _InitLocation(
              timeline,
              onInit: () => connectivity.isConnected = true,
              addressFuture: Future<void>.delayed(
                const Duration(milliseconds: 10),
                () => timeline.add('address-done'),
              ),
            ),
          ),
          ChangeNotifierProvider<WeatherService>.value(value: weather),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                final coordinator = HomeRefreshCoordinator(
                  context: context,
                  isMounted: () => true,
                  refreshQuote: () async {},
                  refreshPrompt: ({bool initialLoad = false}) async {
                    timeline.add(initialLoad ? 'prompt-initial' : 'prompt');
                  },
                );
                return ElevatedButton(
                  onPressed: () => unawaited(coordinator.initialize()),
                  child: const Text('init-fast'),
                );
              },
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('init-fast'));
    await tester.pump(const Duration(milliseconds: 30));

    expect(
        timeline,
        containsAll(
            <String>['address-done', 'weather-done', 'prompt-initial']));
    expect(weather.lastForceRefresh, isTrue);
    expect(weather.lastTimeout, equals(const Duration(seconds: 10)));
  });

  testWidgets(
      'initialize unblocks prompt at 150ms budget in slow environment without waiting for slow weather or address',
      (tester) async {
    final timeline = <String>[];
    final addressGate = Completer<void>();
    final weatherGate = Completer<void>();
    final weather = _GatedWeather(timeline, gate: weatherGate.future);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ConnectivityService>.value(
            value: _MutableConnectivity(initialConnected: true),
          ),
          ChangeNotifierProvider<LocationService>.value(
            value: _InitLocation(
              timeline,
              addressFuture: addressGate.future.then((_) {
                timeline.add('address-done');
              }),
            ),
          ),
          ChangeNotifierProvider<WeatherService>.value(value: weather),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                final coordinator = HomeRefreshCoordinator(
                  context: context,
                  isMounted: () => true,
                  refreshQuote: () async {},
                  refreshPrompt: ({bool initialLoad = false}) async {
                    timeline.add(initialLoad ? 'prompt-initial' : 'prompt');
                  },
                );
                return ElevatedButton(
                  onPressed: () => unawaited(coordinator.initialize()),
                  child: const Text('init-slow'),
                );
              },
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('init-slow'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(timeline, isNot(contains('prompt-initial')));

    await tester.pump(const Duration(milliseconds: 60));
    expect(timeline, contains('prompt-initial'));
    expect(timeline, isNot(contains('address-done')));
    expect(timeline, isNot(contains('weather-done')));

    addressGate.complete();
    weatherGate.complete();
    await tester.pump(const Duration(milliseconds: 20));
    expect(timeline, containsAll(<String>['address-done', 'weather-done']));
  });
}

class _MutableConnectivity extends ChangeNotifier
    implements ConnectivityService {
  _MutableConnectivity({required bool initialConnected})
      : isConnected = initialConnected;

  @override
  bool isConnected;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _InitLocation extends ChangeNotifier implements LocationService {
  _InitLocation(
    this.events, {
    this.onInit,
    required this.addressFuture,
  });

  final List<String> events;
  final VoidCallback? onInit;
  final Future<void> addressFuture;

  @override
  bool get hasLocationPermission => true;

  @override
  bool get isLocationServiceEnabled => true;

  @override
  Future<void> init() async {
    events.add('location-init');
    onInit?.call();
  }

  @override
  Future<({Position? position, Future<void> addressResolution})>
      acquirePositionWithParallelAddress({
    bool highAccuracy = false,
    bool skipPermissionRequest = false,
  }) async {
    events.add('location-acquire');
    return (
      position: Position(
        latitude: 30.0,
        longitude: 120.0,
        timestamp: DateTime.utc(2026, 3, 1),
        accuracy: 5.0,
        altitude: 0.0,
        altitudeAccuracy: 0.0,
        heading: 0.0,
        headingAccuracy: 0.0,
        speed: 0.0,
        speedAccuracy: 0.0,
      ),
      addressResolution: addressFuture,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _GatedWeather extends ChangeNotifier implements WeatherService {
  _GatedWeather(this.events, {this.gate, this.delay});

  final List<String> events;
  final Future<void>? gate;
  final Duration? delay;
  bool? lastForceRefresh;
  Duration? lastTimeout;

  @override
  String? get currentWeather => 'clear';

  @override
  Future<void> getWeatherData(
    double latitude,
    double longitude, {
    bool forceRefresh = false,
    Duration? timeout,
  }) async {
    lastForceRefresh = forceRefresh;
    lastTimeout = timeout;
    if (gate != null) {
      await gate;
    } else if (delay != null) {
      await Future<void>.delayed(delay!);
    }
    events.add('weather-done');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SlowGrantedLocation extends ChangeNotifier implements LocationService {
  _SlowGrantedLocation(this.events, this.gate);

  final List<String> events;
  final Future<void> gate;

  @override
  bool get hasLocationPermission => true;

  @override
  bool get isLocationServiceEnabled => true;

  @override
  bool get isOfflineLocation => false;

  @override
  String? get city => '示例市';

  @override
  Future<void> refreshServiceStatus() async {
    events.add('location-status');
  }

  @override
  Future<({Position? position, Future<void> addressResolution})>
      acquirePositionWithParallelAddress({
    bool highAccuracy = false,
    bool skipPermissionRequest = false,
  }) async {
    final pos = await getCurrentLocation(
      highAccuracy: highAccuracy,
      skipPermissionRequest: skipPermissionRequest,
    );
    return (position: pos, addressResolution: Future<void>.value());
  }

  @override
  Future<Position?> getCurrentLocation({
    bool highAccuracy = false,
    bool skipPermissionRequest = false,
  }) async {
    events.add('location-start');
    await gate;
    events.add('location-done');
    return Position(
      latitude: 30.0,
      longitude: 120.0,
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

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingWeather extends ChangeNotifier implements WeatherService {
  _RecordingWeather(this.events);

  final List<String> events;
  Duration? lastTimeout;
  bool? lastForceRefresh;

  @override
  String? get currentWeather => 'clear';

  @override
  Future<void> getWeatherData(
    double latitude,
    double longitude, {
    bool forceRefresh = false,
    Duration? timeout,
  }) async {
    lastForceRefresh = forceRefresh;
    lastTimeout = timeout;
    events.add('weather-done');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
