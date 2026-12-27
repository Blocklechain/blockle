// services/device_location.dart — the ONE place the app touches the device's
// location, and it touches it as little as possible.
//
// We want a COARSE jurisdiction (which US state), never a precise fix, so we
// ask for low accuracy and happily take a cached last-known position. Every
// path is fail-closed: service off, permission denied, permission permanently
// denied, timeout, or any error all return null, which the Marketplace treats
// as "hide the cannabis category" and "no delivery pin yet".
//
// Keeping geolocator behind this function means the controller (and its unit
// tests) never import the plugin.
library;

import 'package:geolocator/geolocator.dart';

import '../models/market.dart';

/// Resolve the device's approximate position, or null when unavailable/denied.
Future<GeoPoint?> resolveDeviceLocation() async {
  try {
    if (!await Geolocator.isLocationServiceEnabled()) return null;

    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      return null;
    }

    // Prefer a cached fix (instant, battery-free) before spending a GPS cycle.
    final last = await Geolocator.getLastKnownPosition();
    if (last != null) return GeoPoint(last.latitude, last.longitude);

    final pos = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.low,
        timeLimit: Duration(seconds: 8),
      ),
    );
    return GeoPoint(pos.latitude, pos.longitude);
  } catch (_) {
    return null;
  }
}

/// A PRECISE, fresh fix for live driver-location sharing. Unlike
/// [resolveDeviceLocation] (coarse jurisdiction), this asks for high accuracy
/// and a fresh position, because the customer's map needs the real pin. Still
/// fail-closed: service off / permission denied / timeout / error → null, and
/// the caller simply skips that update.
Future<GeoPoint?> resolveDeviceLocationPrecise() async {
  try {
    if (!await Geolocator.isLocationServiceEnabled()) return null;

    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      return null;
    }

    final pos = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        timeLimit: Duration(seconds: 12),
      ),
    );
    return GeoPoint(pos.latitude, pos.longitude);
  } catch (_) {
    return null;
  }
}
