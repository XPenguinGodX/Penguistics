import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:penguin_shared/penguin_shared.dart';
import 'package:penguincity/services/auth_session.dart';
import 'package:penguincity/services/city_reports.dart';
import 'package:penguincity/services/city_routes.dart';

typedef RouteLoader =
    Future<Map<String, dynamic>> Function(
      List<String> ids,
      double latitude,
      double longitude,
      List<DateTime> departures,
    );

class RoutePlanner extends StatefulWidget {
  const RoutePlanner({super.key, required this.reports, this.generate});
  final List<CityReport> reports;
  final RouteLoader? generate;

  @override
  State<RoutePlanner> createState() => _RoutePlannerState();
}

class _RoutePlannerState extends State<RoutePlanner> {
  final _service = CityRouteService();
  final _map = MapController();
  final _ids = <String>{};
  final _departures = <DateTime>[DateTime.now().add(const Duration(hours: 1))];
  LatLng? _start;
  Map<String, dynamic>? _result;
  String? _error;
  int _candidate = 0;
  bool _loading = false;
  List<CityReport> get _eligible => widget.reports
      .where((r) => r.status == 'CONFIRMED' || r.status == 'ACTIVE')
      .toList();

  @override
  void dispose() {
    _service.close();
    _map.dispose();
    super.dispose();
  }

  void _change(VoidCallback action) {
    setState(() {
      action();
      _result = null;
      _error = null;
    });
  }

