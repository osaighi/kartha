// Spike A — what does it cost to cross the Ferrostar FFI boundary per GPS tick?
//
// The decision this informs: flutter_rust_bridge versus platform channels for
// `nav_ferrostar` (ARCHITECTURE.md §5). A real drive produces one location
// update per second, so anything under a millisecond is free in practice; the
// number only matters if it is not.
//
//   dart run bin/bench.dart ../../rust/marseille-cassis.osrm.json

import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_rust_bridge/src/platform_types/_io.dart';
import 'package:kartha_nav_bench/src/rust/api/nav.dart';
import 'package:kartha_nav_bench/src/rust/frb_generated.dart';

const _lib = '../rust/target/release/libkartha_nav_frb.so';

Future<void> main(List<String> args) async {
  final routePath = args.isNotEmpty
      ? args.first
      : '../../rust/marseille-cassis.osrm.json';
  final osrm = await File(routePath).readAsString();

  await RustLib.init(externalLibrary: ExternalLibrary.open(_lib));

  // The simulated drive, generated in Rust and shipped over once.
  final traceWatch = Stopwatch()..start();
  final trace = await simulatedTrace(osrmJson: osrm, resampleMetres: 10.0);
  traceWatch.stop();
  print('trace          : ${trace.length} points '
      '(${traceWatch.elapsedMilliseconds} ms to cross the boundary once)');

  // Baseline: the identical loop run entirely inside Rust, no per-tick FFI.
  final rustOnlyMs = await benchAllInRust(osrmJson: osrm, resampleMetres: 10.0);
  print('rust-only loop : ${rustOnlyMs.toStringAsFixed(1)} ms for '
      '${trace.length} ticks '
      '(${(rustOnlyMs * 1000 / trace.length).toStringAsFixed(1)} µs/tick)');

  // Dart-driven: one FFI round trip per tick, which is what the app will do.
  final session = await openSession(
    osrmJson: osrm,
    startLat: trace.first.lat,
    startLng: trace.first.lng,
  );

  var arrived = false;
  var offRoute = 0;
  late Tick last;
  final watch = Stopwatch()..start();
  for (final p in trace) {
    last = await sessionTick(session: session, lat: p.lat, lng: p.lng);
    if (last.offRoute) offRoute++;
    if (last.complete) {
      arrived = true;
      break;
    }
  }
  watch.stop();

  final ticks = trace.length;
  final totalMs = watch.elapsedMicroseconds / 1000.0;
  final perTickUs = watch.elapsedMicroseconds / ticks;
  final ffiOverheadUs = (totalMs - rustOnlyMs) * 1000 / ticks;

  print('dart async     : ${totalMs.toStringAsFixed(1)} ms for $ticks ticks '
      '(${perTickUs.toStringAsFixed(1)} µs/tick, +'
      '${ffiOverheadUs.toStringAsFixed(1)} µs FFI)');

  // Same work, but frb(sync): no worker-thread handoff.
  final session2 = await openSession(
    osrmJson: osrm,
    startLat: trace.first.lat,
    startLng: trace.first.lng,
  );
  final syncWatch = Stopwatch()..start();
  for (final p in trace) {
    final t = sessionTickSync(session: session2, lat: p.lat, lng: p.lng);
    if (t.complete) break;
  }
  syncWatch.stop();
  final syncPerTickUs = syncWatch.elapsedMicroseconds / ticks;
  final syncOverheadUs =
      (syncWatch.elapsedMicroseconds / 1000.0 - rustOnlyMs) * 1000 / ticks;
  print('dart sync      : '
      '${(syncWatch.elapsedMicroseconds / 1000.0).toStringAsFixed(1)} ms '
      '(${syncPerTickUs.toStringAsFixed(1)} µs/tick, +'
      '${syncOverheadUs.toStringAsFixed(1)} µs FFI)');
  print('sync is ${(perTickUs / syncPerTickUs).toStringAsFixed(1)}x faster '
      'per tick');
  print('');
  print('arrived        : $arrived');
  print('spurious off-route: $offRoute');
  print('final remaining steps: ${last?.remainingSteps}');
  print('last instruction    : ${last?.visualInstruction ?? "—"}');

  // A GPS fix arrives about once a second. Express the cost against that.
  final budgetPct = perTickUs / 1000000.0 * 100;
  print('');
  print('cost per 1 Hz location update: '
      '${budgetPct.toStringAsFixed(4)}% of the available second');

  exit(arrived && offRoute == 0 ? 0 : 1);
}
