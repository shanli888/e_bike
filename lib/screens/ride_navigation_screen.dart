import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/ride_record.dart';
import '../services/ble_service.dart';
import '../services/gps_service.dart';
import '../services/ride_recorder.dart';
import '../theme/dashboard_theme.dart';
import '../widgets/navigation_map_view.dart';

class RideNavigationScreen extends StatefulWidget {
  const RideNavigationScreen({
    super.key,
    required this.active,
    required this.onStartRide,
    this.trackToNavigate,
    this.mapBuilder,
    this.onCueChanged,
  });

  final bool active;
  final Future<void> Function() onStartRide;
  final RideSession? trackToNavigate;
  final NavigationMapBuilder? mapBuilder;
  final ValueChanged<NavigationCue?>? onCueChanged;

  @override
  State<RideNavigationScreen> createState() => _RideNavigationScreenState();
}

class _RideNavigationScreenState extends State<RideNavigationScreen> {
  late final GpsService _gps;
  late final RideRecorder _recorder;
  bool _guiding = false;
  bool _waitingForMovement = false;
  DateTime? _lastSampleTime;
  int _movingSamples = 0;

  void _onGuidanceChanged(bool guiding) {
    if (_guiding != guiding) {
      _guiding = guiding;
      if (!widget.active) _syncMapWatching();
    }
    _waitingForMovement = guiding && _recorder.isIdle;
    _lastSampleTime = _gps.lastPosition?.timestamp;
    _movingSamples = 0;
  }

  void _onRecorderChanged() {
    if (_recorder.isActive) _waitingForMovement = false;
  }

  void _onLocationChanged() {
    if (!_waitingForMovement) return;
    final position = _gps.lastPosition;
    if (position == null) {
      _movingSamples = 0;
      return;
    }
    final previousTime = _lastSampleTime;
    if (previousTime != null && !position.timestamp.isAfter(previousTime)) {
      return;
    }
    _lastSampleTime = position.timestamp;
    if (previousTime != null &&
        position.timestamp.difference(previousTime) >
            const Duration(seconds: 5)) {
      _movingSamples = 0;
    }
    final speed = position.speed * 3.6;
    if (position.accuracy > 25 || !speed.isFinite || speed < 4 || speed > 120) {
      _movingSamples = 0;
      return;
    }
    if (++_movingSamples < 2) return;
    _waitingForMovement = false;
    unawaited(widget.onStartRide());
  }

  @override
  void initState() {
    super.initState();
    _gps = context.read<GpsService>()..addListener(_onLocationChanged);
    _recorder = context.read<RideRecorder>()..addListener(_onRecorderChanged);
    if (widget.active) _syncMapWatching();
  }

  @override
  void didUpdateWidget(covariant RideNavigationScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) {
      _movingSamples = 0;
      _lastSampleTime = _gps.lastPosition?.timestamp;
      _syncMapWatching();
    }
  }

  void _syncMapWatching() {
    // GPS can notify inherited listeners synchronously when the stream stops.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_gps.setMapWatching(widget.active || _guiding));
    });
  }

  @override
  void dispose() {
    _gps.removeListener(_onLocationChanged);
    _recorder.removeListener(_onRecorderChanged);
    if ((widget.active || _guiding) && _gps.mapWatching) {
      unawaited(Future.microtask(() => _gps.setMapWatching(false)));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final gps = context.watch<GpsService>();
    final ble = context.watch<BleService>();
    final bike = ble.bikeData;
    final speed = ble.isConnected &&
            gps.source == SpeedSource.bluetooth &&
            bike.speedAvailable
        ? bike.speed
        : gps.speedKmh;
    final speedLabel = speed != null && speed.isFinite && speed >= 0
        ? speed.toStringAsFixed(0)
        : '—';

    return SafeArea(
      top: false,
      bottom: false,
      child: Stack(
        fit: StackFit.expand,
        children: [
          NavigationMapView(
            gps: gps,
            active: widget.active,
            trackToNavigate: widget.trackToNavigate,
            mapBuilder: widget.mapBuilder,
            onGuidanceChanged: _onGuidanceChanged,
            onCueChanged: widget.onCueChanged,
          ),
          Positioned(
            left: 12,
            bottom: 32,
            child: Material(
              color: DashColors.card,
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: speedLabel,
                        style: const TextStyle(
                            fontSize: 30, fontWeight: FontWeight.w700),
                      ),
                      const TextSpan(
                          text: ' km/h', style: TextStyle(fontSize: 12)),
                    ],
                  ),
                  key: const ValueKey('navigation-speed'),
                  style: const TextStyle(color: DashColors.txt),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
