/// Valhalla against the shared RoutingPort contract.
///
/// The offline half runs anywhere; the routed half needs a Valhalla on
/// localhost:8002 and is skipped otherwise, exactly like the live tests.

import 'dart:io';

import 'package:kartha_core/kartha_core.dart';
import 'package:kartha_routing_contract/routing_contract.dart';
import 'package:kartha_routing_valhalla/routing_valhalla.dart';

const _vieuxPort = LatLng(43.2951, 5.3745);
const _cassis = LatLng(43.2148, 5.5387);

Future<bool> _serverUp() async {
  try {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    final req = await client.getUrl(Uri.parse('http://localhost:8002/status'));
    final res = await req.close();
    await res.drain<void>();
    client.close();
    return res.statusCode == 200;
  } catch (_) {
    return false;
  }
}

void main() async {
  runOfflineRoutingContract('valhalla', ValhallaRouting.new);

  final up = await _serverUp();
  runRoutedContract(
    'valhalla',
    () => ValhallaRouting().route(
      const RouteRequest(origin: _vieuxPort, destination: _cassis),
    ),
    skip: up ? null : 'no Valhalla on localhost:8002',
  );
}
