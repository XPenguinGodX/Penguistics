import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:penguincity/pages/route_planner.dart';
import 'package:penguincity/services/city_reports.dart';
import 'package:penguincity/services/city_routes.dart';

void main() {
  testWidgets(
    'UDOT notices show source, current-observation label, and stale warning',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final stamp = DateTime.now().toUtc().toIso8601String();
      final advisories = {
        'status': 'partial',
        'message': 'Some feed data is unavailable.',
        'fetchedAt': stamp,
        'sourceUrl': 'https://www.udottraffic.utah.gov/',
        'items': [
          {
            'road': 'State Street',
            'type': 'weather',
            'description': 'Road: icy',
            'timing': 'current_observation',
            'source': 'UDOT Traffic',
            'sourceUpdatedAt': stamp,
            'fetchedAt': stamp,
            'stale': true,
            'match': 'Within 500 m; effect on repair site is unconfirmed.',
          },
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          home: RoutePlanner(
            reports: const [
              CityReport('one', 'Alpha', 'ACTIVE', 40.75, -111.89),
              CityReport('two', 'Beta', 'ACTIVE', 40.76, -111.88),
            ],
            generate: (_, _, _, _) async => {
              'recommendedIndex': 0,
              'comparisonComplete': true,
              'basis': 'Driving estimates.',
              'advisories': advisories,
              'candidates': [
                {
                  'departure': stamp,
                  'durationSeconds': 120,
                  'distanceMeters': 1000,
                  'geometry': <List<List<double>>>[],
                  'stops': [],
                  'advisories': advisories,
                },
              ],
            },
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Select active reports (up to 10)'));
      await tester.tap(find.text('Use map center as start'));
      await tester.pump();
      await tester.tap(find.text('Generate route'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Source: UDOT Traffic'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Road: icy'), findsOneWidget);
      expect(
        find.text('Current observation; not a prediction for your departure.'),
        findsOneWidget,
      );
      expect(
        find.text(
          'Stale or unknown freshness. Verify before relying on this notice.',
        ),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a report can be the starting point without becoming a stop, and can be cleared',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      List<String>? sentIds;
      double? sentLat;
      double? sentLon;
      await tester.pumpWidget(
        MaterialApp(
          home: RoutePlanner(
            reports: const [
              CityReport('one', 'Alpha', 'ACTIVE', 40.75, -111.89),
              CityReport('two', 'Beta', 'ACTIVE', 40.76, -111.88),
              CityReport('three', 'Gamma', 'CONFIRMED', 40.77, -111.87),
            ],
            generate: (ids, lat, lon, _) async {
              sentIds = ids;
              sentLat = lat;
              sentLon = lon;
              return Completer<Map<String, dynamic>>().future;
            },
          ),
        ),
      );
      await tester.pump();
      Text startLabel() =>
          tester.widget<Text>(find.byKey(const ValueKey('start-label')));
      expect(startLabel().data, 'Not set');

      // Row action: start at Alpha. It is labelled by title and is not selected as a stop.
      await tester.tap(find.byTooltip('Use as starting point').first);
      await tester.pump();
      expect(startLabel().data, 'Alpha');
      expect(find.textContaining('not repaired unless'), findsOneWidget);
      expect(find.textContaining('• Starting point'), findsOneWidget);
      expect(tester.widget<Checkbox>(find.byType(Checkbox).at(0)).value, isFalse);

      // Selecting Alpha too explains it is visited once (rows: Alpha, Beta, Gamma)
      await tester.tap(find.byType(Checkbox).at(0));
      await tester.tap(find.byType(Checkbox).at(1));
      await tester.pump();
      expect(find.textContaining('visited once'), findsOneWidget);
      await tester.tap(find.text('Generate route'));
      await tester.pump();
      expect(sentIds, ['one', 'two']);
      expect(sentLat, 40.75);
      expect(sentLon, -111.89);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'plain map taps do not move the start; choose mode sets it from a pin',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        const MaterialApp(
          home: RoutePlanner(
            reports: [
              CityReport('one', 'Alpha', 'ACTIVE', 40.75, -111.89),
              CityReport('two', 'Beta', 'ACTIVE', 40.76, -111.88),
            ],
          ),
        ),
      );
      await tester.pump();
      Text startLabel() =>
          tester.widget<Text>(find.byKey(const ValueKey('start-label')));

      // Tapping empty map outside choose mode leaves the start unset
      await tester.tapAt(const Offset(1500, 1300));
      // Let flutter_map's double-tap wait (250 ms) finish
      await tester.pump(const Duration(milliseconds: 300));
      expect(startLabel().data, 'Not set');

      await tester.tap(find.text('Choose start on map'));
      await tester.pump();
      expect(
        find.text('Tap the map or a report pin to set the starting point'),
        findsOneWidget,
      );
      // In choose mode, a pin sets the start instead of toggling the stop
      await tester.tap(find.byTooltip('Beta'));
      await tester.pump();
      expect(startLabel().data, 'Beta');
      expect(
        find.text('Tap the map or a report pin to set the starting point'),
        findsNothing,
      );
      expect(tester.widget<Checkbox>(find.byType(Checkbox).at(1)).value, isFalse);

      await tester.tap(find.byTooltip('Clear starting point'));
      await tester.pump();
      expect(startLabel().data, 'Not set');
      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'route service sends authenticated UTC inputs and reports stale selection',
    () async {
      final service = CityRouteService(
        baseUrl: 'https://example.com/',
        client: MockClient((request) async {
          expect(request.url.path, '/city/routes');
          expect(request.headers['Authorization'], 'Bearer staff');
          final body = jsonDecode(request.body) as Map;
          expect(body['reportIds'], ['one', 'two']);
          expect(body['start'], {'lat': 40.0, 'long': -111.0});
          expect((body['departures'] as List).first, endsWith('Z'));
          return http.Response('{}', 404);
        }),
      );
      addTearDown(service.close);
      await expectLater(
        service.generate(
          token: 'staff',
          reportIds: ['one', 'two'],
          latitude: 40,
          longitude: -111,
          departures: [DateTime(2026, 11, 23, 9)],
        ),
        throwsA(isA<RouteException>()),
      );
    },
  );

  testWidgets(
    'planner selects eligible reports, prevents duplicate calls, switches candidates and clears stale results',
    (tester) async {
      // Tall enough that the results list below the start controls is built on screen
      tester.view.physicalSize = const Size(1600, 2200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final pending = Completer<Map<String, dynamic>>();
      var calls = 0;
      final departure = DateTime.now()
          .add(const Duration(hours: 1))
          .toUtc()
          .toIso8601String();
      await tester.pumpWidget(
        MaterialApp(
          home: RoutePlanner(
            reports: const [
              CityReport('one', 'Alpha', 'ACTIVE', 40.75, -111.89),
              CityReport('two', 'Beta', 'ACTIVE', 40.76, -111.88),
              CityReport(
                'done',
                'Completed report',
                'COMPLETED',
                40.77,
                -111.87,
              ),
            ],
            generate: (ids, lat, lon, departures) {
              calls++;
              expect(ids, ['one', 'two']);
              expect(departures, hasLength(1));
              return pending.future;
            },
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Completed report'), findsNothing);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Generate route'),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('Select active reports (up to 10)'));
      await tester.tap(find.text('Use map center as start'));
      await tester.pump();
      await tester.tap(find.text('Generate route'));
      await tester.pump();
      expect(calls, 1);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Generating…'),
            )
            .onPressed,
        isNull,
      );
      Map<String, dynamic> candidate(int seconds, String title) => {
        'departure': departure,
        'durationSeconds': seconds,
        'distanceMeters': 1500,
        'geometry': <List<List<double>>>[],
        'stops': [
          {
            'id': 'one',
            'title': title,
            'lat': 40.75,
            'long': -111.89,
            'arrival': departure,
          },
        ],
      };
      pending.complete({
        'candidates': [
          candidate(120, 'Recommended stop'),
          candidate(240, 'Alternative stop'),
        ],
        'recommendedIndex': 0,
        'comparisonComplete': false,
        'basis': 'Each departure is independently optimized.',
        'advisories': {
          'status': 'not_configured',
          'items': [],
          'message': 'Advisories are not connected.',
        },
      });
      await tester.pumpAndSettle();
      expect(find.text('Recommended stop'), findsOneWidget);
      expect(find.text('Advisories are not connected.'), findsOneWidget);
      expect(
        find.textContaining('Some departures could not be evaluated'),
        findsOneWidget,
      );
      await tester.tap(find.text('4 min • 1.5 km'));
      await tester.pump();
      expect(find.text('Alternative stop'), findsOneWidget);
      await tester.tap(find.text('Select active reports (up to 10)'));
      await tester.pump();
      expect(find.text('Alternative stop'), findsNothing);
      expect(find.text('Things to be aware of'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
