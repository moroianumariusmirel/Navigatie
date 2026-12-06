import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../theme/app_colors.dart';
import '../../../theme/app_typography.dart';
import '../../../core/telemetry/telemetry_service.dart';
import 'save_track_modal.dart';

class TrackRecordingTile extends StatefulWidget {
  final TelemetryService telemetryService;

  const TrackRecordingTile({
    super.key,
    required this.telemetryService,
  });

  @override
  State<TrackRecordingTile> createState() => _TrackRecordingTileState();
}

class _TrackRecordingTileState extends State<TrackRecordingTile>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulseController;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _pulseController.dispose();
    super.dispose();
  }

  String _formatDuration(Duration d) =>
      TelemetryService.formatDuration(d, clockFormat: true);

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.telemetryService,
      builder: (context, _) {
        final telemetry = widget.telemetryService;
        final isRec = telemetry.isRecording;
        final isPaused = telemetry.isRecordingPaused;
        final duration = telemetry.recordingDuration;
        final distanceKm = telemetry.recordedDistanceKm;
        final elevGainM = telemetry.recordedElevationGainM;
        final avgSpeed = telemetry.recordedAvgSpeedKmH;

        Color statusColor;
        String statusText;
        if (isRec && !isPaused) {
          statusColor = AppColors.error;
          statusText = 'RECORDING TRACK';
        } else if (isRec && isPaused) {
          statusColor = AppColors.tertiaryFixedDim;
          statusText = 'RECORDING PAUSED';
        } else {
          statusColor = AppColors.onSurfaceVariant;
          statusText = 'TRACK RECORDER';
        }

        return Container(
          key: const Key('metric_tile_track_recording'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isRec && !isPaused
              ? AppColors.error.withOpacity(0.6)
              : isPaused
                  ? AppColors.tertiaryFixedDim.withOpacity(0.6)
                  : AppColors.outlineVariant.withOpacity(0.3),
          width: isRec ? 1.4 : 1.0,
        ),
        boxShadow: [
          if (isRec && !isPaused)
            BoxShadow(
              color: AppColors.error.withOpacity(0.18),
              blurRadius: 12,
              offset: const Offset(0, 3),
            ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Top Header: Status Indicator & Elapsed Time
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (isRec && !isPaused)
                    AnimatedBuilder(
                      animation: _pulseController,
                      builder: (context, child) {
                        return Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: AppColors.error,
                            boxShadow: [
                              BoxShadow(
                                color: AppColors.error.withOpacity(0.3 + (_pulseController.value * 0.5)),
                                blurRadius: 4 + (_pulseController.value * 6),
                                spreadRadius: _pulseController.value * 2,
                              ),
                            ],
                          ),
                        );
                      },
                    )
                  else if (isPaused)
                    Container(
                      width: 10,
                      height: 10,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.tertiaryFixedDim,
                      ),
                    )
                  else
                    Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: AppColors.outline, width: 1.5),
                        color: Colors.transparent,
                      ),
                    ),
                  const SizedBox(width: 8),
                  Text(
                    statusText,
                    style: AppTypography.microCaps.copyWith(
                      color: statusColor,
                      fontSize: 10,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 0.8,
                    ),
                  ),
                ],
              ),

              // Duration Timer
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: AppColors.surfaceContainerHigh.withOpacity(0.6),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.timer_outlined,
                      size: 13,
                      color: isRec ? AppColors.onSurface : AppColors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      _formatDuration(duration),
                      style: AppTypography.dataMetricMd.copyWith(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: isRec ? AppColors.onSurface : AppColors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),

          const SizedBox(height: 12),

          // Middle Metrics Bar
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: AppColors.surfaceContainerHigh.withOpacity(0.4),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _MiniMetric(
                  label: 'DISTANCE',
                  value: distanceKm.toStringAsFixed(2),
                  unit: 'KM',
                  valueColor: isRec ? AppColors.primary : AppColors.onSurface,
                ),
                _MiniDivider(),
                _MiniMetric(
                  label: 'ASCENT',
                  value: '+${elevGainM.toInt()}',
                  unit: 'M',
                  valueColor: isRec ? AppColors.secondaryFixed : AppColors.onSurface,
                ),
                _MiniDivider(),
                _MiniMetric(
                  label: 'AVG SPEED',
                  value: avgSpeed.toStringAsFixed(1),
                  unit: 'KM/H',
                  valueColor: AppColors.onSurface,
                ),
              ],
            ),
          ),

          const SizedBox(height: 12),

          // Bottom Action Buttons
          if (!isRec)
            SizedBox(
              width: double.infinity,
              height: 40,
              child: ElevatedButton(
                key: const Key('track_recording_start_button'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primaryContainer,
                  foregroundColor: AppColors.onPrimaryContainer,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  elevation: 2,
                ),
                onPressed: () {
                  HapticFeedback.heavyImpact();
                  telemetry.startTrackRecording();
                  ScaffoldMessenger.of(context).hideCurrentSnackBar();
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('LIVE GPS TRACK RECORDING STARTED'),
                      duration: Duration(seconds: 2),
                      backgroundColor: AppColors.surfaceContainerHigh,
                    ),
                  );
                },
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.fiber_manual_record,
                      size: 16,
                      color: AppColors.error,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'START RECORDING',
                      style: AppTypography.labelCaps.copyWith(
                        fontWeight: FontWeight.w900,
                        fontSize: 12,
                        letterSpacing: 0.8,
                      ),
                    ),
                  ],
                ),
              ),
            )
          else ...[
            Row(
              children: [
                // Pause / Resume
                Expanded(
                  child: SizedBox(
                    height: 40,
                    child: OutlinedButton(
                      key: Key(isPaused ? 'track_recording_resume_button' : 'track_recording_pause_button'),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        side: BorderSide(
                          color: isPaused
                              ? AppColors.primary
                              : AppColors.outlineVariant.withOpacity(0.6),
                          width: 1.2,
                        ),
                        backgroundColor: isPaused
                            ? AppColors.primary.withOpacity(0.12)
                            : AppColors.surfaceContainerHigh.withOpacity(0.5),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      onPressed: () {
                        HapticFeedback.mediumImpact();
                        if (isPaused) {
                          telemetry.resumeTrackRecording();
                        } else {
                          telemetry.pauseTrackRecording();
                        }
                      },
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                            size: 16,
                            color: isPaused ? AppColors.primary : AppColors.onSurface,
                          ),
                          const SizedBox(width: 4),
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                isPaused ? 'RESUME' : 'PAUSE',
                                maxLines: 1,
                                style: AppTypography.labelCaps.copyWith(
                                  color: isPaused ? AppColors.primary : AppColors.onSurface,
                                  fontWeight: FontWeight.w800,
                                  fontSize: 10,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                const SizedBox(width: 8),

                // Stop & Save
                Expanded(
                  child: SizedBox(
                    height: 40,
                    child: ElevatedButton(
                      key: const Key('track_recording_stop_button'),
                      style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        backgroundColor: AppColors.errorContainer,
                        foregroundColor: AppColors.error,
                        elevation: 2,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      onPressed: () {
                        HapticFeedback.heavyImpact();
                        SaveTrackModal.show(context, telemetry);
                      },
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.stop_rounded, size: 16),
                          const SizedBox(width: 4),
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                'STOP & SAVE',
                                maxLines: 1,
                                style: AppTypography.labelCaps.copyWith(
                                  fontWeight: FontWeight.w900,
                                  fontSize: 10,
                                  color: AppColors.error,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
      );
      },
    );
  }
}

class _MiniMetric extends StatelessWidget {
  final String label;
  final String value;
  final String unit;
  final Color valueColor;

  const _MiniMetric({
    required this.label,
    required this.value,
    required this.unit,
    required this.valueColor,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: AppTypography.microCaps.copyWith(
            color: AppColors.onSurfaceVariant,
            fontSize: 8,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 2),
        Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              value,
              style: AppTypography.dataMetricMd.copyWith(
                fontSize: 15,
                fontWeight: FontWeight.w900,
                color: valueColor,
              ),
            ),
            const SizedBox(width: 2),
            Text(
              unit,
              style: AppTypography.microCaps.copyWith(
                fontSize: 8,
                color: AppColors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _MiniDivider extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      height: 20,
      color: AppColors.outlineVariant.withOpacity(0.35),
    );
  }
}
