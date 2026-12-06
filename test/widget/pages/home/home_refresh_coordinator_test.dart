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

  @override
  String? get currentWeather => 'clear';

  @override
  Future<void> getWeatherData(
    double latitude,
    double longitude, {
    bool forceRefresh = false,
    Duration? timeout,
  }) async {
    events.add('weather-done');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
