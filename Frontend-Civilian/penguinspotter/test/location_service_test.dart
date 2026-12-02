import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:penguin/pages/home.dart';
import 'package:penguin/pages/report.dart';
import 'package:penguin/services/location_service.dart';

Position fix({double accuracy = 12, DateTime? timestamp}) => Position(
  latitude: 40.76,
  longitude: -111.89,
  timestamp: timestamp ?? DateTime.now(),
  accuracy: accuracy,
  altitude: 0,
  altitudeAccuracy: 0,
  heading: 0,
  headingAccuracy: 0,
  speed: 0,
  speedAccuracy: 0,
);

class FakeLocation extends GeolocatorPlatform {
  int checks = 0, requests = 0, positions = 0;
  bool enabled = true;
  LocationPermission permission = LocationPermission.denied;
  LocationSettings? settings;
  Object? error;
  Position? result;
  @override
  Future<bool> isLocationServiceEnabled() async => enabled;
  @override
  Future<LocationPermission> checkPermission() async {
    checks++;
    return permission;
  }

  @override
  Future<LocationPermission> requestPermission() async {
    requests++;
    return permission;
  }

  @override
  Future<Position> getCurrentPosition({
    LocationSettings? locationSettings,
  }) async {
    positions++;
    settings = locationSettings;
    if (error != null) throw error!;
    return result ?? fix();
  }

  // Fixes pushed here play the part of the browser's watchPosition updates
  StreamController<Position>? updates;
  LocationSettings? streamSettings;
  @override
  Stream<Position> getPositionStream({LocationSettings? locationSettings}) {
    streamSettings = locationSettings;
    updates = StreamController<Position>();
    return updates!.stream;
  }
}

double _zoom(WidgetTester tester) =>
    tester.widget<FlutterMap>(find.byType(FlutterMap)).mapController!.camera.zoom;

