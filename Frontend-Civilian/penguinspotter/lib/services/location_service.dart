import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

class LocationFailure implements Exception {
  const LocationFailure(this.message);
  final String message;
}

const locationPermissionHelp =
    'Location access is blocked. Allow Location for this website in your browser settings, '
    'and allow the browser in your device Location Services. '
    'On iPhone, check Safari Websites in Settings > Privacy & Security > Location Services. '
    'Then return here and tap Retry location.';

class LocationService {
  LocationService({GeolocatorPlatform? platform, bool? web})
    : _platform = platform ?? GeolocatorPlatform.instance,
      _web = web ?? kIsWeb;
  final GeolocatorPlatform _platform;
  final bool _web;

  Future<Position> current() async {
    try {
      // On web, request the position directly. The Permissions API is not available
      // in every browser, and the web plugin's requestPermission collapses all
      // positioning errors (including unavailable/timeouts) into deniedForever.
      if (!_web) {
        if (!await _platform.isLocationServiceEnabled()) {
          throw const LocationFailure(
            'Location Services are off. Enable them in device settings and retry.',
          );
        }
        var permission = await _platform.checkPermission();
        if (permission == LocationPermission.denied) {
          permission = await _platform.requestPermission();
        }
        if (permission == LocationPermission.denied ||
            permission == LocationPermission.deniedForever) {
          throw const LocationFailure(locationPermissionHelp);
        }
      }
      final settings = _web
          ? WebSettings(
              accuracy: LocationAccuracy.high,
              maximumAge: Duration.zero,
              timeLimit: const Duration(seconds: 25),
            )
          : const LocationSettings(
              accuracy: LocationAccuracy.high,
              timeLimit: Duration(seconds: 25),
            );
      final position = await _platform.getCurrentPosition(
        locationSettings: settings,
      );
      if (!_isValid(position)) {
        throw const LocationFailure(
          'The device returned an invalid location. Retry location.',
        );
      }
      if (_isOld(position)) {
        throw const LocationFailure(
          'The device returned an old location. Retry for a fresh position.',
        );
      }
      return position;
    } on PermissionDeniedException {
      throw const LocationFailure(locationPermissionHelp);
    } on LocationServiceDisabledException {
      throw const LocationFailure(
        'Location Services are off. Enable them in device settings and retry.',
      );
    } on TimeoutException {
      throw const LocationFailure(
        'Finding your location timed out. Try again near a window or outdoors.',
      );
    } on LocationFailure {
      rethrow;
    } catch (_) {
      throw const LocationFailure(
        'Your device could not determine a location. Check Location Services and retry.',
      );
    }
  }

  /// Keeps listening after a first fix and emits only fixes more accurate than
  /// the best so far. Browsers (laptops especially) often answer first with a
  /// rough network estimate and only later with a Wi-Fi or GPS-based one.
  ///
  /// Ends once a fix is within [goalMetres], after [window], or on any error,
  /// so it never keeps positioning (and the battery) running for long.
  /// Callers that permission-checked via [current] can call this directly.
  Stream<Position> improve(
    Position first, {
    double goalMetres = 30,
    Duration window = const Duration(seconds: 60),
  }) async* {
    if (first.accuracy <= goalMetres) return;
    var best = first.accuracy;
    final deadline = DateTime.now().add(window);
    final settings = _web
        // No timeLimit here: on a stream it would mean "between updates"
        ? WebSettings(accuracy: LocationAccuracy.high, maximumAge: Duration.zero)
        : const LocationSettings(accuracy: LocationAccuracy.high);
    try {
      await for (final position
          in _platform
              .getPositionStream(locationSettings: settings)
              // Give up if the device goes quiet for the whole window
              .timeout(window)) {
        if (DateTime.now().isAfter(deadline)) break;
        if (!_isValid(position) ||
            _isOld(position) ||
            position.accuracy >= best) {
          continue;
        }
        best = position.accuracy;
        yield position;
        if (best <= goalMetres) break;
      }
    } catch (_) {
      // Improving is a bonus: on any failure the caller keeps its current fix
    }
  }

  static bool _isValid(Position p) =>
      p.latitude.isFinite &&
      p.longitude.isFinite &&
      p.latitude.abs() <= 90 &&
      p.longitude.abs() <= 180 &&
      p.accuracy.isFinite &&
      p.accuracy >= 0;

  static bool _isOld(Position p) =>
      DateTime.now().difference(p.timestamp) > const Duration(minutes: 2);
}

String accuracyLabel(double metres) => metres >= 1000
    ? '${(metres / 1000).toStringAsFixed(1)} km'
    : '${metres.ceil()} m';

/// How close the map zooms to the user's fix. A rough fix shows a few
/// neighbourhoods instead of a whole city; precise fixes show the street.
double mapZoomForAccuracy(double metres) {
  if (metres <= 100) return 17;
  if (metres <= 500) return 16;
  if (metres <= 1500) return 15;
  return 14;
}

/// Fixes rougher than this ask the user to check the damage pin.
const double approximateLocationMetres = 100;

/// An on-site report with a rough fix should have its pin checked first,
/// so a laptop's network estimate isn't sent as the damage location.
bool shouldReviewPin({required bool remote, required double? accuracy}) =>
    !remote && accuracy != null && accuracy > approximateLocationMetres;
