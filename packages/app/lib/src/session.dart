/// Wiring: ports in, plans out.
///
/// Keys arrive by `--dart-define` at build time so nothing secret is committed.
/// Without them the app still runs: routing falls back to a self-hosted
/// Valhalla if one is reachable, and the intent parser is simply unavailable —
/// which the UI reports rather than hiding.
library;

import 'package:geolocator/geolocator.dart';
import 'package:kartha_core/kartha_core.dart';
import 'package:kartha_llm_ollama/llm_ollama.dart';
import 'package:kartha_places_nominatim/places_nominatim.dart';
import 'package:kartha_places_tomtom/places_tomtom.dart';
import 'package:kartha_routing_tomtom/routing_tomtom.dart';
import 'package:kartha_routing_valhalla/routing_valhalla.dart';
import 'package:kartha_weather_openmeteo/weather_openmeteo.dart';

/// Keys baked in at build time with `--dart-define`. These are the defaults;
/// a key the driver types in the settings overrides the matching one, so the
/// APKs we ship work out of the box while anyone building their own — or
/// swapping in their own quota — can set the keys in the app instead.
const _envTomtom = String.fromEnvironment('TOMTOM_KEY');
const _envOllama = String.fromEnvironment('OLLAMA_KEY');
const _envValhalla = String.fromEnvironment('VALHALLA_URL', defaultValue: '');

class Session {
  Session() {
    _parser = _ollamaKey.isEmpty ? null : OllamaIntentParser(apiKey: _ollamaKey);
  }

  final Nominatim nominatim = Nominatim();
  final Meteo _meteo = Meteo();

  /// The soonest rain on the road ahead, or null if it is dry. [samples] pairs
  /// points on the route with the time the driver will reach them. Keyless
  /// Open-Meteo, so it works without any configuration.
  Future<RainAhead?> rainAhead(List<(LatLng, DateTime)> samples) =>
      _meteo.precipitationAhead(samples);

  // Runtime overrides from settings. Null (or empty) means "fall back to the
  // compile-time key". A non-empty override wins.
  String? _tomtomOverride;
  String? _ollamaOverride;

  String get _tomtomKey =>
      (_tomtomOverride?.isNotEmpty ?? false) ? _tomtomOverride! : _envTomtom;
  String get _ollamaKey =>
      (_ollamaOverride?.isNotEmpty ?? false) ? _ollamaOverride! : _envOllama;
  String get _valhallaUrl => _envValhalla;

  /// Apply keys the driver entered in settings, rebuilding anything that was
  /// constructed from the old ones. Passing null or an empty string reverts
  /// that key to the compiled-in default.
  void applyKeys({String? tomtom, String? ollama}) {
    _tomtomOverride = tomtom;
    _ollamaOverride = ollama;
    _parser?.close();
    _parser = _ollamaKey.isEmpty ? null : OllamaIntentParser(apiKey: _ollamaKey);
  }

  /// Whether each key resolves to something — for the settings screen to show
  /// what is configured without ever revealing the key itself.
  bool get hasTomtomKey => _tomtomKey.isNotEmpty;
  bool get hasOllamaKey => _ollamaKey.isNotEmpty;

  /// A MapLibre style that draws TomTom's own raster tiles, so the base map and
  /// the route (both TomTom) line up exactly — the alignment OSM tiles cannot
  /// give a TomTom route. Null when there is no TomTom key, so the caller falls
  /// back to the OSM style. The key stays inside here rather than being handed
  /// out; it rides in the tile URL the same way it rides in a routing request.
  String? tomtomStyle({required bool night}) {
    if (_tomtomKey.isEmpty) return null;
    final layer = night ? 'night' : 'main';
    final url =
        'https://api.tomtom.com/map/1/tile/basic/$layer/{z}/{x}/{y}.png'
        '?tileSize=256&key=$_tomtomKey';
    return '''
{
  "version": 8,
  "sources": {
    "tomtom": {"type": "raster", "tiles": ["$url"], "tileSize": 256,
      "attribution": "© TomTom"}
  },
  "layers": [
    {"id": "bg", "type": "background",
      "paint": {"background-color": "${night ? '#0b0f17' : '#e8e8e8'}"}},
    {"id": "tomtom", "type": "raster", "source": "tomtom"}
  ]
}''';
  }

  /// Free-text destination search, when the driver types rather than speaks.
  TomTomPlaces? get search =>
      _tomtomKey.isEmpty ? null : TomTomPlaces(apiKey: _tomtomKey);
  OllamaIntentParser? _parser;

  /// Saved places. Two constants until a profile store exists; `home` is set
  /// from the first known position so the app is usable on day one.
  final Map<String, LatLng> saved = {};