void main() {
  test(
    'web bypasses unreliable permission preflight and requests a fresh accurate fix',
    () async {
      final platform = FakeLocation();
      final position = await LocationService(
        platform: platform,
        web: true,
      ).current();
      expect(position.latitude, 40.76);
      expect(platform.checks, 0);
      expect(platform.requests, 0);
      expect(platform.positions, 1);
      expect(platform.settings, isA<WebSettings>());
      expect(platform.settings!.accuracy, LocationAccuracy.high);
      expect((platform.settings! as WebSettings).maximumAge, Duration.zero);
      expect(platform.settings!.timeLimit, const Duration(seconds: 25));
    },
  );

  test('real browser denial gives recovery guidance', () async {
    final platform = FakeLocation()
      ..error = const PermissionDeniedException('Denied');
    await expectLater(
      LocationService(platform: platform, web: true).current(),
      throwsA(
        isA<LocationFailure>().having(
          (e) => e.message,
          'message',
          contains('Safari Websites'),
        ),
      ),
    );
  });

  test('timeout stays distinct from permission denial', () async {
    final platform = FakeLocation()..error = TimeoutException('No fix');
    await expectLater(
      LocationService(platform: platform, web: true).current(),
      throwsA(
        isA<LocationFailure>().having(
          (e) => e.message,
          'message',
          contains('timed out'),
        ),
      ),
    );
  });

  test(
    'native denied permission is requested without starting positioning',
    () async {
      final platform = FakeLocation();
      await expectLater(
        LocationService(platform: platform, web: false).current(),
        throwsA(isA<LocationFailure>()),
      );
      expect(platform.requests, 1);
      expect(platform.positions, 0);
    },
  );

  test('native disabled services do not trigger permission prompts', () async {
    final platform = FakeLocation()..enabled = false;
    await expectLater(
      LocationService(platform: platform, web: false).current(),
      throwsA(isA<LocationFailure>()),
    );
    expect(platform.checks, 0);
    expect(platform.positions, 0);
  });

  test(
    'old fixes are rejected; coarse accuracy is preserved honestly',
    () async {
      final platform = FakeLocation()
        ..result = fix(
          timestamp: DateTime.now().subtract(const Duration(minutes: 5)),
        );
      await expectLater(
        LocationService(platform: platform, web: true).current(),
        throwsA(isA<LocationFailure>()),
      );
      platform.result = fix(accuracy: 4500);
      expect(
        (await LocationService(
          platform: platform,
          web: true,
        ).current()).accuracy,
        4500,
      );
      expect(accuracyLabel(4500), '4.5 km');
    },
  );

  test('improve emits only more accurate fresh fixes and stops at the goal', () async {
    final platform = FakeLocation();
    final emitted = <double>[];
    final done = LocationService(platform: platform, web: true)
        .improve(fix(accuracy: 3000))
        .listen((p) => emitted.add(p.accuracy))
        .asFuture<void>();
    await Future<void>.delayed(Duration.zero);
    platform.updates!
      ..add(fix(accuracy: 3500)) // worse than the first fix: skipped
      ..add(fix(accuracy: 800))
      ..add(fix(accuracy: 900)) // worse than 800: skipped
      ..add(
        fix(
          accuracy: 10,
          timestamp: DateTime.now().subtract(const Duration(minutes: 5)),
        ),
      ) // stale: skipped
      ..add(fix(accuracy: 25)) // within the 30 m goal: emitted, then stop
      ..add(fix(accuracy: 5));
    await done;
    expect(emitted, [800, 25]);
    expect(platform.streamSettings, isA<WebSettings>());
    expect(platform.streamSettings!.timeLimit, isNull);
  });

  test('improve keeps the existing fix when the stream fails', () async {
    final platform = FakeLocation();
    final emitted = <double>[];
    final done = LocationService(platform: platform, web: true)
        .improve(fix(accuracy: 3000))
        .listen((p) => emitted.add(p.accuracy))
        .asFuture<void>();
    await Future<void>.delayed(Duration.zero);
    platform.updates!
      ..add(fix(accuracy: 800))
      ..addError(const PermissionDeniedException('Revoked'));
    await done; // completes normally: the error is swallowed
    expect(emitted, [800]);
  });

  test('improve does not start positioning when the first fix is already good', () async {
    final platform = FakeLocation();
    final emitted = await LocationService(platform: platform, web: true)
        .improve(fix(accuracy: 12))
        .toList();
    expect(emitted, isEmpty);
    expect(platform.updates, isNull);
  });

  test('zoom follows accuracy and rough on-site fixes need a pin check', () {
    expect(mapZoomForAccuracy(12), 17);
    expect(mapZoomForAccuracy(300), 16);
    expect(mapZoomForAccuracy(1200), 15);
    expect(mapZoomForAccuracy(4500), 14);
    expect(shouldReviewPin(remote: false, accuracy: 4500), isTrue);
    expect(shouldReviewPin(remote: false, accuracy: 40), isFalse);
    expect(shouldReviewPin(remote: true, accuracy: 4500), isFalse);
    expect(shouldReviewPin(remote: false, accuracy: null), isFalse);
  });

  testWidgets('map zooms by accuracy and follows better fixes as they arrive', (
    tester,
  ) async {
    final better = StreamController<Position>();
    await tester.pumpWidget(
      MaterialApp(
        home: Home(
          loadLocation: () async => fix(accuracy: 4500),
          improveLocation: (_) => better.stream,
          loadReports: () async => const [],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(_zoom(tester), 14);
    expect(find.textContaining('4.5 km'), findsOneWidget);
    expect(find.textContaining('Improving accuracy'), findsOneWidget);

    better.add(fix(accuracy: 40));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('40 m'), findsOneWidget);
    expect(_zoom(tester), 17);

    await better.close();
    await tester.pump();
    expect(find.textContaining('Improving accuracy'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('moving the map stops the camera following new fixes', (
    tester,
  ) async {
    final better = StreamController<Position>();
    await tester.pumpWidget(
      MaterialApp(
        home: Home(
          loadLocation: () async => fix(accuracy: 4500),
          improveLocation: (_) => better.stream,
          loadReports: () async => const [],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.drag(find.byType(FlutterMap), const Offset(120, 60));
    await tester.pump(const Duration(seconds: 1));

    better.add(fix(accuracy: 40));
    await tester.pump();
    await tester.pump();
    // The marker and circle update, but the camera stays where the user put it
    expect(find.textContaining('40 m'), findsOneWidget);
    expect(_zoom(tester), 14);
    await better.close();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('report form shows better fixes as they arrive', (tester) async {
    final better = StreamController<Position>();
    await tester.pumpWidget(
      MaterialApp(
        home: Report(
          loadLocation: () async => fix(accuracy: 4500),
          improveLocation: (_) => better.stream,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Estimated device accuracy: 4.5 km'), findsOneWidget);
    expect(find.text('Improving accuracy…'), findsOneWidget);
    better.add(fix(accuracy: 20));
    await tester.pump();
    expect(find.text('Estimated device accuracy: 20 m'), findsOneWidget);
    await better.close();
    await tester.pump();
    expect(find.text('Improving accuracy…'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'map has no invented user pin and recovers after permission retry',
    (tester) async {
      var calls = 0;
      final pending = Completer<Position>();
      await tester.pumpWidget(
        MaterialApp(
          home: Home(
            loadLocation: () {
              calls++;
              if (calls == 1) return pending.future;
              return Future.value(fix(accuracy: 4500));
            },
          ),
        ),
      );
      await tester.pump();
      expect(
        tester.widget<MarkerLayer>(find.byType(MarkerLayer)).markers,
        isEmpty,
      );
      pending.completeError(const LocationFailure(locationPermissionHelp));
      await tester.pumpAndSettle();
      expect(
        tester.widget<MarkerLayer>(find.byType(MarkerLayer)).markers,
        isEmpty,
      );
      expect(find.textContaining('Safari Websites'), findsOneWidget);
      await tester.tap(find.text('Retry location'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<MarkerLayer>(find.byType(MarkerLayer)).markers,
        hasLength(1),
      );
      expect(find.textContaining('4.5 km'), findsOneWidget);
      expect(find.byType(CircleLayer), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('report permission error remains visible with a working retry', (
    tester,
  ) async {
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Report(
          loadLocation: () async {
            calls++;
            if (calls == 1) throw const LocationFailure(locationPermissionHelp);
            return fix();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Safari Websites'), findsOneWidget);
    await tester.ensureVisible(find.text('Retry location'));
    await tester.tap(find.text('Retry location'));
    await tester.pumpAndSettle();
    expect(find.text('Estimated device accuracy: 12 m'), findsOneWidget);
    expect(find.textContaining('Safari Websites'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
