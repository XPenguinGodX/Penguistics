import 'package:flutter/material.dart';

/// Tells pages when they become visible again after another page is closed.
/// Typed to PageRoute so closing a bottom sheet or dialog doesn't count.
final RouteObserver<PageRoute<dynamic>> routeObserver =
    RouteObserver<PageRoute<dynamic>>();
