// Benchmark entry point for the Flutter PC app.
//
// It calls the real `lib/main_ui.dart` main() — the exact startup path of the
// release app — then measures what the Rust chat screen measures: time to the
// first painted frame, RSS at first frame and after the model list arrives,
// and frame intervals while the message list is scrolled for four seconds.
//
// Build with:
//   flutter build linux --release -t nexus_rust_ui/bench/flutter_bench.dart
// Run with the same environment as the Rust app; one NEXUS_BENCH_JSON line is
// printed before the process exits.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:nexus/main_ui.dart' as shell;

const Duration kIdleBeforeScroll = Duration(milliseconds: 1500);
const Duration kScrollDuration = Duration(seconds: 4);
const double kScrollSpeed = 600.0;
const Duration kListSampleDelay = Duration(milliseconds: 500);

int rssKb() {
  try {
    final String status = File('/proc/self/status').readAsStringSync();
    for (final String line in status.split('\n')) {
      if (line.startsWith('VmRSS:')) {
        final List<String> parts = line.split(RegExp(r'\s+'));
        if (parts.length >= 2) return int.tryParse(parts[1]) ?? 0;
      }
    }
  } catch (_) {}
  return 0;
}

String? chipLabel() {
  String? result;
  void collect(Element element) {
    if (result != null) return;
    final Widget widget = element.widget;
    if (widget is Text) {
      result = widget.data;
      return;
    }
    element.visitChildren(collect);
  }

  void visit(Element element) {
    if (result != null) return;
    final Key? key = element.widget.key;
    if (key is ValueKey<String> && key.value == 'hive-chip') {
      element.visitChildren(collect);
      return;
    }
    element.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  return result;
}

ScrollPosition? threadPosition() {
  ScrollPosition? found;
  void visit(Element element) {
    if (found != null) return;
    final State? state = element is StatefulElement ? element.state : null;
    if (state is ScrollableState) {
      final ScrollPosition pos = state.position;
      if (pos.axis == Axis.vertical &&
          pos.hasContentDimensions &&
          pos.maxScrollExtent > 1000) {
        found = pos;
        return;
      }
    }
    element.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  return found;
}

double percentile(List<double> sorted, double p) {
  if (sorted.isEmpty) return 0;
  final int index = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
  return sorted[index];
}

Future<void> main() async {
  shell.main();
  await WidgetsBinding.instance.waitUntilFirstFrameRasterized;
  final DateTime firstWall = DateTime.now();
  final int firstEpoch = firstWall.millisecondsSinceEpoch;
  int rssFirst = rssKb();
  double? listReadyMs;
  int rssList = 0;
  int rssSteady = 0;
  bool steadySampled = false;
  final List<int> frameStarts = <int>[];
  final List<ui.FrameTiming> timings = <ui.FrameTiming>[];
  bool scrolling = false;
  bool done = false;
  double scrollPx = 0;

  SchedulerBinding.instance.addTimingsCallback((List<ui.FrameTiming> batch) {
    if (scrolling && !done) timings.addAll(batch);
  });
  SchedulerBinding.instance.addPersistentFrameCallback((Duration _) {
    if (scrolling && !done) {
      frameStarts.add(DateTime.now().microsecondsSinceEpoch);
    }
  });

  // Wait for the model chip to leave "Checking…" (the model list arrived).
  final Timer chipPoll = Timer.periodic(const Duration(milliseconds: 2), (
    Timer timer,
  ) {
    final String? label = chipLabel();
    if (label == null || label == 'Checking…') return;
    timer.cancel();
    listReadyMs = DateTime.now().difference(firstWall).inMicroseconds / 1000.0;
    Timer(kListSampleDelay, () {
      if (!done) rssList = rssKb();
    });
  });

  // Idle-on-chat steady sample, three seconds after the first frame.
  Timer(const Duration(seconds: 3), () {
    if (!done && !steadySampled) {
      steadySampled = true;
      rssSteady = rssKb();
    }
  });

  void finish() {
    if (done) return;
    done = true;
    chipPoll.cancel();
    if (rssList == 0) rssList = rssKb();
    if (rssSteady == 0) rssSteady = rssKb();
    final List<double> intervals = <double>[];
    for (int i = 1; i < frameStarts.length; i++) {
      intervals.add((frameStarts[i] - frameStarts[i - 1]) / 1000.0);
    }
    final double avg = intervals.isEmpty
        ? 0
        : intervals.reduce((double a, double b) => a + b) / intervals.length;
    final double worst = intervals.fold<double>(0, math.max);
    final List<double> sorted = List<double>.of(intervals)..sort();
    final double p95 = percentile(sorted, 0.95);

    double avgBuild = 0;
    double avgRaster = 0;
    if (timings.isNotEmpty) {
      for (final ui.FrameTiming t in timings) {
        avgBuild += t.buildDuration.inMicroseconds / 1000.0;
        avgRaster += t.rasterDuration.inMicroseconds / 1000.0;
      }
      avgBuild /= timings.length;
      avgRaster /= timings.length;
    }

    final Map<String, Object?> json = <String, Object?>{
      'app': 'flutter',
      'first_frame_epoch_ms': firstEpoch,
      'list_ready_ms': listReadyMs,
      'rss_first_kb': rssFirst,
      'rss_list_kb': rssList,
      'rss_steady_kb': rssSteady,
      'frames': frameStarts.length,
      'avg_frame_ms': avg,
      'worst_frame_ms': worst,
      'p95_frame_ms': p95,
      'scroll_px': scrollPx,
      'timing_samples': timings.length,
      'avg_build_ms': timings.isEmpty ? null : avgBuild,
      'avg_raster_ms': timings.isEmpty ? null : avgRaster,
    };
    stdout.writeln('NEXUS_BENCH_JSON ${jsonEncode(json)}');
    stdout.flush().whenComplete(() => exit(0));
  }

  void startScroll() {
    if (done) return;
    final ScrollPosition? pos = threadPosition();
    if (pos == null) {
      Timer(const Duration(milliseconds: 50), startScroll);
      return;
    }
    pos.jumpTo(0.0);
    scrolling = true;
    final Stopwatch clock = Stopwatch()..start();
    SchedulerBinding.instance.scheduleFrame();
    Timer.periodic(const Duration(milliseconds: 4), (Timer timer) {
      if (done) {
        timer.cancel();
        return;
      }
      final double elapsed = clock.elapsedMicroseconds / 1e6;
      final double duration = kScrollDuration.inMicroseconds / 1e6;
      if (elapsed >= duration) {
        timer.cancel();
        scrollPx = pos.pixels;
        finish();
        return;
      }
      final double target = math.min(
        kScrollSpeed * elapsed,
        pos.maxScrollExtent,
      );
      if (target > pos.pixels) pos.jumpTo(target);
      SchedulerBinding.instance.scheduleFrame();
    });
  }

  Timer(kIdleBeforeScroll, startScroll);
}
