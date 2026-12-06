import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import '../models/activity_type.dart';
import '../models/route_model.dart';
import '../models/elevation_point.dart';
import '../models/maneuver_instruction.dart';
import '../models/waypoint_model.dart';
import '../navigation/turn_navigation_engine.dart';
import 'routing_engine.dart';

class OsmRoutingService {
  static const Distance _distCalc = Distance();

  /// Testing or offline-forcing flag to simulate offline mode
  static bool simulatedOfflineMode = false;

  /// Flag to enable straight-line fallback route if no offline road map is available.
  /// Defaults to false so users receive clear error messages rather than misleading straight lines.
  static bool enableStraightLineFallback = false;

  /// Optional HTTP client override for testing or custom transport
  static http.Client? httpClientOverride;
  static http.Client get _client => httpClientOverride ?? http.Client();

  /// Calculates a real outdoor route through OpenStreetMap roads, tracks, and footpaths
  static Future<RouteModel> calculateRoute({
    required List<LatLng> points,
    required ActivityType activityType,
    String? customName,
  }) async {
    if (points.length < 2) {
      throw ArgumentError('At least 2 points (Start and Arrival) are required to calculate a route.');
    }

    final isCycling = activityType == ActivityType.cycling;
    final engine = isCycling ? 'routed-bike' : 'routed-foot';

    // Format coordinates: lon,lat;lon,lat;...
    final coordsParam = points.map((p) => '${p.longitude.toStringAsFixed(6)},${p.latitude.toStringAsFixed(6)}').join(';');
    final url = 'https://routing.openstreetmap.de/$engine/route/v1/driving/$coordsParam?overview=full&geometries=geojson&steps=true';

    bool shouldAttemptOffline = false;
    try {
      if (simulatedOfflineMode) {
        throw const SocketException('Simulated offline mode enabled');
      }

      final response = await _client.get(
        Uri.parse(url),
        headers: {
          'User-Agent': 'TrailPulse/1.0 (contact@trailpulse.app; outdoor-navigation)',
        },
      ).timeout(const Duration(seconds: 3));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        if (data['code'] == 'Ok' && data['routes'] != null && (data['routes'] as List).isNotEmpty) {
          final routeData = data['routes'][0];
          return await _parseOsrmRoute(routeData, points, activityType, customName);
        }
      }
      throw HttpException('Server returned non-200 status ${response.statusCode}');
    } on SocketException catch (_) {
      shouldAttemptOffline = true;
    } on TimeoutException catch (_) {
      shouldAttemptOffline = true;
    } on HttpException catch (_) {
      shouldAttemptOffline = true;
    } on http.ClientException catch (_) {
      shouldAttemptOffline = true;
    }

    if (shouldAttemptOffline) {
      // Network failed or offline: calculate using On-Device Offline Road Router!
      final offlineRouter = OnDeviceOfflineRouter();
      try {
        final profile = activityToProfile(activityType);
        final start = points.first;
        final destination = points.last;
        final waypoints = points.length > 2 ? points.sublist(1, points.length - 1) : null;

        return await offlineRouter.calculateRoute(
          start: start,
          destination: destination,
          profile: profile,
          waypoints: waypoints,
          customName: customName,
        );
      } catch (routerErr) {
        debugPrint('[OsmRoutingService] Offline road routing error: $routerErr');

        // If the offline router threw an OfflineRoutingException:
        if (routerErr is OfflineRoutingException) {
          if (enableStraightLineFallback) {
            return _generateOfflineFallbackRoute(points, activityType, customName);
          }
          rethrow;
        }
        if (enableStraightLineFallback) {
          return _generateOfflineFallbackRoute(points, activityType, customName);
        }
        rethrow;
      }
    }

