// screens/market/market_map.dart — the Marketplace map.
//
// OpenStreetMap raster tiles via flutter_map. No google_maps_flutter, so there
// is no Google Maps SDK, no advertising id, nothing that phones home about
// where the user shops — the only outbound request is the tile fetch, with a
// generic app User-Agent (never the user's name or account).
//
// Draws: a marker per locatable store, a distinct pin for the resident's
// delivery address, and a translucent coverage circle for each delivery store's
// radius. Tapping a store marker calls [onTapStore].
library;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../models/market.dart';
import '../../theme.dart';
import '../../ui/motion.dart';
import '../../ui/tokens.dart';

class MarketMap extends StatelessWidget {
  const MarketMap({
    super.key,
    required this.stores,
    this.deliveryAddress,
    this.devicePoint,
    required this.onTapStore,
  });

  final List<MarketStore> stores;
  final GeoPoint? deliveryAddress;
  final GeoPoint? devicePoint;
  final ValueChanged<MarketStore> onTapStore;

  static const _usCenter = LatLng(39.5, -98.35);

  LatLng get _center {
    final a = deliveryAddress ?? devicePoint;
    if (a != null) return LatLng(a.lat, a.lng);
    for (final s in stores) {
      if (s.location != null) return LatLng(s.location!.lat, s.location!.lng);
    }
    return _usCenter;
  }

  double get _zoom {
    final a = deliveryAddress ?? devicePoint;
    final anyStore = stores.any((s) => s.location != null);
    if (a != null || anyStore) return 11;
    return 4; // whole-country view when we have nothing to anchor on
  }

  @override
  Widget build(BuildContext context) {
    final located = stores.where((s) => s.location != null).toList();

    final circles = <CircleMarker>[
      for (final s in located)
        if (s.delivery && s.deliveryRadiusMi > 0)
          CircleMarker(
            point: LatLng(s.location!.lat, s.location!.lng),
            radius: s.deliveryRadiusMi * 1609.34, // miles → metres
            useRadiusInMeter: true,
            color: Bk.brand.withValues(alpha: 0.08),
            borderColor: Bk.brand.withValues(alpha: 0.35),
            borderStrokeWidth: 1,
          ),
    ];

    final markers = <Marker>[
      for (final s in located)
        Marker(
          point: LatLng(s.location!.lat, s.location!.lng),
          width: 40,
          height: 40,
          alignment: Alignment.topCenter,
          child: _StorePin(onTap: () => onTapStore(s)),
        ),
      if (deliveryAddress != null)
        Marker(
          point: LatLng(deliveryAddress!.lat, deliveryAddress!.lng),
          width: 44,
          height: 44,
          child: const _HomePin(),
        ),
    ];

    return ClipRRect(
      borderRadius: BkRadius.brLg,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BkRadius.brLg,
          border: Border.all(color: Bk.borderHair),
        ),
        child: FlutterMap(
          options: MapOptions(
            initialCenter: _center,
            initialZoom: _zoom,
            interactionOptions: const InteractionOptions(
              flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
            ),
          ),
          children: [
            TileLayer(
              urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
              userAgentPackageName: 'org.blockle.app',
              tileProvider: NetworkTileProvider(),
              maxZoom: 19,
            ),
            if (circles.isNotEmpty) CircleLayer(circles: circles),
            MarkerLayer(markers: markers),
            // OSM attribution is required by the tile usage policy.
            const RichAttributionWidget(
              attributions: [
                TextSourceAttribution('© OpenStreetMap contributors'),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _StorePin extends StatelessWidget {
  const _StorePin({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: () {
          BkHaptics.select();
          onTap();
        },
        behavior: HitTestBehavior.opaque,
        child: const Icon(Icons.location_on, size: 34, color: Bk.brand),
      );
}

class _HomePin extends StatelessWidget {
  const _HomePin();

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: Bk.brandAlt,
          shape: BoxShape.circle,
          border: Border.all(color: Bk.bgBase, width: 2),
          boxShadow: Bk.softShadow,
        ),
        child: const Icon(Icons.home_rounded, size: 22, color: Bk.textOnAccent2),
      );
}
