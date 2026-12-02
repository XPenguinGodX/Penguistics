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
  // Set when the crew starts at an existing report, so we can show its title
  String? _startReportId;
  // While true, map and pin taps set the starting point instead of choosing stops
  bool _choosingStart = false;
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

  void _toggleStop(CityReport report) => _change(() {
    if (_ids.contains(report.id)) {
      _ids.remove(report.id);
    } else if (_ids.length < 10) {
      _ids.add(report.id);
    }
  });

  void _startAtPoint(LatLng point) => _change(() {
    _start = point;
    _startReportId = null;
    _choosingStart = false;
  });

  void _startAtReport(CityReport report) => _change(() {
    _start = LatLng(report.latitude, report.longitude);
    _startReportId = report.id;
    _choosingStart = false;
  });

  void _clearStart() => _change(() {
    _start = null;
    _startReportId = null;
  });

  CityReport? get _startReport => _startReportId == null
      ? null
      : widget.reports.where((r) => r.id == _startReportId).firstOrNull;

  String get _startLabel {
    final start = _start;
    if (start == null) return 'Not set';
    final report = _startReport;
    if (report != null) {
      return report.title.isEmpty ? 'Road damage report' : report.title;
    }
    return 'Map location (${start.latitude.toStringAsFixed(5)}, ${start.longitude.toStringAsFixed(5)})';
  }

  String get _startHint {
    final report = _startReport;
    if (_start == null) {
      return 'Where the crew begins driving. This is separate from the repair stops.';
    }
    if (report == null) return 'The crew begins driving from this map location.';
    if (_ids.contains(report.id)) {
      return 'This report is also a repair stop. It is visited once, normally as the first stop.';
    }
    return 'The crew begins at this report\'s location. It is not repaired unless you also select it as a stop.';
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
        const SizedBox(height: 8),
        Text('1. Repair stops', style: Theme.of(context).textTheme.titleMedium),
        const Text(
          'Select 2–10 confirmed or active reports, in the list or by tapping their pins.',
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
          Builder(
            builder: (context) {
              final style = reportStyle(report.status);
              final canToggle =
                  !_loading && (_ids.contains(report.id) || _ids.length < 10);
              final isStart = _startReportId == report.id;
              return ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Checkbox(
                  value: _ids.contains(report.id),
                  onChanged: canToggle ? (_) => _toggleStop(report) : null,
                ),
                title: Text(report.title),
                subtitle: Row(
                  children: [
                    Icon(style.symbol, color: style.pin, size: 16),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        isStart ? '${style.label} • Starting point' : style.label,
                      ),
                    ),
                  ],
                ),
                onTap: canToggle ? () => _toggleStop(report) : null,
                trailing: IconButton(
                  tooltip: 'Use as starting point',
                  isSelected: isStart,
                  icon: const Icon(Icons.outlined_flag),
                  selectedIcon: const Icon(
                    Icons.flag,
                    color: PenguinColors.orange,
                  ),
                  onPressed: _loading ? null : () => _startAtReport(report),
                ),
              );
            },
          ),
        if (reports.isEmpty)
          const Text('No eligible reports. Return to the city map to refresh.'),
        const Divider(),
        Text('2. Starting point', style: Theme.of(context).textTheme.titleMedium),
        Card(
          margin: const EdgeInsets.symmetric(vertical: 8),
          child: ListTile(
            leading: Icon(
              Icons.flag,
              color: _start == null ? null : PenguinColors.orange,
            ),
            title: Text(_startLabel, key: const ValueKey('start-label')),
            subtitle: Text(_startHint),
            trailing: _start == null
                ? null
                : IconButton(
                    tooltip: 'Clear starting point',
                    icon: const Icon(Icons.close),
                    onPressed: _loading ? null : _clearStart,
                  ),
          ),
        ),
        Wrap(
          spacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: _loading
                  ? null
                  : () => setState(() => _choosingStart = !_choosingStart),
              icon: Icon(_choosingStart ? Icons.close : Icons.ads_click),
              label: Text(
                _choosingStart ? 'Cancel choosing start' : 'Choose start on map',
              ),
            ),
            TextButton(
              onPressed: _loading
                  ? null
                  : () => _startAtPoint(_map.camera.center),
              child: const Text('Use map center as start'),
            ),
          ],
        ),
        const Divider(),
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
        // Plain map taps only matter while choosing a start, so stray taps can't move it
        onTap: _loading || !_choosingStart
            ? null
            : (_, point) => _startAtPoint(point),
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
                        : _choosingStart
                        ? () => _startAtReport(report)
                        : () => _toggleStop(report),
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
                // On a report, sit above its pin so both stay visible and the pin stays tappable
                height: _startReportId == null ? 44 : 84,
                alignment: _startReportId == null
                    ? Alignment.center
                    : Alignment.topCenter,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: IgnorePointer(
                    child: Semantics(
                      label: 'Starting point: $_startLabel',
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: PenguinColors.orange,
                          border: Border.all(
                            color: PenguinColors.white,
                            width: 2,
                          ),
                        ),
                        child: const Icon(
                          Icons.flag,
                          size: 20,
                          color: PenguinColors.white,
                        ),
                      ),
                    ),
                  ),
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
        if (_choosingStart)
          Align(
            alignment: Alignment.topCenter,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Material(
                color: PenguinColors.orange,
                borderRadius: BorderRadius.circular(20),
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  child: Text(
                    'Tap the map or a report pin to set the starting point',
                    style: TextStyle(color: PenguinColors.white),
                  ),
                ),
              ),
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