    if (enableStraightLineFallback) {
      return _generateOfflineFallbackRoute(points, activityType, customName);
    }
    throw const OfflineRoutingException(
      type: OfflineRoutingErrorType.noMapDownloaded,
      message: 'Could not calculate route: online service unreachable and no offline road map available.',
    );
  }

  /// Queries Open-Meteo DEM Elevation API for real terrain elevations along [coords].
  /// Returns null if offline, timed out, or when using a test mock HTTP client.
  static Future<List<double>?> _fetchOnlineElevations(List<LatLng> coords) async {
    if (coords.isEmpty || simulatedOfflineMode || httpClientOverride != null) {
      return null;
    }
    try {
      // Open-Meteo supports up to 100 coordinates per request; sample if needed
      const maxBatch = 60;
      if (coords.length <= maxBatch) {
        final lats = coords.map((p) => p.latitude.toStringAsFixed(5)).join(',');
        final lons = coords.map((p) => p.longitude.toStringAsFixed(5)).join(',');
        final uri = Uri.parse('https://api.open-meteo.com/v1/elevation?latitude=$lats&longitude=$lons');
        final res = await _client.get(uri).timeout(const Duration(seconds: 2));
        if (res.statusCode == 200) {
          final json = jsonDecode(res.body);
          final list = json['elevation'];
          if (list is List && list.length == coords.length) {
            return list.map((e) => (e as num).toDouble()).toList();
          }
        }
        return null;
      }

      // Sample maxBatch points evenly and interpolate back to coords.length
      final sampled = <LatLng>[];
      for (int i = 0; i < maxBatch; i++) {
        final idx = ((i / (maxBatch - 1)) * (coords.length - 1)).round().clamp(0, coords.length - 1);
        sampled.add(coords[idx]);
      }
      final lats = sampled.map((p) => p.latitude.toStringAsFixed(5)).join(',');
      final lons = sampled.map((p) => p.longitude.toStringAsFixed(5)).join(',');
      final uri = Uri.parse('https://api.open-meteo.com/v1/elevation?latitude=$lats&longitude=$lons');
      final res = await _client.get(uri).timeout(const Duration(seconds: 2));
      if (res.statusCode == 200) {
        final json = jsonDecode(res.body);
        final list = json['elevation'];
        if (list is List && list.length == sampled.length) {
          final sampledEle = list.map((e) => (e as num).toDouble()).toList();
          final expanded = <double>[];
          for (int i = 0; i < coords.length; i++) {
            final pos = (i / (coords.length - 1)) * (sampledEle.length - 1);
            final lo = pos.floor().clamp(0, sampledEle.length - 1);
            final hi = pos.ceil().clamp(0, sampledEle.length - 1);
            final frac = pos - lo;
            expanded.add(sampledEle[lo] + (sampledEle[hi] - sampledEle[lo]) * frac);
          }
          return expanded;
        }
      }
    } catch (_) {
      // Ignore network/timeout errors and fall back to topographic model
    }
    return null;
  }

  static Future<RouteModel> _parseOsrmRoute(
    Map<String, dynamic> routeData,
    List<LatLng> originalWaypoints,
    ActivityType activityType,
    String? customName,
  ) async {
    final double totalDistanceM = (routeData['distance'] as num).toDouble();
    final double totalDistanceKm = double.parse((totalDistanceM / 1000.0).toStringAsFixed(1));
    final double durationSec = (routeData['duration'] as num).toDouble();

    final List rawCoords = routeData['geometry']['coordinates'] as List;
    final coordinates = <LatLng>[];
    final geoJsonElevations = <double>[];
    for (final c in rawCoords) {
      if (c is List && c.length >= 2) {
        coordinates.add(LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble()));
        if (c.length >= 3 && c[2] is num) {
          geoJsonElevations.add((c[2] as num).toDouble());
        }
      }
    }

    // Build route-specific elevation profile using GeoJSON 3D coords, online DEM, or topographic estimator
    final onlineElevations = geoJsonElevations.length == coordinates.length && geoJsonElevations.isNotEmpty
        ? geoJsonElevations
        : await _fetchOnlineElevations(coordinates);
    final elevationProfile = _synthesizeElevationProfile(
      coordinates,
      totalDistanceKm,
      elevations: onlineElevations,
    );

    double minEle = elevationProfile.first.elevationM;
    double maxEle = elevationProfile.first.elevationM;
    double totalAscent = 0.0;
    double totalDescent = 0.0;

    for (int i = 1; i < elevationProfile.length; i++) {
      final prev = elevationProfile[i - 1];
      final curr = elevationProfile[i];
      final diff = curr.elevationM - prev.elevationM;
      if (diff > 0) totalAscent += diff;
      if (diff < 0) totalDescent += diff.abs();
      if (curr.elevationM > maxEle) maxEle = curr.elevationM;
      if (curr.elevationM < minEle) minEle = curr.elevationM;
    }

    // Extract maneuvers from steps
    final maneuvers = <ManeuverInstruction>[];
    double accumulatedDistM = 0.0;
    int stepIdx = 0;
    if (routeData['legs'] != null) {
      for (final leg in routeData['legs'] as List) {
        if (leg['steps'] != null) {
          for (final step in leg['steps'] as List) {
            final double dist = (step['distance'] as num?)?.toDouble() ?? 0.0;
            final String name = step['name']?.toString() ?? 'Trail';
            final maneuverData = step['maneuver'];
            final String type = maneuverData != null ? (maneuverData['type']?.toString() ?? 'straight') : 'straight';
            final String modifier = maneuverData != null ? (maneuverData['modifier']?.toString() ?? '') : '';

            LatLng? stepCoord;
            if (maneuverData != null && maneuverData['location'] is List) {
              final loc = maneuverData['location'] as List;
              if (loc.length >= 2) {
                stepCoord = LatLng((loc[1] as num).toDouble(), (loc[0] as num).toDouble());
              }
            }

            accumulatedDistM += dist;

            maneuvers.add(ManeuverInstruction(
              distanceToManeuverMeters: dist.toInt(),
              distanceAlongRouteM: accumulatedDistM,
              stepIndex: stepIdx++,
              coordinate: stepCoord,
              maneuverType: _mapOsrmManeuver(type, modifier),
              instructionTitle: _buildInstructionTitle(type, modifier, name),
              trailName: name.isNotEmpty ? name : (activityType == ActivityType.cycling ? 'Cycle Track' : 'Alpine Trail'),
              surfaceType: activityType == ActivityType.cycling ? 'Compact Gravel' : 'Mountain Footpath',
              apexElevationM: maxEle,
            ));
          }
        }
      }
    }

    final durationHours = durationSec / 3600.0;
    final h = durationHours.floor();
    final m = ((durationHours - h) * 60).round();
    final durationStr = '${h}h ${m}m';

    final waypoints = <WaypointModel>[];
    for (int i = 0; i < originalWaypoints.length; i++) {
      final p = originalWaypoints[i];
      final isStart = i == 0;
      final isFinish = i == originalWaypoints.length - 1;
      final title = isStart
          ? 'Start Point'
          : isFinish
              ? 'Arrival Destination'
              : 'Stop Waypoint $i';
      final wpEle = OnDeviceOfflineRouter.estimateTopographicElevation(p).round();

      waypoints.add(WaypointModel(
        index: i + 1,
        title: title,
        description: '${p.latitude.toStringAsFixed(4)}, ${p.longitude.toStringAsFixed(4)}',
        elevation: '${wpEle}m',
        distance: '${(totalDistanceKm * (i / (originalWaypoints.length - 1))).toStringAsFixed(1)} km',
        type: isStart ? 'trailhead' : isFinish ? 'finish' : 'waypoint',
      ));
    }

    final routeName = customName ?? (activityType == ActivityType.cycling
        ? 'Custom Calculated Cycle Route'
        : 'Custom Calculated Hiking Trail');

    return RouteModel(
      id: 'osm_calc_${DateTime.now().millisecondsSinceEpoch}',
      name: routeName,
      activityType: activityType,
      totalDistanceKm: totalDistanceKm,
      totalAscentM: double.parse(totalAscent.toStringAsFixed(0)),
      totalDescentM: double.parse(totalDescent.toStringAsFixed(0)),
      maxElevationM: double.parse(maxEle.toStringAsFixed(0)),
      minElevationM: double.parse(minEle.toStringAsFixed(0)),
      estimatedDuration: durationStr,
      difficultyRating: activityType == ActivityType.cycling ? 'S1 • Snapped Cycle Track' : 'T2 • Snapped Mountain Trail',
      surfaceBreakdown: activityType == ActivityType.cycling
          ? const {
              'Compact Gravel': 0.55,
              'Asphalt Cycleway': 0.35,
              'Singletrack': 0.10,
            }
          : const {
              'Alpine Trail': 0.65,
              'Forest Path': 0.25,
              'Rocky Steps': 0.10,
            },
      elevationProfile: elevationProfile,
      maneuvers: maneuvers.length > 1
          ? maneuvers
          : TurnNavigationEngine.extractManeuversFromCoordinates(
              coordinates: coordinates,
              activityType: activityType,
              routeName: routeName,
            ),
      waypoints: waypoints,
      coordinates: coordinates,
    );
  }

  static RouteModel _generateOfflineFallbackRoute(
    List<LatLng> points,
    ActivityType activityType,
    String? customName,
  ) {
    final coordinates = <LatLng>[];
    double totalDistM = 0.0;

    for (int i = 0; i < points.length; i++) {
      coordinates.add(points[i]);
      if (i > 0) {
        totalDistM += _distCalc.as(LengthUnit.Meter, points[i - 1], points[i]);
      }
    }

    final totalKm = double.parse((totalDistM / 1000.0).toStringAsFixed(1));
    final elevationProfile = _synthesizeElevationProfile(coordinates, totalKm);
    double minEle = elevationProfile.first.elevationM;
    double maxEle = elevationProfile.first.elevationM;
    double totalAscent = 0.0;
    double totalDescent = 0.0;
    for (int i = 1; i < elevationProfile.length; i++) {
      final diff = elevationProfile[i].elevationM - elevationProfile[i - 1].elevationM;
      if (diff > 0) totalAscent += diff;
      if (diff < 0) totalDescent += diff.abs();
      if (elevationProfile[i].elevationM > maxEle) maxEle = elevationProfile[i].elevationM;
      if (elevationProfile[i].elevationM < minEle) minEle = elevationProfile[i].elevationM;
    }

    final durationHours = activityType == ActivityType.cycling ? totalKm / 18.0 : totalKm / 3.8;
    final h = durationHours.floor();
    final m = ((durationHours - h) * 60).round();

    final waypoints = <WaypointModel>[];
    for (int i = 0; i < points.length; i++) {
      final isStart = i == 0;
      final isFinish = i == points.length - 1;
      final wpEle = OnDeviceOfflineRouter.estimateTopographicElevation(points[i]).round();
      waypoints.add(WaypointModel(
        index: i + 1,
        title: isStart ? 'Start Point' : isFinish ? 'Arrival Destination' : 'Stop Point $i',
        elevation: '${wpEle}m',
        distance: '${(totalKm * (i / (points.length - 1))).toStringAsFixed(1)} km',
        type: isStart ? 'trailhead' : isFinish ? 'finish' : 'waypoint',
      ));
    }

    return RouteModel(
      id: 'offline_calc_${DateTime.now().millisecondsSinceEpoch}',
      name: customName ?? 'Custom Created Route',
      activityType: activityType,
      totalDistanceKm: totalKm,
      totalAscentM: double.parse(totalAscent.toStringAsFixed(0)),
      totalDescentM: double.parse(totalDescent.toStringAsFixed(0)),
      maxElevationM: double.parse(maxEle.toStringAsFixed(0)),
      minElevationM: double.parse(minEle.toStringAsFixed(0)),
      estimatedDuration: '${h}h ${m}m',
      difficultyRating: activityType == ActivityType.cycling ? 'S1 • Custom Bike Route' : 'T2 • Custom Trail',
      surfaceBreakdown: activityType == ActivityType.cycling
          ? const {'Gravel': 0.60, 'Asphalt': 0.30, 'Path': 0.10}
          : const {'Trail': 0.70, 'Gravel': 0.20, 'Rock': 0.10},
      elevationProfile: elevationProfile,
      maneuvers: TurnNavigationEngine.extractManeuversFromCoordinates(
        coordinates: coordinates,
        activityType: activityType,
        routeName: customName ?? 'Created Path',
      ),
      waypoints: waypoints,
      coordinates: coordinates,
    );
  }

  static List<ElevationPoint> _synthesizeElevationProfile(
    List<LatLng> coords,
    double totalDistKm, {
    List<double>? elevations,
  }) {
    return OnDeviceOfflineRouter.synthesizeElevationProfile(
      coords,
      totalDistKm,
      steps: 28,
      elevations: elevations,
    );
  }

  static ManeuverType _mapOsrmManeuver(String type, String modifier) {
    if (type.contains('arrive')) return ManeuverType.destination;
    if (modifier.contains('sharp right')) return ManeuverType.hairpinRight;
    if (modifier.contains('sharp left')) return ManeuverType.hairpinLeft;
    if (modifier.contains('slight right')) return ManeuverType.slightRight;
    if (modifier.contains('slight left')) return ManeuverType.slightLeft;
    if (modifier.contains('right')) return ManeuverType.turnRight;
    if (modifier.contains('left')) return ManeuverType.turnLeft;
    if (modifier.contains('uturn')) return ManeuverType.uTurn;
    return ManeuverType.straight;
  }

  static String _buildInstructionTitle(String type, String modifier, String name) {
    if (modifier.isNotEmpty) {
      final formattedMod = modifier.replaceAll('_', ' ').toUpperCase();
      return '$formattedMod ${name.isNotEmpty ? 'onto $name' : ''}'.trim();
    }
    return type.toUpperCase();
  }
}
