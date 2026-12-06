import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' hide Path;
import '../../../theme/app_colors.dart';
import '../../../theme/app_typography.dart';
import '../../../core/models/telemetry_data.dart';
import '../../../core/models/maneuver_instruction.dart';
import '../../../core/models/route_model.dart';
import '../../../core/models/activity_type.dart';
import '../../../core/maps/osm_tile_providers.dart';
import '../../../core/navigation/audio_navigation_service.dart';
import '../../../core/offline/offline_download_service.dart';
import '../../../core/telemetry/telemetry_service.dart';
import 'turn_guidance_banner.dart';

class PerspectiveMapView extends StatefulWidget {
  final TelemetryData telemetry;
  final ManeuverInstruction maneuver;
  final RouteModel? route;
  final ActivityType activityType;
  final NavigationAudioMode audioMode;
  final ValueChanged<NavigationAudioMode>? onAudioModeChanged;
  final NavigationState navigationState;
  final VoidCallback? onPlayPause;
  final VoidCallback? onStop;
  final List<LatLng> recordedBreadcrumbs;

  const PerspectiveMapView({
    super.key,
    required this.telemetry,
    required this.maneuver,
    this.route,
    this.activityType = ActivityType.cycling,
    this.audioMode = NavigationAudioMode.voiceAndChimes,
    this.onAudioModeChanged,
    this.navigationState = NavigationState.stopped,
    this.onPlayPause,
    this.onStop,
    this.recordedBreadcrumbs = const [],
  });

  @override
  State<PerspectiveMapView> createState() => _PerspectiveMapViewState();
}

