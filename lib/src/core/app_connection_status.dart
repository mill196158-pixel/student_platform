import 'dart:async';

import 'package:flutter/widgets.dart';

/// Reachability of the app server, independent of account and chat rights.
class AppConnectionStatus extends ValueNotifier<bool?> {
  AppConnectionStatus(this._probe) : super(null);

  final Future<bool> Function() _probe;
  Timer? _timer;
  int _generation = 0;
  int? _checkingGeneration;

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    if (_timer != null) return;
    _timer = Timer.periodic(const Duration(seconds: 4), (_) {
      unawaited(refresh());
    });
    unawaited(refresh());
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (hasListeners || _timer == null) return;
    _stop();
    value = null;
  }

  Future<void> refresh() async {
    final generation = _generation;
    if (!hasListeners || _checkingGeneration == generation) return;
    _checkingGeneration = generation;
    bool reachable;
    try {
      reachable = await Future<bool>.sync(_probe);
    } catch (_) {
      reachable = false;
    } finally {
      if (_checkingGeneration == generation) _checkingGeneration = null;
    }
    if (generation == _generation && hasListeners) value = reachable;
  }

  void _stop() {
    _generation++;
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }
}

class AppConnectionStatusHost extends StatefulWidget {
  const AppConnectionStatusHost({super.key, required this.probe, required this.child});

  final Future<bool> Function()? probe;
  final Widget child;

  static AppConnectionStatus? maybeRead(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_ConnectionStatusScope>()?.status;

  static AppConnectionStatus? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_ConnectionStatusScope>()?.status;

  @override
  State<AppConnectionStatusHost> createState() => _AppConnectionStatusHostState();
}

class _AppConnectionStatusHostState extends State<AppConnectionStatusHost> {
  AppConnectionStatus? _status;

  @override
  void initState() {
    super.initState();
    _bindProbe();
  }

  @override
  void didUpdateWidget(covariant AppConnectionStatusHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.probe, widget.probe)) _bindProbe();
  }

  void _bindProbe() {
    _status?.dispose();
    final probe = widget.probe;
    _status = probe == null ? null : AppConnectionStatus(probe);
  }

  @override
  void dispose() {
    _status?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _ConnectionStatusScope(status: _status, child: widget.child);
}

class _ConnectionStatusScope extends InheritedWidget {
  const _ConnectionStatusScope({required this.status, required super.child});

  final AppConnectionStatus? status;

  @override
  bool updateShouldNotify(_ConnectionStatusScope oldWidget) =>
      !identical(status, oldWidget.status);
}
