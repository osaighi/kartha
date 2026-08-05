/// TomTom against the shared RoutingPort contract.
///
/// The offline half needs no network — the port refuses an unsupported request
/// before it would call out. The routed half replays a captured response
/// through a local stub, so it too runs anywhere, with no key and no quota.

import 'dart:convert';
import 'dart:io';

import 'package:kartha_core/kartha_core.dart';
import 'package:kartha_routing_contract/routing_contract.dart';
import 'package:kartha_routing_tomtom/routing_tomtom.dart';

const _vieuxPort = LatLng(43.2951, 5.3745);
const _nice = LatLng(43.7000, 7.2700);

final _fixture = jsonDecode(
  File('test/fixtures/marseille-avignon-guidance.json').readAsStringSync(),
) as Map<String, dynamic>;

void main() {
  runOfflineRoutingContract('tomtom', () => TomTomRouting(apiKey: 'test'));

  runRoutedContract('tomtom', () async {
    // A local stub answering with a real captured route, torn down after.
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(_fixture));
      await req.response.close();
    });
    final tomtom = TomTomRouting(
      apiKey: 'test',
      baseUrl: Uri.parse('http://${server.address.host}:${server.port}'),
    );
    final result = await tomtom.route(
      const RouteRequest(origin: _vieuxPort, destination: _nice),
    );
    tomtom.close();
    await server.close(force: true);
    return result;
  });
}
