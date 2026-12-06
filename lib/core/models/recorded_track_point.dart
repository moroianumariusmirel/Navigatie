import 'package:latlong2/latlong.dart';

/// Represents a single recorded track point during a telemetry recording session
class RecordedTrackPoint {
  final LatLng point;
  final double elevation;
  final double speedKmH;
  final DateTime timestamp;

  const RecordedTrackPoint({
    required this.point,
    required this.elevation,
    required this.speedKmH,
    required this.timestamp,
  });
}
