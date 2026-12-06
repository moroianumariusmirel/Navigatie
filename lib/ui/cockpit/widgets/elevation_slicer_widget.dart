import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../../../theme/app_colors.dart';
import '../../../theme/app_typography.dart';
import '../../../core/models/telemetry_data.dart';
import '../../../core/models/route_model.dart';
import '../../../core/models/elevation_point.dart';
import '../../../core/telemetry/telemetry_service.dart';

class ElevationSlicerWidget extends StatelessWidget {
  final TelemetryData telemetry;
  final RouteModel? route;
  final EdgeInsetsGeometry? margin;

  const ElevationSlicerWidget({
    super.key,
    required this.telemetry,
    this.route,
    this.margin = const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
  });

  @override
  Widget build(BuildContext context) {
    final effectiveRoute = route ?? RouteModel.sampleSchauinsland();
    final profile = effectiveRoute.elevationProfile;
    final slopeDist = TelemetryService.computeSlopeDistributionForRoute(route);

    return Container(
      margin: margin,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [
          BoxShadow(
            color: Color(0x33000000),
            blurRadius: 10,
            offset: Offset(0, 4),
          ),
        ],
        border: Border.all(
          color: AppColors.outlineVariant.withOpacity(0.25),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header Ribbon
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.show_chart, color: AppColors.secondaryFixed, size: 18),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        'ROUTE PROFILE & SLOPE SEVERITY',
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.labelCaps.copyWith(
                          color: AppColors.primary,
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Row(
                children: [
                  Text(
                    'ASCENT LEFT:',
                    style: AppTypography.microCaps.copyWith(
                      color: AppColors.onSurfaceVariant,
                      fontSize: 9,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '+${telemetry.ascentRemainingM.toInt()}m',
                    style: AppTypography.labelCaps.copyWith(
                      color: AppColors.primaryContainer,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ],
              ),
            ],
          ),

          const SizedBox(height: 8),

          // Vector Slicer Canvas with current position scrubber
          SizedBox(
            height: 100,
            width: double.infinity,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final canvasWidth = constraints.maxWidth;
                final progress = telemetry.progressPercentage;
                final needleX = canvasWidth * progress;
                // Clamp scrubber pill so it stays strictly within the card bounds
                final double pillLeft = (needleX - 45.0).clamp(2.0, math.max(2.0, canvasWidth - 145.0)).toDouble();

                return Stack(
                  children: [
                    Positioned.fill(
                      child: CustomPaint(
                        painter: _ElevationProfilePainter(
                          profile: profile,
                          progressRatio: progress,
                        ),
                      ),
                    ),

                    // Scrubber Pill
                    Positioned(
                      top: 2,
                      left: pillLeft,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: AppColors.secondaryContainer,
                          borderRadius: BorderRadius.circular(12),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x66000000),
                              blurRadius: 4,
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 5,
                              height: 5,
                              decoration: const BoxDecoration(
                                shape: BoxShape.circle,
                                color: AppColors.onSecondaryContainer,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              'YOU • KM ${telemetry.distanceTraveledKm.toStringAsFixed(1)} (${telemetry.currentElevationM.toInt()}m)',
                              style: AppTypography.microCaps.copyWith(
                                color: AppColors.onSecondaryContainer,
                                fontWeight: FontWeight.w900,
                                fontSize: 8,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),

          const SizedBox(height: 6),

          // Distance Reference Axis
          Builder(
            builder: (context) {
              final total = effectiveRoute.totalDistanceKm > 0
                  ? effectiveRoute.totalDistanceKm
                  : telemetry.totalDistanceKm;
              final d1 = (total * 0.33).toStringAsFixed(1);
              final d2 = (total * 0.66).toStringAsFixed(1);
              final dEnd = total.toStringAsFixed(1);

              return Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('0.0 km', style: AppTypography.microCaps.copyWith(fontSize: 9)),
                  Text('$d1 km', style: AppTypography.microCaps.copyWith(fontSize: 9)),
                  Text(
                    '$d2 km',
                    style: AppTypography.microCaps.copyWith(
                      fontSize: 9,
                      color: AppColors.secondaryFixed,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  Text(
                    '$dEnd km',
                    style: AppTypography.microCaps.copyWith(fontSize: 9),
                  ),
                ],
              );
            },
          ),

          const SizedBox(height: 8),

          const SizedBox(height: 8),

          // Proportional Slope Distribution Segmented Bar
          _SegmentedSlopeBar(distribution: slopeDist),

          const SizedBox(height: 6),

          // Pitch Gradient Color Code Legend with Dynamic Route Percentages
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _LegendItem(
                color: AppColors.slopeFlat,
                label: '0-3%',
                percent: (slopeDist.flatRollersPercentage * 100).round(),
              ),
              _LegendItem(
                color: AppColors.slopeModerate,
                label: '4-7%',
                percent: (slopeDist.moderateClimbPercentage * 100).round(),
              ),
              _LegendItem(
                color: AppColors.slopeSteep,
                label: '8-12%',
                percent: (slopeDist.steepAlpinePercentage * 100).round(),
              ),
              _LegendItem(
                color: AppColors.slopeExtreme,
                label: '15%+',
                percent: (slopeDist.extremeWallPercentage * 100).round(),
                isExtreme: true,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SegmentedSlopeBar extends StatelessWidget {
  final SlopeZoneDistribution distribution;

  const _SegmentedSlopeBar({required this.distribution});

  @override
  Widget build(BuildContext context) {
    final flatFlex = (distribution.flatRollersPercentage * 1000).round();
    final modFlex = (distribution.moderateClimbPercentage * 1000).round();
    final steepFlex = (distribution.steepAlpinePercentage * 1000).round();
    final extFlex = (distribution.extremeWallPercentage * 1000).round();
    final totalFlex = flatFlex + modFlex + steepFlex + extFlex;

    if (totalFlex <= 0) {
      return Container(
        height: 4,
        decoration: BoxDecoration(
          color: AppColors.surfaceContainerLowest,
          borderRadius: BorderRadius.circular(2),
        ),
      );
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: SizedBox(
        height: 4,
        child: Row(
          children: [
            if (flatFlex > 0)
              Expanded(
                flex: flatFlex,
                child: Container(color: AppColors.slopeFlat),
              ),
            if (modFlex > 0)
              Expanded(
                flex: modFlex,
                child: Container(color: AppColors.slopeModerate),
              ),
            if (steepFlex > 0)
              Expanded(
                flex: steepFlex,
                child: Container(color: AppColors.slopeSteep),
              ),
            if (extFlex > 0)
              Expanded(
                flex: extFlex,
                child: Container(color: AppColors.slopeExtreme),
              ),
          ],
        ),
      ),
    );
  }
}

class _LegendItem extends StatelessWidget {
  final Color color;
  final String label;
  final int? percent;
  final bool isExtreme;

  const _LegendItem({
    required this.color,
    required this.label,
    this.percent,
    this.isExtreme = false,
  });

  @override
  Widget build(BuildContext context) {
    final displayText = percent != null ? '$label • $percent%' : label;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 3.5),
        Text(
          displayText,
          style: AppTypography.microCaps.copyWith(
            fontSize: 8.0,
            fontWeight: FontWeight.w700,
            color: isExtreme && (percent ?? 0) > 0 ? AppColors.error : AppColors.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class _ElevationProfilePainter extends CustomPainter {
  final List<ElevationPoint> profile;
  final double progressRatio;

  _ElevationProfilePainter({
    required this.profile,
    required this.progressRatio,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (profile.isEmpty) return;

    double minEle = profile.first.elevationM;
    double maxEle = profile.first.elevationM;
    for (final pt in profile) {
      if (pt.elevationM < minEle) minEle = pt.elevationM;
      if (pt.elevationM > maxEle) maxEle = pt.elevationM;
    }

    final padding = math.max(30.0, (maxEle - minEle) * 0.12);
    final chartMin = (minEle - padding).clamp(0.0, double.infinity);
    final chartMax = maxEle + padding;
    final eleRange = (chartMax - chartMin) <= 0 ? 1.0 : (chartMax - chartMin);

    final maxDistance = profile.last.distanceKm <= 0 ? 1.0 : profile.last.distanceKm;

    final points = <Offset>[];
    for (final pt in profile) {
      final x = (pt.distanceKm / maxDistance) * size.width;
      final y = size.height - ((pt.elevationM - chartMin) / eleRange) * (size.height * 0.85);
      points.add(Offset(x, y));
    }

    // 1. Fill Area
    final fillPath = Path()..moveTo(0, size.height);
    for (final p in points) {
      fillPath.lineTo(p.dx, p.dy);
    }
    fillPath.lineTo(size.width, size.height);
    fillPath.close();

    final fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          AppColors.surfaceContainerHighest.withOpacity(0.8),
          AppColors.surfaceContainerLowest.withOpacity(0.3),
        ],
      ).createShader(Offset.zero & size);

    canvas.drawPath(fillPath, fillPaint);

    // 2. Multi-Color Segment Strokes based on actual route slope severity
    for (int i = 1; i < points.length; i++) {
      final pPrev = profile[i - 1];
      final pCurr = profile[i];
      final segGrade = TelemetryService.computeSegmentGrade(pPrev, pCurr);

      final Color segColor;
      if (segGrade < 4.0) {
        segColor = AppColors.slopeFlat;
      } else if (segGrade < 8.0) {
        segColor = AppColors.slopeModerate;
      } else if (segGrade < 15.0) {
        segColor = AppColors.slopeSteep;
      } else {
        segColor = AppColors.slopeExtreme;
      }

      final segPaint = Paint()
        ..color = segColor
        ..strokeWidth = 3.5
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;

      canvas.drawLine(points[i - 1], points[i], segPaint);
    }

    // 3. Grid Lines
    final gridPaint = Paint()
      ..color = AppColors.outlineVariant.withOpacity(0.3)
      ..strokeWidth = 0.5;

    canvas.drawLine(Offset(0, size.height * 0.3), Offset(size.width, size.height * 0.3), gridPaint);
    canvas.drawLine(Offset(0, size.height * 0.6), Offset(size.width, size.height * 0.6), gridPaint);

    // 4. User Position Needle
    final currentX = size.width * progressRatio;
    final needlePaint = Paint()
      ..color = AppColors.secondaryContainer
      ..strokeWidth = 1.5;

    // Dashed vertical line
    double startY = 0;
    while (startY < size.height) {
      canvas.drawLine(Offset(currentX, startY), Offset(currentX, startY + 4), needlePaint);
      startY += 8;
    }

    // Find point on curve at currentX
    double currentY = size.height * 0.5;
    for (int i = 0; i < points.length - 1; i++) {
      if (currentX >= points[i].dx && currentX <= points[i + 1].dx) {
        final segmentW = points[i + 1].dx - points[i].dx;
        final t = segmentW > 0 ? (currentX - points[i].dx) / segmentW : 0.0;
        currentY = points[i].dy + t * (points[i + 1].dy - points[i].dy);
        break;
      }
    }

    // Needle Disc positioned directly on the elevation curve
    canvas.drawCircle(
      Offset(currentX, currentY),
      5.0,
      Paint()..color = AppColors.secondaryContainer,
    );
    canvas.drawCircle(
      Offset(currentX, currentY),
      2.5,
      Paint()..color = Colors.white,
    );
  }

  @override
  bool shouldRepaint(covariant _ElevationProfilePainter oldDelegate) {
    return oldDelegate.progressRatio != progressRatio || oldDelegate.profile != profile;
  }
}
