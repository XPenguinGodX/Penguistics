import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:penguin/services/auth_session.dart';
import 'package:penguin/services/location_service.dart';
import 'package:penguin/services/report_service.dart';
import 'package:penguin/widgets/penguin_menu.dart';
import 'package:penguin/widgets/report_pins.dart';
import 'package:penguin_shared/penguin_shared.dart';

class Home extends StatefulWidget {
  const Home({super.key, this.loadLocation});
  final Future<Position> Function()? loadLocation;

  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final MapController _mapController = MapController();
  LatLng? _currentLocation;
  double? _accuracy;
  String? _locationError;
  bool _isLocating = false;
  Offset _buttonPosition = const Offset(20, 100);
  // Roughly the size of the "Report Damage" button, used to keep it on screen
  static const _reportButtonSize = Size(200, 56);
  final ReportService _reports = ReportService();
  List<ReportSummary> _myReports = const [];

  @override
  void initState() {
    super.initState();
    _loadUserLocation();
    _loadMyReports();
  }

  @override
  void dispose() {
    _mapController.dispose();
    _reports.close();
    super.dispose();
  }

  Future<void> _loadMyReports() async {
    try {
      final reports = await _reports.listMine(accessToken: await accessToken());
      if (mounted) setState(() => _myReports = reports);
    } catch (_) {
      // The map still works without pins, so this is a gentle note, not an error
      if (mounted) {
        showPenguinSnack(context, 'Could not load your reports right now.');
      }
    }
  }

  Future<void> _openReportForm() async {
    await Navigator.pushNamed(context, '/report');
    // Coming back from the form: refresh so a new report shows up as a pin
    if (mounted) _loadMyReports();
  }

  Future<void> _loadUserLocation() async {
    if (_isLocating) return;
    setState(() {
      _isLocating = true;
      _locationError = null;
    });
    try {
      final position =
          await (widget.loadLocation?.call() ?? LocationService().current());
      final userLatLng = LatLng(position.latitude, position.longitude);

      if (mounted) {
        setState(() {
          _currentLocation = userLatLng;
          _accuracy = position.accuracy;
          _isLocating = false;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _mapController.move(userLatLng, position.accuracy > 1000 ? 12 : 17);
          }
        });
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
                    // Draw location first so report pins stay visible and tappable above it.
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
                    for (final report in _myReports)
                      reportMarker(
                        report,
                        () => showReportSheet(context, report),
                      ),
                  ],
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
                                      : 'Estimated accuracy: ${accuracyLabel(_accuracy!)}${_accuracy! > 100 ? '. Approximate location; review the report pin before submitting.' : ''}'),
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
