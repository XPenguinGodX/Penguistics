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
      if (!position.latitude.isFinite ||
          !position.longitude.isFinite ||
          position.latitude.abs() > 90 ||
          position.longitude.abs() > 180 ||
          !position.accuracy.isFinite ||
          position.accuracy < 0) {
        throw const LocationFailure(
          'The device returned an invalid location. Retry location.',
        );
      }
      if (DateTime.now().difference(position.timestamp) >
          const Duration(minutes: 2)) {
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
}

String accuracyLabel(double metres) => metres >= 1000
    ? '${(metres / 1000).toStringAsFixed(1)} km'
    : '${metres.ceil()} m';