class _PerspectiveMapViewState extends State<PerspectiveMapView>
    with SingleTickerProviderStateMixin {
  late AnimationController _radarController;
  late final MapController _mapController;
  LatLng? _userPannedCenter;

  @override
  void initState() {
    super.initState();
    _mapController = MapController();
    _radarController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 3),
    )..repeat();
  }

  @override
  void didUpdateWidget(covariant PerspectiveMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final newPos = widget.telemetry.currentPosition;
    if (_userPannedCenter == null &&
        newPos != null &&
        newPos != oldWidget.telemetry.currentPosition) {
      _mapController.move(newPos, _mapController.camera.zoom);
    }
  }

  @override
  void dispose() {
    _radarController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isCycling = widget.activityType == ActivityType.cycling;
    final primaryTheme = isCycling ? AppColors.primaryContainer : AppColors.secondaryContainer;

    // Fallback to downloaded offline region center if GPS lock not yet acquired indoors/airplane mode
    final defaultPos = OfflineDownloadService().defaultOfflineCenter ?? const LatLng(45.5, 25.5);

    // Determine current user coordinate along route
    final userPos = widget.telemetry.currentPosition ??
        (widget.route?.coordinates.isNotEmpty == true
            ? widget.route!.coordinates.first
            : defaultPos);

    return Container(
      height: 380,
      width: double.infinity,
      color: AppColors.surfaceContainerLowest,
      child: Stack(
        children: [
          // 1. BASE LAYER: Live OpenStreetMap / Offline Vector PMTiles
          Positioned.fill(
            child: FlutterMap(
              mapController: _mapController,
              options: MapOptions(
                initialCenter: userPos,
                initialZoom: 14.2,
                initialRotation: 0.0,
                minZoom: 6.0,
                maxZoom: 19.0,
                onPositionChanged: (camera, hasGesture) {
                  if (hasGesture) {
                    _userPannedCenter = camera.center;
                  }
                },
                interactionOptions: const InteractionOptions(
                  flags: InteractiveFlag.pinchZoom | InteractiveFlag.drag,
                ),
              ),
              children: [
                // Dedicated OpenStreetMap tile provider (Seamlessly switches to Vector PMTiles if region is downloaded)
                ListenableBuilder(
                  listenable: OsmTileProviders.changeNotifier,
                  builder: (context, _) => OsmTileProviders.layerForActivity(
                    widget.activityType,
                    center: _userPannedCenter ?? userPos,
                  ),
                ),

                // Route Polyline with dual-pass neon glow
                if (widget.route != null && widget.route!.coordinates.isNotEmpty)
                  Builder(builder: (context) {
                    final routeColor = widget.route!.isGpxRoute ? AppColors.gpxRoute : primaryTheme;
                    return PolylineLayer(
                      polylines: [
                        Polyline(
                          points: widget.route!.coordinates,
                          strokeWidth: 8.0,
                          color: routeColor.withOpacity(0.35),
                        ),
                        Polyline(
                          points: widget.route!.coordinates,
                          strokeWidth: 4.0,
                          color: routeColor,
                        ),
                      ],
                    );
                  }),

                // Live Recorded Breadcrumbs (when tracking free walk or ride)
                if (widget.recordedBreadcrumbs.length >= 2)
                  PolylineLayer(
                    polylines: [
                      Polyline(
                        points: widget.recordedBreadcrumbs,
                        strokeWidth: 6.0,
                        color: AppColors.error.withOpacity(0.4),
                      ),
                      Polyline(
                        points: widget.recordedBreadcrumbs,
                        strokeWidth: 3.0,
                        color: AppColors.error,
                      ),
                    ],
                  ),

                // Live User Position Beacon with Heading Indicator
                MarkerLayer(
                  markers: [
                    Marker(
                      point: userPos,
                      width: 44,
                      height: 44,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          // Pulsing radar halo
                          AnimatedBuilder(
                            animation: _radarController,
                            builder: (context, child) {
                              return Container(
                                width: 28 + (_radarController.value * 16),
                                height: 28 + (_radarController.value * 16),
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: primaryTheme.withOpacity(1.0 - _radarController.value),
                                    width: 2,
                                  ),
                                ),
                              );
                            },
                          ),
                          // User beacon center with heading pointer
                          Transform.rotate(
                            angle: (widget.telemetry.currentHeadingDegrees * (math.pi / 180.0)),
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                // Pointer triangle
                                Transform.translate(
                                  offset: const Offset(0, -9),
                                  child: Icon(Icons.arrow_drop_up, color: primaryTheme, size: 22),
                                ),
                                Container(
                                  width: 16,
                                  height: 16,
                                  decoration: BoxDecoration(
                                    color: primaryTheme,
                                    shape: BoxShape.circle,
                                    border: Border.all(color: Colors.black, width: 2.5),
                                    boxShadow: const [
                                      BoxShadow(color: Colors.black54, blurRadius: 4),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // Translucent Tactical Radar Sweep Overlay over the Map
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedBuilder(
                animation: _radarController,
                builder: (context, child) {
                  return CustomPaint(
                    painter: _CockpitRadarSweepPainter(
                      progress: _radarController.value,
                      themeColor: primaryTheme,
                    ),
                  );
                },
              ),
            ),
          ),

          // 2. TOP HUD: Turn Guidance Banner
          Positioned(
            top: 12,
            left: 12,
            right: 12,
            child: TurnGuidanceBanner(
              maneuver: widget.maneuver,
              audioMode: widget.audioMode,
              onAudioModeChanged: widget.onAudioModeChanged,
              isOffRoute: widget.telemetry.isOffRoute,
              navigationState: widget.navigationState,
              onPlayPause: widget.onPlayPause,
              onStop: widget.onStop,
            ),
          ),

          // 5. BOTTOM RIGHT: Zoom Controls & Satellite Telemetry
          Positioned(
            bottom: 12,
            right: 12,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _MiniZoomButton(
                  icon: Icons.my_location,
                  onTap: () {
                    setState(() => _userPannedCenter = null);
                    _mapController.move(userPos, 16.0);
                    _mapController.rotate(0.0);
                  },
                ),
                const SizedBox(width: 4),
                _MiniZoomButton(
                  icon: Icons.add,
                  onTap: () {
                    final zoom = _mapController.camera.zoom;
                    _mapController.move(_mapController.camera.center, zoom + 1);
                  },
                ),
                const SizedBox(width: 4),
                _MiniZoomButton(
                  icon: Icons.remove,
                  onTap: () {
                    final zoom = _mapController.camera.zoom;
                    _mapController.move(_mapController.camera.center, zoom - 1);
                  },
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                  decoration: BoxDecoration(
                    color: AppColors.surfaceContainerLowest.withOpacity(0.92),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Text(
                    '${widget.telemetry.satellitesCount} SATS • ±${widget.telemetry.gpsAccuracyM}m',
                    style: AppTypography.microCaps.copyWith(
                      color: AppColors.onSurfaceVariant,
                      fontSize: 9,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniZoomButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;

  const _MiniZoomButton({required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.surfaceContainerLowest.withOpacity(0.92),
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          width: 26,
          height: 26,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppColors.outlineVariant.withOpacity(0.3)),
          ),
          child: Icon(icon, size: 14, color: AppColors.primary),
        ),
      ),
    );
  }
}

/// Translucent radar sweep line over the live map
class _CockpitRadarSweepPainter extends CustomPainter {
  final double progress;
  final Color themeColor;

  _CockpitRadarSweepPainter({required this.progress, required this.themeColor});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height * 0.55);
    final maxRadius = size.width * 0.45;

    final sweepPaint = Paint()
      ..color = themeColor.withOpacity(0.06)
      ..style = PaintingStyle.fill;

    const sweepAngle = math.pi * 0.35;
    final startAngle = (progress * 2 * math.pi) - (sweepAngle / 2);

    canvas.drawArc(
      Rect.fromCircle(center: center, radius: maxRadius),
      startAngle,
      sweepAngle,
      true,
      sweepPaint,
    );

    // Range rings
    final ringPaint = Paint()
      ..color = themeColor.withOpacity(0.12)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;

    canvas.drawCircle(center, maxRadius * 0.35, ringPaint);
    canvas.drawCircle(center, maxRadius * 0.70, ringPaint);
  }

  @override
  bool shouldRepaint(covariant _CockpitRadarSweepPainter oldDelegate) {
    return oldDelegate.progress != progress;
  }
}
