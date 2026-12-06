import 'package:latlong2/latlong.dart';
import '../location/location_service.dart';

class MapMatchResult {
  final LatLng snappedPosition;
  final double crossTrackDistanceMeters;
  final bool isOffRoute;
  final int nearestSegmentIndex;

  const MapMatchResult({
    required this.snappedPosition,
    required this.crossTrackDistanceMeters,
    required this.isOffRoute,
    required this.nearestSegmentIndex,
  });
}

class MapMatcher {
  static const double offRouteThresholdMeters = 30.0;

  MapMatchResult matchToRoute({
    required LatLng gpsPosition,
    required List<LatLng> routePoints,
  }) {
    final projection = LocationService.projectOntoRoute(gpsPosition, routePoints);
    return MapMatchResult(
      snappedPosition: projection.closestPoint,
      crossTrackDistanceMeters: projection.distanceOffRouteMeters,
      isOffRoute: projection.distanceOffRouteMeters > offRouteThresholdMeters,
      nearestSegmentIndex: projection.closestSegmentIndex,
    );
  }
}