  void _fitRoute() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _result == null) return;
      final candidate = (_result!['candidates'] as List)[_candidate] as Map;
      final points = <LatLng>[
        for (final line in candidate['geometry'] as List)
          for (final point in line as List)
            LatLng((point[1] as num).toDouble(), (point[0] as num).toDouble()),
      ];
      if (points.isNotEmpty) {
        _map.fitCamera(
          CameraFit.bounds(
            bounds: LatLngBounds.fromPoints(points),
            padding: const EdgeInsets.all(40),
            maxZoom: 16,
          ),
        );
      }
    });
  }

  Future<void> _addDeparture() async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: now,
      firstDate: now,
      lastDate: now.add(const Duration(days: 7)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(now.add(const Duration(hours: 1))),
    );
    if (time == null || !mounted) return;
    final departure = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );
    if (!departure.isAfter(DateTime.now()) ||
        departure.isAfter(DateTime.now().add(const Duration(days: 7))) ||
        _departures.contains(departure)) {
      setState(
        () => _error = 'Choose a unique future departure within seven days.',
      );
      return;
    }
    _change(() => _departures.add(departure));
  }

  Future<void> _generate() async {
    if (_loading || _start == null || _ids.length < 2 || _departures.isEmpty) {
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _result = null;
    });
    try {
      final start = _start!;
      final result =
          await (widget.generate?.call(
                _ids.toList(),
                start.latitude,
                start.longitude,
                List.of(_departures),
              ) ??
              _service.generate(
                token: await accessToken(),
                reportIds: _ids.toList(),
                latitude: start.latitude,
                longitude: start.longitude,
                departures: List.of(_departures),
              ));
      if (!mounted) return;
      setState(() {
        _result = result;
        _candidate = result['recommendedIndex'] as int;
      });
      _fitRoute();
    } on RouteException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = 'Could not generate a route. Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _time(String value) =>
      DateTime.parse(value).toLocal().toString().substring(0, 16);

  @override
  Widget build(BuildContext context) {
    final reports = _eligible;
    final candidates = (_result?['candidates'] as List?) ?? [];
    final selected = candidates.isEmpty ? null : candidates[_candidate] as Map;
    final stops = selected?['stops'] as List? ?? [];
    final geometry = selected?['geometry'] as List? ?? [];
    final local = DateTime.now();
    final offset = local.timeZoneOffset;
    final zone =
        '${local.timeZoneName} (UTC${offset.isNegative ? '-' : '+'}${offset.inMinutes.abs() ~/ 60}:${(offset.inMinutes.abs() % 60).toString().padLeft(2, '0')})';
    final controls = ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          'Plan a repair route',
          style: Theme.of(context).textTheme.headlineSmall,
        ),
        const Text(
          'Select 2–10 confirmed or active reports. Tap the map to set your starting point.',
        ),
        TextButton(
          onPressed: _loading
              ? null
              : () => _change(() {
                  _ids.clear();
                  _ids.addAll(
                    reports
                        .where((r) => r.status == 'ACTIVE')
                        .take(10)
                        .map((r) => r.id),
                  );
                }),
          child: const Text('Select active reports (up to 10)'),
        ),
        for (final report in reports)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: _ids.contains(report.id),
            title: Text(report.title),
            secondary: Icon(
              reportStyle(report.status).symbol,
              color: reportStyle(report.status).pin,
            ),
            subtitle: Text(reportStyle(report.status).label),
            onChanged:
                _loading || (!_ids.contains(report.id) && _ids.length >= 10)
                ? null
                : (checked) => _change(() {
                    if (checked == true) {
                      _ids.add(report.id);
                    } else {
                      _ids.remove(report.id);
                    }
                  }),
          ),
        if (reports.isEmpty)
          const Text('No eligible reports. Return to the city map to refresh.'),
        const Divider(),
        Text(
          _start == null
              ? 'Starting point not set'
              : 'Start: ${_start!.latitude.toStringAsFixed(5)}, ${_start!.longitude.toStringAsFixed(5)}',
        ),
        TextButton(
          onPressed: _loading
              ? null
              : () => _change(() => _start = _map.camera.center),
          child: const Text('Use map center as start'),
        ),
        Text('Departure times — device timezone: $zone'),
        for (final departure in _departures)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              '${departure.toString().substring(0, 16)} ${departure.timeZoneName}',
            ),
            trailing: IconButton(
              tooltip: 'Remove departure',
              icon: const Icon(Icons.close),
              onPressed: _loading
                  ? null
                  : () => _change(() => _departures.remove(departure)),
            ),
          ),
        TextButton(
          onPressed: _loading || _departures.length >= 3 ? null : _addDeparture,
          child: const Text('Add departure time (up to 3)'),
        ),
        FilledButton.icon(
          onPressed:
              _loading ||
                  _ids.length < 2 ||
                  _start == null ||
                  _departures.isEmpty
              ? null
              : _generate,
          icon: const Icon(Icons.route),
          label: Text(_loading ? 'Generating…' : 'Generate route'),
        ),
        if (_loading) const LinearProgressIndicator(),
        if (_error != null)
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        if (_result != null) ...[
          const Divider(),
          const Text(
            'Driving estimates exclude all repair work and breaks. The route ends at the final repair.',
          ),
          Text(_result!['basis'] as String),
          if (_result!['comparisonComplete'] == false)
            const Text(
              'Some departures could not be evaluated. Recommendation uses available estimates only.',
            ),
          for (var index = 0; index < candidates.length; index++)
            ListTile(
              contentPadding: EdgeInsets.zero,
              selected: _candidate == index,
              title: Text(
                '${_time(candidates[index]['departure'] as String)}${index == _result!['recommendedIndex'] ? ' — Recommended' : ''}',
              ),
              subtitle: Text(
                candidates[index]['error'] as String? ??
                    '${((candidates[index]['durationSeconds'] as num) / 60).toStringAsFixed(0)} min • ${((candidates[index]['distanceMeters'] as num) / 1000).toStringAsFixed(1)} km',
              ),
              onTap: candidates[index]['error'] != null
                  ? null
                  : () {
                      setState(() => _candidate = index);
                      _fitRoute();
                    },
            ),
          for (var index = 0; index < stops.length; index++)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: CircleAvatar(child: Text('${index + 1}')),
              title: Text(stops[index]['title'] as String),
              subtitle: Text(
                'Estimated driving arrival: ${_time(stops[index]['arrival'] as String)}',
              ),
            ),
          const Divider(),
          Text(
            'Things to be aware of',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          ..._advisoryWidgets(
            selected?['advisories'] as Map? ?? _result!['advisories'] as Map,
          ),
          const SizedBox(height: 12),
          const SelectableText(
            'Routing estimates: Amazon Location Service. Data sources and attribution:\n'
            'https://docs.aws.amazon.com/location/latest/developerguide/data-attribution.html',
            style: TextStyle(fontSize: 12),
          ),
        ],
      ],
    );
    final map = FlutterMap(
      mapController: _map,
      options: MapOptions(
        initialCenter: reports.isEmpty
            ? const LatLng(40.76, -111.89)
            : LatLng(reports.first.latitude, reports.first.longitude),
        initialZoom: 12,
        onTap: _loading ? null : (_, point) => _change(() => _start = point),
      ),
      children: [
        penguinTileLayer(appId: 'com.penguistics.penguincity'),
        PolylineLayer(
          polylines: [
            for (final line in geometry)
              Polyline(
                points: [
                  for (final point in line as List)
                    LatLng(
                      (point[1] as num).toDouble(),
                      (point[0] as num).toDouble(),
                    ),
                ],
                color: PenguinColors.blue,
                strokeWidth: 5,
              ),
          ],
        ),
        MarkerLayer(
          markers: [
            for (final report in reports)
              Marker(
                point: LatLng(report.latitude, report.longitude),
                width: 44,
                height: 44,
                child: Tooltip(
                  message: report.title,
                  child: InkWell(
                    onTap: _loading
                        ? null
                        : () => _change(() {
                            if (_ids.contains(report.id)) {
                              _ids.remove(report.id);
                            } else if (_ids.length < 10) {
                              _ids.add(report.id);
                            }
                          }),
                    child: Icon(
                      _ids.contains(report.id)
                          ? Icons.check_circle
                          : Icons.location_on,
                      color: reportStyle(report.status).pin,
                      size: 36,
                    ),
                  ),
                ),
              ),
            if (_start != null)
              Marker(
                point: _start!,
                width: 44,
                height: 44,
                child: const Tooltip(
                  message: 'Starting point',
                  child: Icon(Icons.flag, size: 36),
                ),
              ),
            for (var index = 0; index < stops.length; index++)
              Marker(
                point: LatLng(
                  (stops[index]['lat'] as num).toDouble(),
                  (stops[index]['long'] as num).toDouble(),
                ),
                width: 30,
                height: 30,
                child: IgnorePointer(
                  child: CircleAvatar(child: Text('${index + 1}')),
                ),
              ),
          ],
        ),
        const Align(
          alignment: Alignment.bottomRight,
          child: Text(
            'OpenStreetMap contributors',
            style: TextStyle(fontSize: 11),
          ),
        ),
      ],
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Route planner')),
      body: LayoutBuilder(
        builder: (context, size) => size.maxWidth >= 850
            ? Row(
                children: [
                  SizedBox(width: 380, child: controls),
                  Expanded(child: map),
                ],
              )
            : Column(
                children: [
                  SizedBox(height: size.maxHeight * .45, child: map),
                  Expanded(child: controls),
                ],
              ),
      ),
    );
  }

  List<Widget> _advisoryWidgets(Map data) => [
    Text('Availability: ${data['status']}'),
    Text(data['message'] as String? ?? 'Advisory availability is unknown.'),
    if (data['fetchedAt'] is String)
      Text('Feed fetched: ${_time(data['fetchedAt'] as String)}'),
    for (final item in data['items'] as List? ?? [])
      Card(
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${item['road']} — ${item['type']}',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              if ((item['location'] as String? ?? '').isNotEmpty)
                Text(item['location'] as String),
              Text(item['description'] as String? ?? ''),
              Text(
                item['timing'] == 'current_observation'
                    ? 'Current observation; not a prediction for your departure.'
                    : 'Published work window; verify the actual working hours.',
              ),
              if (item['startsAt'] is String)
                Text('Starts: ${_time(item['startsAt'] as String)}'),
              if (item['endsAt'] is String)
                Text('Expected end: ${_time(item['endsAt'] as String)}'),
              if (item['recurring'] == true)
                const Text(
                  'Recurring schedule: check source details for exact hours.',
                ),
              Text(
                item['match'] as String? ??
                    'Nearby notice; effect on this repair is unconfirmed.',
              ),
              Text('Source: ${item['source'] ?? 'UDOT Traffic'}'),
              Text(
                item['sourceUpdatedAt'] is String
                    ? 'Source updated: ${_time(item['sourceUpdatedAt'] as String)}'
                    : 'Source update time unknown',
              ),
              if (item['fetchedAt'] is String)
                Text('Fetched: ${_time(item['fetchedAt'] as String)}'),
              if (item['stale'] == true)
                const Text(
                  'Stale or unknown freshness. Verify before relying on this notice.',
                ),
            ],
          ),
        ),
      ),
    if (data['sourceUrl'] is String)
      SelectableText(data['sourceUrl'] as String),
  ];
}