  /// Providers in preference order: the planner takes the first that can
  /// satisfy the request.
  ///
  /// TomTom leads deliberately. It is the only one with traffic, so it alone
  /// answers deadlines, incident warnings and live durations — and having one
  /// engine produce every ordinary route keeps distances and ETAs consistent
  /// rather than shifting whenever a different provider happens to answer.
  ///
  /// Valhalla sits behind it as the fallback that matters: it is the only one
  /// that can exclude an area, so a bypass request falls through to it, and it
  /// still answers if TomTom is unreachable or out of quota.
  List<RoutingPort> get ports => [
    if (_tomtomKey.isNotEmpty) TomTomRouting(apiKey: _tomtomKey),
    if (_valhallaUrl.isNotEmpty)
      ValhallaRouting(baseUrl: Uri.parse(_valhallaUrl)),
  ];

  /// The port used for a local bypass, which needs `avoidPolygons` to exclude
  /// the incident. TomTom cannot express a polygon exclusion, so this is the
  /// self-hosted Valhalla when one is configured — and null otherwise, which
  /// is why the bypass is simply not offered without it.
  RoutingPort? get bypassPort {
    for (final port in ports) {
      if (port.capabilities.contains(RoutingCapability.avoidPolygons)) {
        return port;
      }
    }
    return null;
  }

  bool get canParseIntent => _parser != null;
  bool get canRoute => ports.isNotEmpty;

  /// Human-readable reason the app cannot do something, for the UI to show
  /// instead of failing silently.
  String? get configurationProblem {
    if (!canRoute) {
      return 'Aucun fournisseur d\'itinéraire. Compilez avec --dart-define='
          'TOMTOM_KEY=… ou VALHALLA_URL=…';
    }
    if (!canParseIntent) {
      return 'Analyse d\'intention indisponible : compilez avec '
          '--dart-define=OLLAMA_KEY=…';
    }
    return null;
  }

