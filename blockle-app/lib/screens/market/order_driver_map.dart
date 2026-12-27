// screens/market/order_driver_map.dart — the Uber-Eats-style live map for an
// out-for-delivery order: the driver's moving pin and the customer's dropoff
// pin on OpenStreetMap raster tiles (the same no-Google-SDK stack the rest of
// the Marketplace uses). It re-frames as the driver's location updates.
library;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../models/market.dart' show GeoPoint;
import '../../models/order.dart' show fitPoints;
import '../../theme.dart';
import '../../ui/tokens.dart';

class OrderDriverMap extends StatefulWidget {
  const OrderDriverMap({
    super.key,
    required this.driver,
    this.dropoff,
    this.height = 260,
  });

  final GeoPoint driver;
  final GeoPoint? dropoff;
  final double height;

  @override
  State<OrderDriverMap> createState() => _OrderDriverMapState();
}

class _OrderDriverMapState extends State<OrderDriverMap> {
  final MapController _map = MapController();

  List<GeoPoint> get _points =>
      [widget.driver, if (widget.dropoff != null) widget.dropoff!];

  @override
  void didUpdateWidget(covariant OrderDriverMap old) {
    super.didUpdateWidget(old);
    // Re-frame when the driver (or dropoff) moves.
    if (old.driver.lat != widget.driver.lat ||
        old.driver.lng != widget.driver.lng) {
      final fit = fitPoints(_points);
      // Guard: MapController throws if the map isn't mounted yet.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        try {
          _map.move(LatLng(fit.center.lat, fit.center.lng), fit.zoom);
        } catch (_) {/* map not ready — initialCenter already frames it */}
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final fit = fitPoints(_points);
    final markers = <Marker>[
      Marker(
        point: LatLng(widget.driver.lat, widget.driver.lng),
        width: 46,
        height: 46,
        child: const _DriverPin(),
      ),
      if (widget.dropoff != null)
        Marker(
          point: LatLng(widget.dropoff!.lat, widget.dropoff!.lng),
          width: 44,
          height: 44,
          alignment: Alignment.topCenter,
          child: const _DropoffPin(),
        ),
    ];

    return ClipRRect(
      borderRadius: BkRadius.brLg,
      child: SizedBox(
        height: widget.height,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BkRadius.brLg,
            border: Border.all(color: Bk.borderHair),
          ),
          child: FlutterMap(
            mapController: _map,
            options: MapOptions(
              initialCenter: LatLng(fit.center.lat, fit.center.lng),
              initialZoom: fit.zoom,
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
              MarkerLayer(markers: markers),
              const RichAttributionWidget(
                attributions: [
                  TextSourceAttribution('© OpenStreetMap contributors'),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DriverPin extends StatelessWidget {
  const _DriverPin();
  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: Bk.brand,
          shape: BoxShape.circle,
          border: Border.all(color: Bk.bgBase, width: 3),
          boxShadow: Bk.softShadow,
        ),
        child: const Icon(Icons.local_shipping_rounded,
            size: 22, color: Colors.white),
      );
}

class _DropoffPin extends StatelessWidget {
  const _DropoffPin();
  @override
  Widget build(BuildContext context) =>
      const Icon(Icons.home_rounded, size: 34, color: Bk.brandAlt);
}
