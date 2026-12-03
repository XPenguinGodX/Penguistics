import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_marker_cluster/flutter_map_marker_cluster.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:penguin/navigation.dart';
import 'package:penguin/services/auth_session.dart';
import 'package:penguin/services/location_service.dart';
import 'package:penguin/services/report_service.dart';
import 'package:penguin/widgets/penguin_menu.dart';
import 'package:penguin/widgets/report_pins.dart';
import 'package:penguin_shared/penguin_shared.dart';

class Home extends StatefulWidget {
  const Home({
    super.key,
    this.loadLocation,
    this.improveLocation,
    this.loadReports,
  });
  final Future<Position> Function()? loadLocation;
  // Tests supply better fixes here; the real app uses LocationService.improve
  final Stream<Position> Function(Position first)? improveLocation;
  final Future<List<ReportSummary>> Function()? loadReports;

  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with RouteAware {
  final MapController _mapController = MapController();
  LatLng? _currentLocation;
  double? _accuracy;
  String? _locationError;
  bool _isLocating = false;
  // Listening for more accurate fixes after the first one
  StreamSubscription<Position>? _improving;
  // Follow better fixes with the camera until the user moves the map themselves
  bool _followFixes = true;
  Offset _buttonPosition = const Offset(20, 100);
  // Roughly the size of the "Report Damage" button, used to keep it on screen
  static const _reportButtonSize = Size(200, 56);
  final ReportService _reports = ReportService();
  List<ReportSummary> _myReports = const [];
  bool _refreshingReports = false;

  @override
  void initState() {
    super.initState();
    _loadUserLocation();
    _loadMyReports();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Ask to be told when a page opened on top of the map is closed again
    final route = ModalRoute.of(context);
    if (route is PageRoute) routeObserver.subscribe(this, route);
  }

  @override
  void dispose() {
    routeObserver.unsubscribe(this);
    _improving?.cancel();
    _mapController.dispose();
    _reports.close();
    super.dispose();
  }

  // Back on the map (from My Reports, Profile, the report form...): statuses may have changed
  @override
  void didPopNext() => _loadMyReports();

  Future<void> _loadMyReports({bool manual = false}) async {
    // One request at a time; a second tap or return while loading is ignored
    if (_refreshingReports) return;
    setState(() => _refreshingReports = true);
    try {
      final reports = await (widget.loadReports?.call() ??
          _reports.listMine(accessToken: await accessToken()));
      if (!mounted) return;
      // Only the pins change, so the map keeps its position and zoom
      setState(() => _myReports = reports);
      if (manual) showPenguinSnack(context, 'Your reports are up to date.');
    } catch (_) {
      // Keep the pins already on the map; slightly old pins beat an empty map
      if (mounted) {
        showPenguinSnack(
          context,
          'Could not refresh your reports. Tap refresh to try again.',
          tone: PenguinTone.warning,
        );
      }
    } finally {
      if (mounted) setState(() => _refreshingReports = false);
    }
  }

  Future<void> _openReportForm() async {
    // didPopNext reloads the pins when the form closes, so a new report appears
    await Navigator.pushNamed(context, '/report');
  }

  Future<void> _loadUserLocation() async {
    if (_isLocating) return;
    setState(() {
      _isLocating = true;
      _locationError = null;
    });
    // A new request (e.g. the recenter button) restarts improving and following
    await _stopImproving();
    _followFixes = true;
    try {
      final service = LocationService();
      final position =
          await (widget.loadLocation?.call() ?? service.current());
      if (!mounted) return;
      setState(() => _isLocating = false);
      _showFix(position);
      // Injected test locations only improve if the test supplies better fixes
      final better = widget.improveLocation?.call(position) ??
          (widget.loadLocation == null ? service.improve(position) : null);
      if (better != null) {
        _improving = better.listen(
          _showFix,
          onDone: () {
            if (mounted) setState(() => _improving = null);
          },
        );
        setState(() {});
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLocating = false;
          _currentLocation = null;
          _accuracy = null;
          _locationError = e is LocationFailure
              ? e.message
              : 'Could not find your location. Retry location.';
        });
      }
    }
  }

  Future<void> _stopImproving() async {
    final improving = _improving;
    _improving = null;
    await improving?.cancel();
  }

  /// Shows a fix on the map, and zooms to it unless the user has moved the map.
  void _showFix(Position position) {
    if (!mounted) return;
    final point = LatLng(position.latitude, position.longitude);
    setState(() {
      _currentLocation = point;
      _accuracy = position.accuracy;
    });
    if (!_followFixes) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _followFixes) {
        _mapController.move(point, mapZoomForAccuracy(position.accuracy));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // An endDrawer makes the AppBar show a hamburger button on the right
      endDrawer: const PenguinMenu(),
      appBar: AppBar(
        titleSpacing: 16,
        title: const Row(
          children: [
            PenguinLogo(size: 34),
            SizedBox(width: 10),
            PenguinWordmark(fontSize: 22),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Refresh my reports',
            onPressed: _refreshingReports
                ? null
                : () => _loadMyReports(manual: true),
            icon: const Icon(Icons.refresh_rounded),
          ),
          // Giving the AppBar actions hides its automatic menu button, so add it back
          const EndDrawerButton(),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(4),
          child: _isLocating
              ? const LinearProgressIndicator(
                  minHeight: 4,
                  color: PenguinColors.yellow,
                  backgroundColor: PenguinColors.black,
                )
              : Container(height: 4, color: PenguinColors.yellow),
        ),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _isLocating ? null : _loadUserLocation,
        tooltip: 'Center on my location',
        backgroundColor: PenguinColors.blue,
        foregroundColor: PenguinColors.white,
        child: const Icon(Icons.my_location_rounded),
      ),
      body: LayoutBuilder(
        builder: (context, constraints) => Stack(
          children: [
            FlutterMap(
              mapController: _mapController,
              options: MapOptions(
                initialCenter: const LatLng(39.5, -98.35),
                initialZoom: 4,
                minZoom: penguinMinZoom,
                maxZoom: penguinMaxZoom,
                // Once the user pans or zooms, stop yanking the camera to new fixes
                onPositionChanged: (_, hasGesture) {
                  if (hasGesture) _followFixes = false;
                },
              ),
              children: [
                penguinTileLayer(),
                if (_currentLocation != null && _accuracy != null)
                  CircleLayer(
                    circles: [
                      CircleMarker(
                        point: _currentLocation!,
                        radius: _accuracy!,
                        useRadiusInMeter: true,
                        color: PenguinColors.blue.withValues(alpha: .12),
                        borderColor: PenguinColors.blue,
                        borderStrokeWidth: 1,
                      ),
                    ],
                  ),
                MarkerLayer(
                  markers: [
                    // The user's location is its own layer, drawn first, so the report
                    // pins (clustered below) stay visible and tappable above it.
                    if (_currentLocation != null)
                      Marker(
                        point: _currentLocation!,
                        width: 56,
                        height: 56,
                        alignment: Alignment.topCenter,
                        child: const Stack(
                          alignment: Alignment.center,
                          children: [
                            Icon(
                              Icons.location_on,
                              size: 52,
                              color: PenguinColors.blue,
                            ),
                            Positioned(
                              top: 9,
                              child: CircleAvatar(
                                radius: 11,
                                backgroundColor: PenguinColors.yellow,
                                child: CircleAvatar(
                                  radius: 6,
                                  backgroundColor: PenguinColors.orange,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
                MarkerClusterLayerWidget(
                  // The layer caches its markers, so rebuild it whenever a report
                  // is added or changes status (e.g. after a refresh)
                  key: ValueKey(
                    _myReports.map((r) => '${r.id}:${r.status}').join(','),
                  ),
                  options: MarkerClusterLayerOptions(
                    // Same look as the city map: nearby pins merge into a count
                    maxClusterRadius: 55,
                    size: const Size(44, 44),
                    maxZoom: penguinMaxZoom,
                    padding: const EdgeInsets.all(56),
                    showPolygon: false,
                    // Let each pin's own tap open its details sheet
                    markerChildBehavior: true,
                    // Clustering stays on at full zoom (the default switch-off is 20,
                    // past penguinMaxZoom), so pins at the exact same spot fan out
                    // into a ring when their cluster is tapped instead of stacking
                    spiderfyCluster: true,
                    builder: (context, markers) => Semantics(
                      button: true,
                      label: '${markers.length} reports. Tap to zoom in.',
                      child: Container(
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: PenguinColors.blue,
                          border: Border.all(color: PenguinColors.white, width: 2),
                        ),
                        child: Text(
                          '${markers.length}',
                          style: const TextStyle(
                            color: PenguinColors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                    markers: [
                      for (final report in _myReports)
                        reportMarker(
                          report,
                          () => showReportSheet(context, report),
                        ),
                    ],
                  ),
                ),
                const SimpleAttributionWidget(
                  source: Text('OpenStreetMap contributors'),
                ),
              ],
            ),
            Positioned(
              top: 8,
              left: 12,
              right: 12,
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _isLocating
                            ? 'Finding your location…'
                            : _locationError ??
                                  (_accuracy == null
                                      ? 'Your location has not been determined.'
                                      : 'Estimated accuracy: ${accuracyLabel(_accuracy!)}'
                                            '${_accuracy! > approximateLocationMetres ? '. Approximate location; review the report pin before submitting.' : ''}'
                                            '${_improving != null ? ' Improving accuracy…' : ''}'),
                      ),
                      if (!_isLocating && _locationError != null)
                        TextButton(
                          onPressed: _loadUserLocation,
                          child: const Text('Retry location'),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            if (_myReports.isNotEmpty)
              const Positioned(left: 12, bottom: 12, child: ReportPinLegend()),
            Positioned(
              left: _buttonPosition.dx,
              top: _buttonPosition.dy,
              child: GestureDetector(
                onPanUpdate: (details) {
                  // Keep the whole button on screen, however far it's dragged
                  final next = _buttonPosition + details.delta;
                  setState(() {
                    _buttonPosition = Offset(
                      next.dx.clamp(
                        0,
                        max(0, constraints.maxWidth - _reportButtonSize.width),
                      ),
                      next.dy.clamp(
                        0,
                        max(
                          0,
                          constraints.maxHeight - _reportButtonSize.height,
                        ),
                      ),
                    );
                  });
                },
                child: FloatingActionButton.extended(
                  heroTag: 'report_fab',
                  onPressed: _openReportForm,
                  shape: const StadiumBorder(
                    side: BorderSide(color: PenguinColors.black, width: 2),
                  ),
                  icon: const Icon(Icons.add_road_rounded),
                  label: const Text(
                    'Report Damage',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
