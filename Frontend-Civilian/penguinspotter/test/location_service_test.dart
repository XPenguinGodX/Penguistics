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
}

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
