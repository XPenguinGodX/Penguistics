import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:penguin/navigation.dart';
import 'package:penguin/pages/home.dart';
import 'package:penguin/services/location_service.dart';
import 'package:penguin/services/report_service.dart';
import 'package:penguin_shared/penguin_shared.dart';

ReportSummary _pothole(String status) => ReportSummary(
  id: 'r1',
  status: status,
  title: 'Pothole',
  description: 'Deep hole',
  latitude: 40.76,
  longitude: -111.89,
);

Finder _pin(String status) =>
    find.bySemanticsLabel('${reportStyle(status).label} report: Deep hole');

Future<void> _pumpHome(
  WidgetTester tester,
  Future<List<ReportSummary>> Function() loadReports,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: PenguinTheme.midnight(),
      navigatorObservers: [routeObserver],
      home: Home(
        loadLocation: () => Future.error(const LocationFailure('No GPS here')),
        loadReports: loadReports,
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('returning to the map reloads report statuses', (tester) async {
    final semantics = tester.ensureSemantics();
    var status = 'ACTIVE';
    var calls = 0;
    await _pumpHome(tester, () async {
      calls++;
      return [_pothole(status)];
    });
    expect(calls, 1);
    expect(_pin('ACTIVE'), findsOneWidget);

    // Staff mark it fixed while the user is on another page
    status = 'COMPLETED';
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(
      MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Other'))),
    );
    await tester.pump(const Duration(seconds: 1));
    navigator.pop();
    await tester.pump(const Duration(seconds: 1));

    expect(calls, 2);
    expect(_pin('COMPLETED'), findsOneWidget);
    expect(_pin('ACTIVE'), findsNothing);
    semantics.dispose();
  });

  testWidgets('reports at the same spot merge into one counted cluster', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        theme: PenguinTheme.midnight(),
        navigatorObservers: [routeObserver],
        home: Home(
          // A precise fix right where the pins are, so the map centres on them
          loadLocation: () async => Position(
            latitude: 40.76,
            longitude: -111.89,
            timestamp: DateTime.now(),
            accuracy: 10,
            altitude: 0,
            altitudeAccuracy: 0,
            heading: 0,
            headingAccuracy: 0,
            speed: 0,
            speedAccuracy: 0,
          ),
          loadReports: () async => [
            _pothole('ACTIVE'),
            // A second report at the exact same coordinates as the first
            const ReportSummary(
              id: 'r2',
              status: 'CONFIRMED',
              title: 'Pothole',
              description: 'Second one',
              latitude: 40.76,
              longitude: -111.89,
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    // One cluster showing the count (its semantics label also contains this text)
    expect(find.text('2'), findsOneWidget);
    expect(
      find.bySemanticsLabel(RegExp('^2 reports\\. Tap to zoom in\\.')),
      findsOneWidget,
    );
    // Neither pin is drawn on its own, so they can't stack on top of each other
    expect(_pin('ACTIVE'), findsNothing);
    semantics.dispose();
  });

  testWidgets('closing a pin sheet does not trigger a reload', (tester) async {
    var calls = 0;
    await _pumpHome(tester, () async {
      calls++;
      return [_pothole('ACTIVE')];
    });
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    showModalBottomSheet<void>(
      context: navigator.context,
      builder: (_) => const Text('Sheet'),
    );
    await tester.pump(const Duration(seconds: 1));
    navigator.pop();
    await tester.pump(const Duration(seconds: 1));
    expect(calls, 1);
  });

  testWidgets(
    'manual refresh ignores repeat taps and keeps pins when it fails',
    (tester) async {
      final semantics = tester.ensureSemantics();
      var calls = 0;
      Completer<List<ReportSummary>>? pending;
      await _pumpHome(tester, () {
        calls++;
        if (calls == 1) return Future.value([_pothole('ACTIVE')]);
        pending = Completer<List<ReportSummary>>();
        return pending!.future;
      });
      expect(_pin('ACTIVE'), findsOneWidget);

      await tester.tap(find.byTooltip('Refresh my reports'));
      await tester.pump();
      // The button is disabled while a refresh is running
      await tester.tap(find.byTooltip('Refresh my reports'));
      await tester.pump();
      expect(calls, 2);

      pending!.completeError(Exception('offline'));
      await tester.pump();
      expect(
        find.text('Could not refresh your reports. Tap refresh to try again.'),
        findsOneWidget,
      );
      // The earlier pin is still shown
      expect(_pin('ACTIVE'), findsOneWidget);
      semantics.dispose();
    },
  );
}
