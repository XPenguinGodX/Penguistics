import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:penguincity/config.dart';

class CityRouteService {
  CityRouteService({this.baseUrl = penApi, http.Client? client})
    : _client = client ?? http.Client();
  final String baseUrl;
  final http.Client _client;

  Future<Map<String, dynamic>> generate({
    required String token,
    required List<String> reportIds,
    required double latitude,
    required double longitude,
    required List<DateTime> departures,
  }) async {
    if (baseUrl.trim().isEmpty) {
      throw const RouteException('The API address is not configured.');
    }
    final response = await _client
        .post(
          Uri.parse('${baseUrl.replaceFirst(RegExp(r'/+$'), '')}/city/routes'),
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'reportIds': reportIds,
            'start': {'lat': latitude, 'long': longitude},
            'departures': departures
                .map((d) => d.toUtc().toIso8601String())
                .toList(),
          }),
        )
        .timeout(const Duration(seconds: 35));
    if (response.statusCode != 200) {
      throw RouteException(switch (response.statusCode) {
        400 =>
          'Check the stops, starting coordinate, and departure times. Use 2–10 local stops and 1–3 future times within seven days.',
        401 => 'Your session has expired. Sign out and log in again.',
        403 => 'Your account does not have city staff access.',
        404 =>
          'A selected report is no longer eligible. Return to the map and refresh.',
        429 => 'Too many route requests. Please wait before generating again.',
        _ => 'Route planning is unavailable. Please try again later.',
      });
    }
    final body = jsonDecode(response.body);
    if (body is! Map<String, dynamic> ||
        body['candidates'] is! List ||
        body['recommendedIndex'] is! int) {
      throw const FormatException('Invalid route response.');
    }
    return body;
  }

  void close() => _client.close();
}

class RouteException implements Exception {
  const RouteException(this.message);
  final String message;
}