  Future<LatLng?> currentPosition() async {
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      return null;
    }
    final p = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
    );
    return LatLng(p.latitude, p.longitude);
  }

  /// Position plus speed in m/s. The speed comes from the fix rather than
  /// being derived: a GPS reports it from Doppler, which is steadier than
  /// differencing two positions.
  /// [notificationText] is what the driver reads on the lock screen.
  ///
  /// Geolocator fixes it when the stream is created and gives no way to
  /// rewrite it afterwards, so it cannot count down the way modern nav apps do. What
  /// it can do is be true: the free-drive feed says the position is in use,
  /// and a trip names its destination. It said "Navigation en cours" in both
  /// states before, which was wrong in one of them.
  /// [foreground] runs the stream as a foreground service — the exemption that
  /// keeps guidance alive through a call or a screen lock. Only guidance needs
  /// it, and only one such stream may exist at a time: the idle "free drive"
  /// speed feed must NOT ask for it, or the two collide and the guidance
  /// stream, opened second, silently never emits — a frozen map, a stuck
  /// speed, and a false "GPS perdu" all at once.
  Stream<(LatLng, double)> positions({
    String notificationText = 'Navigation en cours',
    bool foreground = true,
  }) => Geolocator.getPositionStream(
    locationSettings: AndroidSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 5,
      foregroundNotificationConfig: foreground
          ? ForegroundNotificationConfig(
              notificationTitle: 'Kartha',
              notificationText: notificationText,
              notificationChannelName: 'Navigation',
              enableWakeLock: true,
              setOngoing: true,
            )
          : null,
    ),
  ).map((p) => (LatLng(p.latitude, p.longitude), p.speed));

  Future<(TripIntent, ParseTrace)> parse(String utterance) {
    final parser = _parser;
    if (parser == null) {
      throw StateError('no intent parser configured');
    }
    return parser.parse(utterance);
  }

  /// A spoken one-sentence trip briefing from a block of plain facts.
  ///
  /// The model rephrases; the facts are assembled by the caller from the route
  /// so it cannot invent any. Null when the parser is unavailable or slow, and
  /// the caller then falls back to a plain sentence — a briefing that never
  /// arrives is worse than a flat one.
  Future<String?> briefTrip(String facts) async {
    final parser = _parser;
    if (parser == null) return null;
    try {
      final line = (await parser.brief(facts)).trim();
      return line.isEmpty ? null : line;
    } catch (_) {
      return null;
    }
  }

  /// A spoken answer to a driver's question, grounded on the trip facts.
  ///
  /// Same shape as [briefTrip]: the caller assembles the facts so the model
  /// cannot invent any, and null falls the UI back to saying it did not
  /// understand — better than a confident wrong answer at the wheel.
  Future<String?> answerOnTrip(String facts, String question) async {
    final parser = _parser;
    if (parser == null) return null;
    try {
      final line = (await parser.answer(facts, question)).trim();
      return line.isEmpty ? null : line;
    } catch (_) {
      return null;
    }
  }

  /// Resolve a place to coordinates. Saved places first, then geocoding.
  Future<(LatLng, String)?> resolve(Place place, {LatLng? near}) async {
    if (place.kind == PlaceKind.saved) {
      final point = saved[place.value];
      return point == null ? null : (point, place.value!);
    }
    final query = place.kind == PlaceKind.category
        ? '${place.value} ${place.near ?? ''}'.trim()
        : place.value ?? '';
    if (query.isEmpty) return null;
    final hit = await nominatim.geocode(query, near: near);
    return hit == null ? null : (hit.point, hit.displayName);
  }

  /// Compose a whole trip, stops included.
  ///
  /// This is the wedge feature finally reaching the app: « en passant par un
  /// café avec parking » was parsed correctly and then discarded, because the
  /// planner routes between points and nothing chose the points.
  Future<ComposedTrip> composeTrip({
    required TripIntent intent,
    required LatLng origin,
    LatLng? destination,
    int? heading,
  }) {
    final places = _tomtomKey.isEmpty ? null : TomTomPlaces(apiKey: _tomtomKey);
    if (places == null) {
      // No corridor search available: fall back to routing alone rather than
      // failing, and the caller reports the stops as unhonoured.
      return Planner(ports: ports)
          .plan(
            intent: intent,
            origin: origin,
            destination: destination ?? origin,
            heading: heading,
          )
          .then((plan) => ComposedTrip(plan: plan));
    }
    return TripComposer(
      planner: Planner(ports: ports),
      places: places,
    ).compose(
      intent: intent,
      origin: origin,
      destination: destination,
      heading: heading,
    );
  }

  /// Plan charge stops for an electric vehicle over [route].
  ///
  /// The charger search is a TomTom corridor/near lookup for `ev_charger`; the
  /// pure [EvPlanner] does the reasoning. Null when there is no TomTom key (no
  /// way to find chargers) — the caller then simply shows nothing.
  Future<EvPlan?> evPlan({
    required RouteCandidate route,
    required EvProfile profile,
    String? connector,
  }) async {
    final places = _tomtomKey.isEmpty ? null : TomTomPlaces(apiKey: _tomtomKey);
    if (places == null) return null;
    // The connector is a search term, not a guarantee — TomTom narrows on it
    // but a station may still not carry the plug. Honest as every other filter.
    final term = _connectorTerm(connector);
    final query = PoiQuery(
      category: 'ev_charger',
      filters: {?term},
      maxDetour: const Duration(minutes: 10),
    );
    return const EvPlanner().plan(
      route: route,
      profile: profile,
      chargersNear: (near) => places.searchNear(query, near),
    );
  }

  static String? _connectorTerm(String? connector) => switch (connector) {
    'type2' => 'Type 2',
    'ccs' => 'CCS',
    'chademo' => 'CHAdeMO',
    _ => null,
  };

  /// Opening hours of the place at [at] matching [category], for the
  /// arrival-after-closing check. One extra POI lookup; empty when unknown.
  Future<List<OpeningRange>> destinationHours(
    String category,
    LatLng at,
  ) async {
    final places = _tomtomKey.isEmpty ? null : TomTomPlaces(apiKey: _tomtomKey);
    if (places == null) return const [];
    final results = await places.searchNear(
      PoiQuery(category: category, limit: 1),
      at,
    );
    return results.isEmpty ? const [] : results.first.openingHours;
  }

  /// Travel time to arrive by [arriveBy], for the trip-planning screen.
  ///
  /// The question that screen actually asks: "to be there at X, how long does
  /// it take and so when do I leave?". Answered by the time-dependent
  /// provider with arriveAt, so the duration reflects the traffic expected
  /// around that hour, not now. Departure is arriveBy minus this. Null when no
  /// route comes back.
  ///
  /// One request per call, made when a time is chosen rather than for every
  /// row at once: the free providers are rate-limited, and a continuous
  /// traffic curve would be a request per minute.
  Future<Duration?> travelTimeArrivingBy({
    required LatLng origin,
    required LatLng destination,
    required DateTime arriveBy,
  }) async {
    final plan = await Planner(ports: ports).plan(
      intent: const TripIntent(),
      origin: origin,
      destination: destination,
      arriveBy: arriveBy,
    );
    return plan.best?.candidate.duration;
  }

  /// Travel time for leaving at [departAt] rather than now, so the app can tell
  /// whether waiting out a jam actually arrives sooner. Time-dependent, so the
  /// duration reflects the traffic expected at that departure hour.
  Future<Duration?> travelTimeLeavingAt({
    required LatLng origin,
    required LatLng destination,
    required DateTime departAt,
  }) async {
    final plan = await Planner(ports: ports).plan(
      intent: const TripIntent(),
      origin: origin,
      destination: destination,
      departAt: departAt,
    );
    return plan.best?.candidate.duration;
  }

  void dispose() {
    nominatim.close();
    _meteo.close();
    _parser?.close();
  }
}
