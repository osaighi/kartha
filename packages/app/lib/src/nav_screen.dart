/// The driving screen.
///
/// Laid out for a phone on a windscreen mount: nothing small, nothing that
/// needs aiming. The whole interaction is meant to be survivable at speed —
/// speak, glance, tap a large target, or answer out loud.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kartha_core/kartha_core.dart' as k;
import 'package:geolocator/geolocator.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'attribution.dart';
import 'car.dart';
import 'maneuver_arrow.dart';
import 'search_sheet.dart';
import 'trip_planner_sheet.dart';
import 'session.dart';
import 'settings.dart';
import 'voice.dart';

class NavScreen extends StatefulWidget {
  const NavScreen({super.key});

  @override
  State<NavScreen> createState() => _NavScreenState();
}

class _NavScreenState extends State<NavScreen> {
  final _session = Session();
  final _voice = Voice();
  final _input = TextEditingController();

  MapLibreMapController? _map;
  k.LatLng? _position;
  k.Plan? _plan;
  k.DriverPrompt? _prompt;
  String _status = '';
  bool _busy = false;

  /// True while the microphone is open for a spoken request, so the UI can show
  /// a clear "listening" overlay rather than leaving the driver guessing.
  bool _listening = false;
  Line? _routeLine;
  final List<Line> _altLines = [];

  /// A vehicle chevron snapped onto the route, drawn from an icon IMAGE (not a
  /// text glyph, which needs the style's fonts and silently rendered nothing).
  /// The built-in MapLibre puck is hidden ONLY once this chevron is confirmed
  /// on the map, so a failed draw can never leave the map with no marker.
  Symbol? _chevron;
  bool _chevronReady = false; // the icon image is registered with the style
  bool _puckHidden = false;

  /// The part of the route already driven, greyed over the blue.
  ///
  /// a modern nav app does this and it turns out to matter: an unbroken line from the
  /// origin makes a long drive look untouched an hour in, and there is no
  /// glance-sized way to tell which end of it you are on.
  Line? _passedLine;
  DateTime? _passedDrawnAt;

  /// Which alternative each grey line on the map belongs to, so tapping one
  /// selects it. a modern nav app lets you choose a route by touching it; a chip below the
  /// map makes you match a duration to a shape you are already looking at.
  final Map<Line, int> _altRouteIndex = {};

  /// Destination and stop markers. A route line that simply stops in the
  /// middle of the map tells you the shape of the drive but not its point —
  /// every navigation app puts something where you are going.
  final List<Circle> _markers = [];

  /// Kept out of [_preview] on purpose: the preview is cleared on departure,
  /// and the stops must stay on the map for the whole drive.
  /// Name and position. Positions alone made the trip sheet list "Arrêt 1"
  /// and "Arrêt 2" — labels that say a stop exists without saying which, when
  /// the composer had already chosen a place with a name.
  List<({String name, k.LatLng at})> _stopPoints = const [];

  /// Delay attributable to traffic on the part of the route still ahead.
  ///
  /// Taken from the periodic recomputation rather than from the route as
  /// planned at departure: the departure figure covers ground already driven,
  /// so it would keep claiming a jam the driver has long since cleared.
  Duration? _trafficDelay;

  /// North-up instead of heading-up. Heading-up is right while driving, but
  /// it makes "which way is the coast" unanswerable, and a driver checking the
  /// shape of the rest of the trip wants the map the way a paper map is.
  bool _northUp = false;

  // Guidance state, live only while navigating.
  k.GuidanceEngine? _guidance;
  k.GuidanceState? _guided;
  StreamSubscription<(k.LatLng, double)>? _positions;

  /// Position feed while no trip is running.
  ///
  /// a modern nav app shows your speed whether or not it is guiding you, and that is the
  /// state a car spends most of its life in. Kept separate from the guidance
  /// feed rather than shared: guidance does snapping, announcements and
  /// rerouting off every fix, none of which mean anything without a route.
  StreamSubscription<(k.LatLng, double)>? _freeDrive;

  /// Assumed speed until the first fix arrives. It exists so announcement
  /// distances can be chosen before the car has moved; it is not a
  /// measurement and [_speedKnown] keeps it off the badge.
  double _speed = 13.9;

  /// Whether [_speed] came from the GPS rather than from that assumption.
  bool _speedKnown = false;

  /// What the destination is called, kept for the trip sheet. The status line
  /// shows it once at departure and is then overwritten by everything else.
  String? _destinationLabel;
  int? _limitKmh;
  // True while over the posted limit, so the alert fires once on crossing it
  // rather than on every fix spent above it.
  bool _wasOverLimit = false;
  k.LaneSection? _lanes;
  bool _arrived = false;
  k.LocalBypass? _bypass;

  /// When this trip began and how far it was, for the arrival recap. Set once
  /// at the first start and carried across reroutes, so the recap reports the
  /// whole journey rather than the last leg. Cleared when navigation ends.
  DateTime? _tripStartedAt;
  double? _tripPlannedMetres;
  Duration? _tripElapsed;

  /// A faster route the traffic refresh has found, offered as a dismissable
  /// nav-app-style banner rather than a modal that stops the drive.
  ({k.Plan plan, Duration saved})? _fasterOffer;
  Timer? _fasterOfferTimer;

  /// The rain event last announced mid-drive (rounded location), so a shower
  /// on the road ahead is called out once, not every four minutes.
  String? _rainAnnouncedKey;

  /// Memoised EV charge plan for the current preview, recomputed only when the
  /// route or the state-of-charge changes — not on every unrelated rebuild.
  Future<k.EvPlan?>? _evFuture;
  String? _evKey;

  /// Memoised departure-shift probe for the current preview: whether leaving a
  /// little later arrives sooner because the jam is clearing. Keyed on the
  /// route so a jam-free trip is never probed twice.
  Future<({int inMin, int saveMin})?>? _depShiftFuture;
  String? _depShiftKey;

  /// Incidents already put to the driver on this trip, so a jam that persists
  /// across several traffic refreshes is raised once rather than every four
  /// minutes. Keyed by where it is on the route, which is what makes two
  /// reports of the same jam the same incident.
  final Set<String> _promptedIncidents = {};

  /// Closes the incident prompt if the driver answers neither by voice nor by
  /// hand. Without it the panel stays up for the rest of the trip: it sits in
  /// front of the ETA bar and its buttons, and the traffic refresh skips every
  /// pass while a prompt is showing. Ignoring a question is a normal thing to
  /// do at the wheel, and it must not cost the driver the rest of the screen.
  Timer? _promptTimeout;

  /// A computed plan awaiting confirmation. Guidance does not start until the
  /// driver has seen the route and accepted it — a modern nav app never departs on your
  /// behalf, and neither should we: you cannot trust a route you never saw.
  k.ComposedTrip? _preview;

  /// Preview layout: 'map' (compact card over the map) or 'list' (nav-app-style
  /// stack of route cards).
  String _previewMode = 'map';

  /// False once the driver pans the map, so the camera stops fighting them.
  bool _cameraLocked = true;

  /// True while a camera move we initiated is in flight.
  ///
  /// `onCameraIdle` is the only callback MapLibre fires for a user pan —
  /// `onCameraTrackingDismissed` needs its own location-tracking mode, which we
  /// do not use, and `onMapClick` ignores drags entirely. But `onCameraIdle`
  /// also fires after our own animations, so without this flag the app would
  /// unlock the camera every time it followed the car.
  bool _selfMovingCamera = false;
  var _muted = false;
  Settings _settings = Settings();
  DateTime? _lastFix;
  Timer? _fixWatchdog;

  /// When MapLibre's own location feed last fired. It drives guidance in the
  /// foreground — it is the source that actually delivers on devices where
  /// geolocator's stream stays silent — and this timestamp lets the
  /// geolocator stream stand down while MapLibre is live and take over only
  /// when it goes quiet (screen off, backgrounded).
  DateTime? _lastMapLibreFix;
  Timer? _trafficRefresh;
  final _betterRoutes = k.BetterRoutePolicy();
  Favourites? _favourites;
  TripMemory? _tripMemory;
  DriverProfile? _driverProfile;
  List<Recent> _recents = [];

  /// Between 20:00 and 07:00. Crude on purpose — sunrise tables need a
  /// location and a date library for a decision nobody will dispute.
  bool get _isNight {
    final h = DateTime.now().hour;
    if (!_settings.autoNight) return false;
    return h >= 20 || h < 7;
  }

  // Kept so a recalculation honours the same constraints as the original
  // request — rerouting a "sans péage" trip onto a motorway would be a
  // betrayal of what the driver asked for.
  k.TripIntent? _intent;
  k.LatLng? _destination;
  final _reroutes = k.ReroutePolicy();
  bool _saidGivenUp = false;

  /// True once guidance starts: the camera then follows the vehicle instead of
  /// framing the whole route. Framing the route is right for reviewing a plan
  /// and useless while driving — it was the main reason this did not feel like
  /// a navigation app.
  bool _following = false;
  double _bearing = 0;
  k.EtaEstimator? _eta;
  k.Eta? _arrival;

  @override
  void initState() {
    super.initState();
    _voice.init();
    // Answers coming back from the dashboard buttons. The same handler as the
    // phone's, so a choice made in the car takes exactly the same path — one
    // decision, whichever screen it was made on.
    CarLink.onCarChoice((index) {
      final prompt = _prompt;
      if (prompt == null || index < 0 || index >= prompt.choices.length) return;
      unawaited(_choose(prompt.choices[index]));
    });
    _locate();
    _loadRecents();
    _loadSettings();
  }

  @override
  void dispose() {
    unawaited(Voice.keepScreenAwake(false));
    _trafficRefresh?.cancel();
    _fixWatchdog?.cancel();
    _promptTimeout?.cancel();
    _fasterOfferTimer?.cancel();
    _positions?.cancel();
    _freeDrive?.cancel();
    _voice.stop();
    _session.dispose();
    _input.dispose();
    super.dispose();
  }

  Future<void> _loadSettings() async {
    final settings = await Settings.load();
    final favourites = await Favourites.load();
    final trips = await TripMemory.load();
    final profile = await DriverProfile.load();
    if (!mounted) return;
    // Keys the driver saved override the compiled-in ones before anything reads
    // them — otherwise the first routing call goes out on the wrong key.
    _session.applyKeys(tomtom: settings.tomtomKey, ollama: settings.ollamaKey);
    final chosen = settings.voiceName;
    if (chosen != null) await _voice.useVoice(chosen);
    setState(() {
      _settings = settings;
      _favourites = favourites;
      _tripMemory = trips;
      _driverProfile = profile;
      // A driver who turned voice off should not be spoken to on launch.
      _muted = !settings.voice;
      _voice.muted = _muted;
      for (final key in ['home', 'work']) {
        final saved = favourites.get(key);
        if (saved != null) _session.saved[key] = k.LatLng(saved.$1, saved.$2);
      }
    });
    // A diagnostic written for exactly this and displayed nowhere. An APK
    // built without a routing key failed with generic errors on every attempt
    // rather than saying, once, what was missing.
    final problem = _session.configurationProblem;
    if (problem != null && mounted) {
      setState(() => _status = problem);
      return;
    }

    await _offerToResume(trips);
  }

  /// Pick a trip back up after the app was killed.
  ///
  /// Android reclaims backgrounded apps, and a driver who takes a call on a
  /// phone under memory pressure came back to an app that had forgotten where
  /// they were going — with no trace of the trip anywhere, because nothing was
  /// written down.
  ///
  /// Offered rather than resumed. Silently restarting guidance for a trip the
  /// driver may have abandoned is the kind of confidence an app has not earned;
  /// and the route is recomputed rather than restored, because the traffic has
  /// moved on and so has the car.
  Future<void> _offerToResume(TripMemory trips) async {
    final saved = trips.recall(now: DateTime.now());
    if (saved == null || !mounted) return;

    final resume = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: const Color(0xFF111827),
        title: const Text(
          'Reprendre le trajet ?',
          style: TextStyle(color: Colors.white),
        ),
        content: Text(
          'Vous alliez vers ${saved.label}.',
          style: const TextStyle(color: Colors.white70, fontSize: 17),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Abandonner'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Reprendre'),
          ),
        ],
      ),
    );

    if (!mounted) return;
    if (resume != true) {
      await trips.forget();
      return;
    }
    // The stored intent, not a bare destination: a trip with a café on the way
    // must come back with the café.
    await _goTo(
      SearchResult(saved.label, saved.destination),
      intent: saved.intent,
    );
  }

  /// Route straight from a picked place, with no model in the way.
  /// [intent] overrides the default named-destination intent, for a resumed
  /// trip that carried stops. Without it this function would rebuild a bare
  /// intent and quietly drop the café the driver had asked to stop at — which
  /// is exactly what the resume path was documented as not doing.
  Future<void> _goTo(SearchResult result, {k.TripIntent? intent}) async {
    _intent =
        intent ??
        k.TripIntent(
          destination: k.Place(kind: k.PlaceKind.named, value: result.label),
          hard: [
            if (_settings.avoidTollsByDefault) const k.AvoidTolls(),
            if (_settings.avoidHighwaysByDefault) const k.AvoidHighways(),
          ],
        );
    _destination = result.position;
    _destinationLabel = result.label;
    _arrived = false;

    final origin = _position ?? _session.saved['home'];
    if (origin == null) {
      setState(() => _status = 'Position inconnue.');
      return;
    }

    setState(() {
      _busy = true;
      _status = 'Calcul de l\'itinéraire…';
    });
    try {
      final trip = await _session.composeTrip(
        intent: _intent!,
        origin: origin,
        destination: result.position,
      );
      setState(() {
        _plan = trip.plan;
        _status = trip.plan.problem != null
            ? 'Aucun itinéraire.'
            : '${result.label} · '
                  '${k.formatDistance(trip.plan.best!.candidate.distanceMetres, metric: _settings.metric)}';
      });
      if (trip.plan.best != null) {
        await _drawRoute(trip.plan, frame: true);
        // A resolved place, so the recent carries its address and coordinates
        // and comes back as a place next time rather than as a search string.
        unawaited(
          _remember(
            Recent(
              label: result.label,
              address: result.address,
              position: result.position,
            ),
          ),
        );
        if (_settings.confirmBeforeDeparting) {
          setState(() {
            _preview = trip;
            _stopPoints = [
              for (final stop in trip.stops)
                if (stop.chosen != null)
                  (name: stop.chosen!.name, at: stop.chosen!.position),
            ];
          });
        } else {
          await _acceptPreview(trip);
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// A sentence a driver can act on, from an exception they cannot.
  ///
  /// The status line interpolated the exception directly, so a routing failure
  /// printed a Dart exception across the driving screen. Two reasons that is
  /// wrong: it tells the driver nothing they can act on, and the request URLs
  /// carry the API key as a query parameter — an exception quoting one would
  /// put the key on screen, in any photo of that screen, and in any screenshot
  /// sent for help. Which is exactly how screenshots of this app get shared.
  String _friendlyError(Object error) {
    final text = error.toString().toLowerCase();
    if (text.contains('timeout') || text.contains('timeoutexception')) {
      return 'Le service ne répond pas. Réessayez.';
    }
    if (text.contains('socket') ||
        text.contains('connection') ||
        text.contains('network')) {
      return 'Pas de réseau. Réessayez plus loin.';
    }
    if (text.contains('403') || text.contains('401')) {
      return 'Le fournisseur a refusé la requête.';
    }
    if (text.contains('429')) {
      return 'Trop de requêtes, réessayez dans un instant.';
    }
    return 'Impossible de calculer l\'itinéraire.';
  }

  /// Give the question a life span.
  ///
  /// Twenty-five seconds is long enough to hear it, think, and press a button
  /// at a junction; short enough that a driver who decided to ignore it gets
  /// the screen back. Silence means the route is unchanged, which is what
  /// carrying on already does.
  void _armPromptTimeout() {
    _promptTimeout?.cancel();
    _promptTimeout = Timer(const Duration(seconds: 25), () {
      unawaited(CarLink.clearQuestion());
      if (mounted && _prompt != null) setState(() => _prompt = null);
    });
  }

  /// The driver's standing preferences, folded into a parsed intent.
  k.TripIntent _withDefaults(k.TripIntent parsed) {
    var result = parsed;

    final hard = [...parsed.hard];
    bool has<T>() => hard.any((c) => c is T);
    if (_settings.avoidTollsByDefault && !has<k.AvoidTolls>()) {
      hard.add(const k.AvoidTolls());
    }
    if (_settings.avoidHighwaysByDefault && !has<k.AvoidHighways>()) {
      hard.add(const k.AvoidHighways());
    }
    if (hard.length != parsed.hard.length) {
      // Core's copy: listing the fields here would be the same trap that lost
      // the manoeuvres from a route and singleCorridor from a plan.
      result = result.withHard(hard);
    }

    // The learned cuisine, applied to a restaurant stop the driver did not
    // qualify — "trouve un resto sur la route" becomes their usual cuisine
    // without them saying so. Only when nothing was already specified, so an
    // explicit "restaurant chinois" is never overridden.
    final cuisine = _driverProfile?.topCuisine;
    if (cuisine != null && parsed.stops.isNotEmpty) {
      var touched = false;
      final stops = [
        for (final s in result.stops)
          if (s.kind == k.PlaceKind.category &&
              s.value == 'restaurant' &&
              !s.filters.any(DriverProfile.cuisineFilters.contains))
            () {
              touched = true;
              return k.Stop(
                kind: s.kind,
                value: s.value,
                near: s.near,
                filters: {...s.filters, cuisine},
                dwellMinutes: s.dwellMinutes,
                before: s.before,
                at: s.at,
              );
            }()
          else
            s,
      ];
      if (touched) result = result.withStops(stops);
    }

    return result;
  }

  Future<void> _openSearch() async {
    final places = _session.search;
    final result = await showModalBottomSheet<SearchResult>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => SearchSheet(
        suggest: (q) async =>
            places == null ? const [] : places.suggest(q, near: _position),
        recents: _recents,
        favourites: {
          for (final key in ['home', 'work'])
            if (_session.saved[key] != null) key: _session.saved[key]!,
        },
        nearby: (category) async {
          final here = _position;
          if (places == null || here == null) return null;
          return places.searchNear(
            k.PoiQuery(category: category, limit: 6),
            here,
          );
        },
        onSpeak: _listenAndGo,
        onRecent: (utterance) => unawaited(_go(utterance)),
      ),
    );
    places?.close();
    if (result != null && mounted) {
      final go = await _showPlaceCard(result);
      if (go == true && mounted) await _goTo(result);
    }
  }

  /// The place, before committing to a route to it.
  ///
  /// the big map apps both show this: what you picked, how far it is, and
  /// what is around it — parking especially, since arriving is not the same as
  /// having somewhere to leave the car. Returns true when the driver asks for
  /// directions, so the caller routes only then.
  Future<bool?> _showPlaceCard(SearchResult result) async {
    final here = _position;
    final places = _session.search;
    // Parking is looked up once, lazily, and the sheet fills in when it lands.
    Future<List<k.Poi>>? parkingFuture;

    return showModalBottomSheet<bool>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetContext) {
        parkingFuture ??= (places == null)
            ? Future.value(const <k.Poi>[])
            : places.searchNear(
                const k.PoiQuery(category: 'parking', limit: 3),
                result.position,
              );
        return Container(
          margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
          padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
          decoration: BoxDecoration(
            color: const Color(0xF60F172A),
            borderRadius: BorderRadius.circular(22),
            boxShadow: const [
              BoxShadow(color: Colors.black54, blurRadius: 16, spreadRadius: 1),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 42,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 14),
                  decoration: BoxDecoration(
                    color: Colors.white30,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Text(
                result.label,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 26,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (here != null) ...[
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white12,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    'À ${_walk(_metresTo(here, result.position))} d\'ici',
                    style: const TextStyle(color: Colors.white70, fontSize: 14),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  const Icon(
                    Icons.local_parking,
                    color: Color(0xFF60A5FA),
                    size: 18,
                  ),
                  const SizedBox(width: 6),
                  const Text(
                    'Parking à proximité',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              FutureBuilder<List<k.Poi>>(
                future: parkingFuture,
                builder: (_, snap) {
                  if (snap.connectionState != ConnectionState.done) {
                    return const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8),
                      child: LinearProgressIndicator(minHeight: 2),
                    );
                  }
                  final found = (snap.data ?? const [])
                    ..sort(
                      (a, b) => _metresTo(
                        result.position,
                        a.position,
                      ).compareTo(_metresTo(result.position, b.position)),
                    );
                  if (found.isEmpty) {
                    return const Text(
                      'Aucun parking trouvé à proximité.',
                      style: TextStyle(color: Colors.white38, fontSize: 14),
                    );
                  }
                  return Column(
                    children: [
                      for (final poi in found.take(3))
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          leading: const Icon(
                            Icons.local_parking,
                            color: Color(0xFF60A5FA),
                          ),
                          title: Text(
                            poi.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white),
                          ),
                          trailing: Text(
                            _walk(_metresTo(result.position, poi.position)),
                            style: const TextStyle(
                              color: Colors.white54,
                              fontSize: 14,
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 16),
              SizedBox(
                height: 56,
                width: double.infinity,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF2563EB),
                    textStyle: const TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  icon: const Icon(Icons.directions, size: 24),
                  label: const Text('Voir les itinéraires'),
                  onPressed: () => Navigator.of(sheetContext).pop(true),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _listenAndGo() async {
    // Ask for the microphone permission on the tap. Without a recogniser (or
    // with the permission refused), fall through to the search sheet so the
    // driver can type — never a dead-end message.
    if (!_voice.canListen && !await _voice.requestListen()) {
      if (mounted) await _openSearch();
      return;
    }
    if (!mounted) return;
    setState(() => _listening = true);
    String? said;
    try {
      said = await _voice.listenForUtterance();
    } finally {
      if (mounted) setState(() => _listening = false);
    }
    if (said != null && said.trim().isNotEmpty) {
      _input.text = said;
      await _go(said);
    } else if (mounted) {
      // Heard nothing — let them type rather than blaming them for silence.
      await _openSearch();
    }
  }

  /// Insert a stop without abandoning the trip.
  ///
  /// « Il me faut de l'essence » happens mid-drive, and re-typing the whole
  /// destination to add one is why people stop using a navigation app for it.
  /// The search runs from where the car is now, not from where it started.
  /// Tell someone when you will arrive.
  ///
  /// Text rather than a live link: a link means hosting a position, which is
  /// a service to run and a privacy decision to make. A sentence answers the
  /// question that is actually being asked.
  Future<void> _shareEta() async {
    final eta = _arrival;
    if (eta == null) {
      // Tapped share before there is an arrival to share. Doing nothing at all
      // reads as a broken button.
      setState(() => _status = 'Pas encore d\'heure d\'arrivée à partager.');
      return;
    }
    final position = _position;
    final where = position == null
        ? ''
        : ' Je suis ici : https://www.openstreetmap.org/'
              '?mlat=${position.lat.toStringAsFixed(5)}'
              '&mlon=${position.lng.toStringAsFixed(5)}#map=14/'
              '${position.lat.toStringAsFixed(5)}/'
              '${position.lng.toStringAsFixed(5)}';
    await Voice.shareText(
      'J\'arrive vers ${k.formatClock(eta.arrival)} '
      '(${k.formatRemaining(eta.remaining)}).$where',
    );
  }

  Future<void> _addStopEnRoute() async {
    const options = <(String, String, IconData)>[
      ('fuel', 'Essence', Icons.local_gas_station),
      ('cafe', 'Café', Icons.local_cafe),
      ('restaurant', 'Restaurant', Icons.restaurant),
      ('toilets', 'Toilettes', Icons.wc),
      ('ev_charger', 'Recharge', Icons.ev_station),
    ];

    final chosen = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xFF111827),
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (key, label, icon) in options)
                ListTile(
                  leading: Icon(icon, color: Colors.white70, size: 30),
                  title: Text(
                    label,
                    style: const TextStyle(color: Colors.white, fontSize: 20),
                  ),
                  onTap: () => Navigator.of(context).pop(key),
                ),
            ],
          ),
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    await _applyTripChange(
      newStops: [k.Stop(kind: k.PlaceKind.category, value: chosen)],
    );
  }

  /// Ask something about the trip, in words, mid-drive.
  ///
  /// The category menu covers the common stops; this covers the rest — « fais
  /// un détour pour des toilettes », « évite les péages », « trouve une
  /// pharmacie sur la route ». The request goes through the same intent parser
  /// as a spoken destination, and whatever stops or constraints it yields are
  /// folded into the trip already under way rather than starting a new one.
  Future<void> _askOnTheWay() async {
    // Voice when it works, keyboard when it does not — and keyboard as a
    // fallback when the mic hears nothing, so the assistant is reachable even
    // with the microphone permission refused. Ask for the permission here, on
    // the tap, rather than only at launch: an in-context prompt is the one a
    // driver actually grants.
    String? said;
    final canListen = _voice.canListen || await _voice.requestListen();
    if (!mounted) return;
    if (canListen) {
      setState(() => _listening = true);
      try {
        said = await _voice.listenForUtterance();
      } finally {
        if (mounted) setState(() => _listening = false);
      }
      if (said == null && mounted) said = await _askByText();
    } else {
      said = await _askByText();
    }
    if (said == null || said.trim().isEmpty || !mounted) return;
    await _processAsk(said);
  }

  /// A typed question or request, for when the mic is off or misheard.
  Future<String?> _askByText() async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF111827),
        title: const Text(
          'Demander',
          style: TextStyle(color: Colors.white),
        ),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(
            hintText: 'Détour, arrêt, « j\'arrive avant 18 h ? »…',
            hintStyle: TextStyle(color: Colors.white38),
          ),
          onSubmitted: (v) => Navigator.of(ctx).pop(v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Annuler'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text),
            child: const Text('Envoyer'),
          ),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  Future<void> _processAsk(String said) async {
    _assistantFeedback('Compris : « $said »…');
    final k.TripIntent parsed;
    try {
      final (result, _) = await _session.parse(said);
      parsed = result;
    } catch (e) {
      _assistantFeedback(_friendlyError(e));
      return;
    }
    if (!mounted) return;

    final newStops = parsed.stops
        .where((s) => s.kind == k.PlaceKind.category)
        .toList();
    // Avoid-constraints the request may carry, applied on top of the trip's.
    final addHard = parsed.hard
        .where((h) => h is k.AvoidTolls || h is k.AvoidHighways)
        .toList();

    if (newStops.isEmpty && addHard.isEmpty) {
      // Not a change to the trip. Genuinely off-topic requests (music, a
      // cancellation) are declined; anything else is treated as a question
      // about the drive and answered from the live trip facts.
      if (parsed.rejectReason == k.RejectReason.notNavigation ||
          parsed.rejectReason == k.RejectReason.cancel) {
        _assistantFeedback('Demande non comprise : « $said »');
        if (!_muted) await _voice.say('Je n\'ai pas compris la demande.');
        return;
      }
      await _answerQuestion(said);
      return;
    }

    final current = _intent;
    final merged = <k.HardConstraint>[
      ...?current?.hard,
      for (final h in addHard)
        if (!(current?.hard.any((c) => c.runtimeType == h.runtimeType) ??
            false))
          h,
    ];
    await _applyTripChange(newStops: newStops, replaceHard: merged);
  }

  /// Answer a spoken question about the drive — "why here?", "will I make it by
  /// six?", "how much am I saving?" — from the live trip facts.
  ///
  /// The facts are assembled here so the model cannot invent any; it only
  /// reasons over them. Falls back to admitting it cannot answer rather than
  /// guessing.
  Future<void> _answerQuestion(String question) async {
    final facts = _liveTripFacts();
    if (facts == null) {
      _assistantFeedback('Aucun trajet en cours à propos duquel répondre.');
      return;
    }
    _assistantFeedback('Je réfléchis…');
    final answer = await _session.answerOnTrip(facts, question);
    if (!mounted) return;
    if (answer == null) {
      _assistantFeedback('Assistant indisponible.');
      if (!_muted) await _voice.say('Je ne peux pas répondre pour le moment.');
      return;
    }
    // The answer stays up long enough to read, and is spoken.
    _assistantFeedback(answer, seconds: 10);
    if (!_muted) await _voice.say(answer);
  }

  /// The live trip, written down as plain facts for the assistant. Only what is
  /// actually known — an absent field is left out rather than guessed, so the
  /// model is never handed a number to invent around.
  String? _liveTripFacts() {
    final g = _guided;
    final eta = _arrival;
    if (g == null || eta == null) return null;
    final c = _plan?.best?.candidate;
    final f = StringBuffer();
    if (_destinationLabel != null) {
      f.writeln('Destination: ${_destinationLabel!}');
    }
    f.writeln(
      'Arrivée prévue: à ${k.formatClock(eta.arrival)} '
      '(dans ${k.formatRemaining(eta.remaining)}, '
      '${k.formatDistance(eta.remainingMetres, metric: _settings.metric)} '
      'restants)',
    );
    if (g.currentStreet != null) {
      f.writeln('Route actuelle: ${g.currentStreet}');
    }
    final next = g.nextManeuver;
    if (next != null && !g.isOffRoute) {
      final where = next.street ?? next.message ?? 'la prochaine manœuvre';
      f.writeln(
        'Prochaine manœuvre: dans '
        '${k.formatDistance(g.distanceToManeuver, metric: _settings.metric)}'
        ' — $where',
      );
    }
    final after = g.followingManeuver;
    if (after != null && after.street != null) {
      f.writeln('Manœuvre suivante: ${after.street}');
    }
    if (_trafficDelay != null && _trafficDelay!.inMinutes >= 1) {
      f.writeln('Retard dû au trafic: ${_trafficDelay!.inMinutes} min');
    }
    final offer = _fasterOffer;
    if (offer != null) {
      f.writeln(
        'Itinéraire plus rapide disponible: gain ${offer.saved.inMinutes} min',
      );
    }
    if (c != null && c.hasToll) {
      f.writeln('Cet itinéraire comporte un péage');
    }
    if (_speedKnown && !_gpsLost) {
      f.writeln(
        'Vitesse actuelle: ${(_speed * 3.6).round()} km/h'
        '${_limitKmh != null ? ' (limite $_limitKmh)' : ''}',
      );
    }
    return f.toString();
  }

  /// Recompose the trip under way with extra stops and/or new constraints.
  ///
  /// Shared by the category menu and the spoken request: both change a trip
  /// that already has a destination, keep its other stops and constraints, and
  /// re-route from where the car is now.
  Future<void> _applyTripChange({
    List<k.Stop> newStops = const [],
    List<k.HardConstraint>? replaceHard,
  }) async {
    final from = _position;
    final destination = _destination;
    final intent = _intent;
    if (from == null || destination == null || intent == null) {
      setState(
        () => _status = from == null
            ? 'Position inconnue — modification impossible.'
            : 'Aucun trajet en cours à modifier.',
      );
      return;
    }

    setState(() {
      _busy = true;
      _status = 'Recherche…';
    });

    try {
      // Keeping the original stops and constraints matters: a détour for
      // toilets must not drop the café already on the way, nor put a "sans
      // péage" trip back on a motorway.
      final changed = k.TripIntent(
        destination: intent.destination,
        stops: [...intent.stops, ...newStops],
        hard: replaceHard ?? intent.hard,
        soft: intent.soft,
      );
      final trip = await _session.composeTrip(
        intent: changed,
        origin: from,
        destination: destination,
      );

      if (trip.plan.best == null) {
        setState(() => _status = 'Aucun itinéraire avec cette demande.');
        return;
      }
      // A stop was asked for but none found: report it rather than silently
      // routing without it.
      if (newStops.isNotEmpty && trip.stops.where((s) => s.honoured).isEmpty) {
        setState(() => _status = 'Rien trouvé sur la route');
        if (!_muted) await _voice.say('Je n\'ai rien trouvé sur la route.');
        return;
      }

      _intent = changed;
      final honoured = trip.stops.where((s) => s.honoured).toList();
      final beforeDeparture = _preview != null;
      setState(() {
        _plan = trip.plan;
        _status = honoured.isEmpty
            ? 'Itinéraire mis à jour'
            : 'via ${honoured.last.chosen!.name}';
        if (beforeDeparture) {
          _preview = trip;
          _stopPoints = [
            for (final stop in trip.stops)
              if (stop.chosen != null)
                (name: stop.chosen!.name, at: stop.chosen!.position),
          ];
        }
      });
      await _drawRoute(trip.plan, frame: beforeDeparture);
      if (!beforeDeparture) _startGuidance(trip.plan);
      if (!_muted && honoured.isNotEmpty) {
        await _voice.say('Arrêt ajouté, ${honoured.last.chosen!.name}.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// One line describing a key's state without ever showing it: a custom key
  /// by its last four characters, otherwise whether the build supplied one.
  String _keyStatus({required String? custom, required bool effective}) {
    if (custom != null && custom.isNotEmpty) {
      final tail = custom.length <= 4
          ? custom
          : custom.substring(custom.length - 4);
      return 'Personnalisée · …$tail';
    }
    return effective ? 'Fournie par l\'application' : 'Non configurée';
  }

  /// Prompt for an API key. Returns via [onSaved]: the trimmed key, or null to
  /// clear it back to the compiled-in default. Cancelling changes nothing.
  Future<void> _editApiKey({
    required String title,
    required String hint,
    required String? current,
    required Future<void> Function(String?) onSaved,
  }) async {
    final controller = TextEditingController(text: current ?? '');
    const clear = ' clear';
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF111827),
        title: Text(title, style: const TextStyle(color: Colors.white)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(hint, style: const TextStyle(color: Colors.white38)),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(
                hintText: 'Collez votre clé',
                hintStyle: TextStyle(color: Colors.white24),
              ),
            ),
          ],
        ),
        actions: [
          if (current != null && current.isNotEmpty)
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(clear),
              child: const Text('Effacer'),
            ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Annuler'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('Enregistrer'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (result == null) return; // cancelled or dismissed
    await onSaved(result == clear || result.isEmpty ? null : result);
  }

  /// Prompt for a positive number (battery kWh, consumption). Ignores a blank
  /// or unparseable entry rather than storing a zero that would break planning.
  Future<void> _editNumber({
    required String title,
    required double current,
    required void Function(double) onSaved,
  }) async {
    final controller = TextEditingController(text: _trimNum(current));
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF111827),
        title: Text(title, style: const TextStyle(color: Colors.white)),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          style: const TextStyle(color: Colors.white),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Annuler'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('Enregistrer'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (result == null) return;
    final value = double.tryParse(result.replaceAll(',', '.'));
    if (value != null && value > 0) onSaved(value);
  }

  static String _trimNum(double v) =>
      v == v.roundToDouble() ? v.round().toString() : v.toString();

  static String _connectorLabel(String c) => switch (c) {
    'type2' => 'Type 2',
    'ccs' => 'CCS Combo',
    'chademo' => 'CHAdeMO',
    _ => 'Tous',
  };

  Future<void> _openSettings() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF111827),
      // The list outgrew the default sheet: saving Maison and Travail sat
      // below the fold with no way to reach them, because a Column does not
      // scroll and a sheet that is not scroll-controlled will not grow.
      isScrollControlled: true,
      builder: (_) => StatefulBuilder(
        builder: (_, setSheet) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.85,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SwitchListTile(
                    title: const Text(
                      'Guidage vocal',
                      style: TextStyle(color: Colors.white),
                    ),
                    value: _settings.voice,
                    onChanged: (v) {
                      setSheet(() => _settings.voice = v);
                      setState(() => _muted = !v);
                      _voice.muted = _muted;
                      _settings.save();
                    },
                  ),
                  SwitchListTile(
                    title: const Text(
                      'Éviter les péages par défaut',
                      style: TextStyle(color: Colors.white),
                    ),
                    value: _settings.avoidTollsByDefault,
                    onChanged: (v) {
                      setSheet(() => _settings.avoidTollsByDefault = v);
                      _settings.save();
                    },
                  ),
                  SwitchListTile(
                    title: const Text(
                      'Éviter les autoroutes par défaut',
                      style: TextStyle(color: Colors.white),
                    ),
                    value: _settings.avoidHighwaysByDefault,
                    onChanged: (v) {
                      setSheet(() => _settings.avoidHighwaysByDefault = v);
                      _settings.save();
                    },
                  ),
                  SwitchListTile(
                    title: const Text(
                      'Kilomètres',
                      style: TextStyle(color: Colors.white),
                    ),
                    subtitle: const Text(
                      'Désactiver pour miles et yards',
                      style: TextStyle(color: Colors.white38),
                    ),
                    value: _settings.metric,
                    onChanged: (v) {
                      setSheet(() => _settings.metric = v);
                      _settings.save();
                      setState(() {});
                    },
                  ),
                  SwitchListTile(
                    title: const Text(
                      'Confirmer avant de partir',
                      style: TextStyle(color: Colors.white),
                    ),
                    subtitle: const Text(
                      'Voir l\'itinéraire avant que le guidage '
                      'ne démarre',
                      style: TextStyle(color: Colors.white38),
                    ),
                    value: _settings.confirmBeforeDeparting,
                    onChanged: (v) {
                      setSheet(() => _settings.confirmBeforeDeparting = v);
                      _settings.save();
                    },
                  ),
                  SwitchListTile(
                    title: const Text(
                      'Carte sombre la nuit',
                      style: TextStyle(color: Colors.white),
                    ),
                    value: _settings.autoNight,
                    onChanged: (v) {
                      setSheet(() => _settings.autoNight = v);
                      _settings.save();
                      setState(() {});
                    },
                  ),
                  SwitchListTile(
                    title: const Text(
                      'Alerte de survitesse',
                      style: TextStyle(color: Colors.white),
                    ),
                    subtitle: const Text(
                      'Bip quand vous dépassez la limite',
                      style: TextStyle(color: Colors.white38),
                    ),
                    value: _settings.overspeedAlert,
                    onChanged: (v) {
                      setSheet(() => _settings.overspeedAlert = v);
                      _settings.save();
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.map, color: Colors.white54),
                    title: const Text(
                      'Fond de carte',
                      style: TextStyle(color: Colors.white),
                    ),
                    subtitle: Text(
                      _settings.basemap == 'tomtom'
                          ? 'TomTom · aligné au tracé'
                          : 'OpenStreetMap · ouvert',
                      style: const TextStyle(color: Colors.white38),
                    ),
                    onTap: () async {
                      final picked = await showDialog<String>(
                        context: context,
                        builder: (_) => SimpleDialog(
                          backgroundColor: const Color(0xFF111827),
                          title: const Text(
                            'Fond de carte',
                            style: TextStyle(color: Colors.white),
                          ),
                          children: [
                            for (final opt in const [
                              ('osm', 'OpenStreetMap', 'Ouvert, sans clé'),
                              (
                                'tomtom',
                                'TomTom',
                                'Aligné au tracé · utilise le quota',
                              ),
                            ])
                              SimpleDialogOption(
                                onPressed: () =>
                                    Navigator.of(context).pop(opt.$1),
                                child: Row(
                                  children: [
                                    Icon(
                                      _settings.basemap == opt.$1
                                          ? Icons.radio_button_checked
                                          : Icons.radio_button_unchecked,
                                      color: _settings.basemap == opt.$1
                                          ? const Color(0xFF60A5FA)
                                          : Colors.white38,
                                      size: 22,
                                    ),
                                    const SizedBox(width: 12),
                                    Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          opt.$2,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 16,
                                          ),
                                        ),
                                        Text(
                                          opt.$3,
                                          style: const TextStyle(
                                            color: Colors.white38,
                                            fontSize: 13,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      );
                      if (picked == null) return;
                      if (picked == 'tomtom' && !_session.hasTomtomKey) {
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                'Aucune clé TomTom : renseignez-la d\'abord '
                                'dans « Clés API ».',
                              ),
                            ),
                          );
                        }
                        return;
                      }
                      setSheet(() => _settings.basemap = picked);
                      await _settings.save();
                      setState(() {}); // rebuild the map with the new style
                    },
                  ),
                  SwitchListTile(
                    secondary: const Icon(
                      Icons.electric_car,
                      color: Colors.white54,
                    ),
                    title: const Text(
                      'Véhicule électrique',
                      style: TextStyle(color: Colors.white),
                    ),
                    subtitle: const Text(
                      'Planifier les arrêts recharge',
                      style: TextStyle(color: Colors.white38),
                    ),
                    value: _settings.evEnabled,
                    onChanged: (v) {
                      setSheet(() => _settings.evEnabled = v);
                      _settings.save();
                    },
                  ),
                  if (_settings.evEnabled) ...[
                    ListTile(
                      contentPadding: const EdgeInsets.only(left: 72, right: 16),
                      title: const Text(
                        'Capacité batterie',
                        style: TextStyle(color: Colors.white),
                      ),
                      subtitle: Text(
                        '${_settings.evUsableKwh.round()} kWh utiles',
                        style: const TextStyle(color: Colors.white38),
                      ),
                      onTap: () => _editNumber(
                        title: 'Capacité batterie (kWh utiles)',
                        current: _settings.evUsableKwh,
                        onSaved: (v) {
                          setSheet(() => _settings.evUsableKwh = v);
                          _settings.save();
                        },
                      ),
                    ),
                    ListTile(
                      contentPadding: const EdgeInsets.only(left: 72, right: 16),
                      title: const Text(
                        'Consommation',
                        style: TextStyle(color: Colors.white),
                      ),
                      subtitle: Text(
                        '${_settings.evConsumptionKwhPer100km.toStringAsFixed(1)}'
                        ' kWh/100 km',
                        style: const TextStyle(color: Colors.white38),
                      ),
                      onTap: () => _editNumber(
                        title: 'Consommation (kWh / 100 km)',
                        current: _settings.evConsumptionKwhPer100km,
                        onSaved: (v) {
                          setSheet(
                            () => _settings.evConsumptionKwhPer100km = v,
                          );
                          _settings.save();
                        },
                      ),
                    ),
                    ListTile(
                      contentPadding: const EdgeInsets.only(left: 72, right: 16),
                      title: const Text(
                        'Connecteur',
                        style: TextStyle(color: Colors.white),
                      ),
                      subtitle: Text(
                        _connectorLabel(_settings.evConnector),
                        style: const TextStyle(color: Colors.white38),
                      ),
                      onTap: () async {
                        final picked = await showDialog<String>(
                          context: context,
                          builder: (_) => SimpleDialog(
                            backgroundColor: const Color(0xFF111827),
                            title: const Text(
                              'Connecteur',
                              style: TextStyle(color: Colors.white),
                            ),
                            children: [
                              for (final opt in const [
                                ('any', 'Tous'),
                                ('type2', 'Type 2'),
                                ('ccs', 'CCS Combo'),
                                ('chademo', 'CHAdeMO'),
                              ])
                                SimpleDialogOption(
                                  onPressed: () =>
                                      Navigator.of(context).pop(opt.$1),
                                  child: Text(
                                    opt.$2,
                                    style: TextStyle(
                                      color: _settings.evConnector == opt.$1
                                          ? const Color(0xFF60A5FA)
                                          : Colors.white,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        );
                        if (picked == null) return;
                        setSheet(() => _settings.evConnector = picked);
                        await _settings.save();
                      },
                    ),
                  ],
                  ListTile(
                    leading: const Icon(
                      Icons.record_voice_over,
                      color: Colors.white54,
                    ),
                    title: const Text(
                      'Voix',
                      style: TextStyle(color: Colors.white),
                    ),
                    subtitle: Text(
                      _settings.voiceName ?? 'Voix du système',
                      style: const TextStyle(color: Colors.white38),
                    ),
                    onTap: () async {
                      final available = await _voice.voices();
                      if (!mounted) return;
                      if (available.isEmpty) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text(
                              'Aucune voix française installée sur cet appareil',
                            ),
                          ),
                        );
                        return;
                      }
                      final picked = await showDialog<String>(
                        context: context,
                        builder: (_) => SimpleDialog(
                          backgroundColor: const Color(0xFF111827),
                          title: const Text(
                            'Voix',
                            style: TextStyle(color: Colors.white),
                          ),
                          children: [
                            for (final v in available)
                              SimpleDialogOption(
                                onPressed: () => Navigator.of(context).pop(v),
                                child: Text(
                                  v,
                                  style: const TextStyle(color: Colors.white70),
                                ),
                              ),
                          ],
                        ),
                      );
                      if (picked == null) return;
                      await _voice.useVoice(picked);
                      // Speak it: a voice is chosen by ear, not by name, and
                      // this is the one utterance the mute switch must not
                      // swallow — the driver pressed the button that speaks.
                      await _voice.say('Voici ma voix.', force: true);
                      setSheet(() => _settings.voiceName = picked);
                      await _settings.save();
                    },
                  ),
                  // Saved places are editable, not just settable — a home that
                  // moved and cannot be cleared is worse than none.
                  for (final key in ['home', 'work'])
                    if (_session.saved[key] != null)
                      ListTile(
                        leading: Icon(
                          key == 'home' ? Icons.home : Icons.work,
                          color: Colors.white54,
                        ),
                        title: Text(
                          key == 'home' ? 'Maison' : 'Travail',
                          style: const TextStyle(color: Colors.white),
                        ),
                        subtitle: Text(
                          '${_session.saved[key]!.lat.toStringAsFixed(4)}, '
                          '${_session.saved[key]!.lng.toStringAsFixed(4)}',
                          style: const TextStyle(color: Colors.white38),
                        ),
                        trailing: IconButton(
                          icon: const Icon(
                            Icons.delete_outline,
                            color: Colors.white38,
                          ),
                          onPressed: () async {
                            await _favourites?.clear(key);
                            setSheet(() {});
                            setState(() => _session.saved.remove(key));
                          },
                        ),
                      ),
                  if (_recents.isNotEmpty)
                    ListTile(
                      leading: const Icon(
                        Icons.history_toggle_off,
                        color: Colors.white54,
                      ),
                      title: const Text(
                        'Effacer l\'historique',
                        style: TextStyle(color: Colors.white),
                      ),
                      onTap: () async {
                        final prefs = await SharedPreferences.getInstance();
                        await prefs.remove('recents');
                        setSheet(() {});
                        setState(() => _recents = const []);
                      },
                    ),
                  if ((_driverProfile?.trips ?? 0) > 0) ...[
                    const Padding(
                      padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          'PRÉFÉRENCES APPRISES',
                          style: TextStyle(
                            color: Colors.white38,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 1,
                          ),
                        ),
                      ),
                    ),
                    ListTile(
                      leading: const Icon(
                        Icons.auto_awesome,
                        color: Colors.white54,
                      ),
                      title: Text(
                        _learnedSummary(_driverProfile!),
                        style: const TextStyle(color: Colors.white),
                      ),
                      subtitle: Text(
                        'Sur ${_driverProfile!.trips} trajet'
                        '${_driverProfile!.trips > 1 ? 's' : ''}',
                        style: const TextStyle(color: Colors.white38),
                      ),
                      trailing: TextButton(
                        onPressed: () async {
                          await _driverProfile!.reset();
                          setSheet(() {});
                        },
                        child: const Text('Réinitialiser'),
                      ),
                    ),
                  ],
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        'CLÉS API',
                        style: TextStyle(
                          color: Colors.white38,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1,
                        ),
                      ),
                    ),
                  ),
                  ListTile(
                    leading: const Icon(Icons.vpn_key, color: Colors.white54),
                    title: const Text(
                      'Clé TomTom',
                      style: TextStyle(color: Colors.white),
                    ),
                    subtitle: Text(
                      _keyStatus(
                        custom: _settings.tomtomKey,
                        effective: _session.hasTomtomKey,
                      ),
                      style: const TextStyle(color: Colors.white38),
                    ),
                    onTap: () => _editApiKey(
                      title: 'Clé TomTom',
                      hint: 'Itinéraire, trafic et recherche',
                      current: _settings.tomtomKey,
                      onSaved: (v) async {
                        _settings.tomtomKey = v;
                        await _settings.save();
                        _session.applyKeys(
                          tomtom: _settings.tomtomKey,
                          ollama: _settings.ollamaKey,
                        );
                        setSheet(() {});
                        setState(
                          () => _status = _session.configurationProblem ?? '',
                        );
                      },
                    ),
                  ),
                  ListTile(
                    leading: const Icon(Icons.vpn_key, color: Colors.white54),
                    title: const Text(
                      'Clé Ollama',
                      style: TextStyle(color: Colors.white),
                    ),
                    subtitle: Text(
                      _keyStatus(
                        custom: _settings.ollamaKey,
                        effective: _session.hasOllamaKey,
                      ),
                      style: const TextStyle(color: Colors.white38),
                    ),
                    onTap: () => _editApiKey(
                      title: 'Clé Ollama',
                      hint: 'Copilote IA et briefing de trajet',
                      current: _settings.ollamaKey,
                      onSaved: (v) async {
                        _settings.ollamaKey = v;
                        await _settings.save();
                        _session.applyKeys(
                          tomtom: _settings.tomtomKey,
                          ollama: _settings.ollamaKey,
                        );
                        setSheet(() {});
                        setState(
                          () => _status = _session.configurationProblem ?? '',
                        );
                      },
                    ),
                  ),
                  ListTile(
                    leading: const Icon(Icons.home, color: Colors.white54),
                    title: const Text(
                      'Enregistrer ici comme Maison',
                      style: TextStyle(color: Colors.white),
                    ),
                    onTap: () async {
                      final here = _position;
                      if (here == null || _favourites == null) {
                        // Saving a place needs to know where you are, and an
                        // underground car park is exactly where someone taps
                        // this.
                        setState(
                          () => _status =
                              'Position inconnue — rien à enregistrer.',
                        );
                        if (mounted) Navigator.of(context).pop();
                        return;
                      }
                      await _favourites!.set('home', here.lat, here.lng);
                      _session.saved['home'] = here;
                      if (mounted) Navigator.of(context).pop();
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.work, color: Colors.white54),
                    title: const Text(
                      'Enregistrer ici comme Travail',
                      style: TextStyle(color: Colors.white),
                    ),
                    onTap: () async {
                      final here = _position;
                      if (here == null || _favourites == null) {
                        // Saving a place needs to know where you are, and an
                        // underground car park is exactly where someone taps
                        // this.
                        setState(
                          () => _status =
                              'Position inconnue — rien à enregistrer.',
                        );
                        if (mounted) Navigator.of(context).pop();
                        return;
                      }
                      await _favourites!.set('work', here.lat, here.lng);
                      _session.saved['work'] = here;
                      if (mounted) Navigator.of(context).pop();
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _loadRecents() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList('recents') ?? const [];
    final parsed = <Recent>[];
    for (final entry in raw) {
      try {
        parsed.add(Recent.fromJson(jsonDecode(entry) as Map<String, dynamic>));
      } catch (_) {
        // Entries written before recents were structured are plain strings:
        // a spoken phrase with no coordinates, kept re-parsable.
        parsed.add(Recent(label: entry));
      }
    }
    if (mounted) setState(() => _recents = parsed);
  }

  Future<void> _remember(Recent recent) async {
    final prefs = await SharedPreferences.getInstance();
    // Most recent first, no duplicates by label, five kept — a list longer
    // than the screen is a list nobody scrolls while parked.
    final updated = [
      recent,
      ..._recents.where((r) => r.label != recent.label),
    ].take(5).toList();
    await prefs.setStringList('recents', [
      for (final r in updated) jsonEncode(r.toJson()),
    ]);
    if (mounted) setState(() => _recents = updated);
  }

  /// Explain before asking.
  ///
  /// Android shows a bare permission dialog with no context, and a large share
  /// of people refuse by reflex — then the app is useless and they never learn
  /// why. One screen saying what each permission buys turns a reflex into a
  /// decision.
  Future<void> _explainPermissions() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('onboarded') == true) return;
    if (!mounted) return;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        // Four explanations plus a title do not fit a phone on its side, and
        // AlertDialog clips rather than scrolls unless told otherwise.
        scrollable: true,
        backgroundColor: const Color(0xFF111827),
        title: const Text(
          'Avant de commencer',
          style: TextStyle(color: Colors.white),
        ),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.my_location, color: Colors.white70),
              title: Text(
                'Position précise',
                style: TextStyle(color: Colors.white),
              ),
              subtitle: Text(
                'Pour vous guider virage par virage. Sans elle, aucun '
                'itinéraire ne peut partir d\'où vous êtes.',
                style: TextStyle(color: Colors.white54),
              ),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.mic, color: Colors.white70),
              title: Text('Micro', style: TextStyle(color: Colors.white)),
              subtitle: Text(
                'Pour dire où vous allez sans lâcher le volant. '
                'Facultatif — le clavier fonctionne.',
                style: TextStyle(color: Colors.white54),
              ),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.notifications, color: Colors.white70),
              title: Text(
                'Notification',
                style: TextStyle(color: Colors.white),
              ),
              subtitle: Text(
                'Elle garde la navigation en vie quand vous répondez au '
                'téléphone.',
                style: TextStyle(color: Colors.white54),
              ),
            ),
          ],
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Continuer'),
          ),
        ],
      ),
    );
    await prefs.setBool('onboarded', true);
  }

  /// Speed without a trip. Stops the moment guidance takes over, so the two
  /// feeds never both hold the GPS open.
  void _startFreeDrive() {
    _freeDrive?.cancel();
    // Not a foreground service: idle speed does not need to survive
    // backgrounding, and a foreground stream here would be the one guidance
    // then collides with.
    _freeDrive = _session.positions(foreground: false).listen((sample) {
      if (!mounted || _guidance != null) return;
      final (position, speed) = sample;
      setState(() {
        _position = position;
        if (speed >= 0) {
          _speed = speed;
          _speedKnown = true;
        }
      });
    });
  }

  Future<void> _locate() async {
    await _explainPermissions();
    final here = await _session.currentPosition();
    if (here == null) {
      // This used to promise the trip would start from the centre of the map.
      // It cannot: every route needs an origin, and with no position and no
      // saved home there is none, so the next thing the driver saw was
      // "Position inconnue" on every attempt. Say what is true and offer the
      // one action that fixes it.
      setState(() => _status = 'Position refusée — aucun trajet possible.');
      if (!mounted) return;
      final open = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          backgroundColor: const Color(0xFF111827),
          title: const Text(
            'Position nécessaire',
            style: TextStyle(color: Colors.white),
          ),
          content: const Text(
            'Sans la position, l\'application ne sait pas d\'où vous partez '
            'et ne peut calculer aucun itinéraire.',
            style: TextStyle(color: Colors.white70, fontSize: 17),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Plus tard'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Ouvrir les réglages'),
            ),
          ],
        ),
      );
      if (open == true) await Geolocator.openAppSettings();
      return;
    }
    setState(() {
      _position = here;
      // Until a profile store exists, "home" is where the app first saw you.
      _session.saved.putIfAbsent('home', () => here);
    });
    _startFreeDrive();
    _selfMovingCamera = true;
    _map?.animateCamera(
      CameraUpdate.newLatLngZoom(LatLng(here.lat, here.lng), 14),
    );
  }

  Future<void> _go(String utterance) async {
    if (utterance.trim().isEmpty || _busy) return;
    final problem = _session.configurationProblem;
    if (problem != null) {
      setState(() => _status = problem);
      return;
    }

    setState(() {
      _busy = true;
      _status = 'Analyse…';
      _prompt = null;
    });

    try {
      final (parsed, _) = await _session.parse(utterance);
      // The avoid-by-default settings were applied on the typed path only,
      // while their own description promises "every trip unless the utterance
      // says otherwise" — which is this path, the one that had them missing.
      // Someone who never takes tolls was charged for saying so out loud.
      //
      // Added only when absent: if the parser already heard "sans péage" there
      // is nothing to add, and the schema has no way to ask for a toll road,
      // so there is no request here to contradict.
      final intent = _withDefaults(parsed);
      _intent = intent;
      _arrived = false;

      if (intent.reject) {
        setState(() => _status = 'Ce n\'est pas une demande de navigation.');
        return;
      }
      final destination = intent.destination;
      if (destination == null || destination.isUnspecified) {
        setState(() => _status = 'Aucune destination exprimée.');
        return;
      }

      final origin = _position ?? _session.saved['home'];
      if (origin == null) {
        setState(() => _status = 'Position inconnue.');
        return;
      }

      // A category destination is chosen by the composer, which searches
      // rather than geocodes a category word.
      (k.LatLng, String)? resolved;
      if (destination.kind != k.PlaceKind.category) {
        setState(() => _status = 'Recherche de la destination…');
        resolved = await _session.resolve(destination, near: _position);
        if (resolved == null) {
          setState(() => _status = 'Destination introuvable.');
          return;
        }
      }

      setState(
        () => _status = intent.stops.isEmpty
            ? 'Calcul de l\'itinéraire…'
            : 'Recherche d\'un arrêt sur la route…',
      );
      final trip = await _session.composeTrip(
        intent: intent,
        origin: origin,
        destination: resolved?.$1,
      );
      final plan = trip.plan;
      _destination = resolved?.$1 ?? trip.destinationPoi?.position;

      final label =
          resolved?.$2.split(',').first ??
          trip.destinationPoi?.name ??
          'Destination';
      _destinationLabel = label;
      setState(() {
        _plan = plan;
        _status = plan.problem != null
            ? 'Aucun itinéraire.'
            : [
                label,
                '${(plan.best!.candidate.distanceMetres / 1000).toStringAsFixed(0)} km',
                for (final s in trip.stops.where((s) => s.honoured))
                  'via ${s.chosen!.name}',
              ].join(' · ');
      });

      // Stops the user asked for and did not get are said out loud, never
      // quietly dropped — the whole point of parsing them.
      for (final missed in trip.unhonoured) {
        await _voice.say(
          'Je n\'ai pas trouvé ${missed.requested.value} '
          'sur cet itinéraire.',
        );
      }

      // Framing the whole route and then animating to driving view issues two
      // camera animations back to back, and the second is swallowed by the
      // first — which is why the driving view never appeared even after the
      // camera was "fixed". Skip the framing when guidance follows.
      await _drawRoute(plan, frame: true);
      // Stored as a phrase, not a place: the utterance may carry a time or a
      // stop, and re-parsing it next time keeps those rather than freezing a
      // single point.
      unawaited(_remember(Recent(label: utterance)));
      if (_settings.confirmBeforeDeparting) {
        setState(() {
          _preview = trip;
          _stopPoints = [
            for (final stop in trip.stops)
              if (stop.chosen != null)
                (name: stop.chosen!.name, at: stop.chosen!.position),
          ];
        });
      } else {
        await _acceptPreview(trip);
      }
    } catch (e) {
      setState(() => _status = _friendlyError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Mirror the live instruction onto the lock screen.
  ///
  /// Throttled to whole units of what it displays: the text only changes when
  /// the rounded distance or the manoeuvre does, so a notification that is
  /// rewritten every five metres is rewritten a few times a minute instead.
  String? _lastNotice;

  /// What the status line said when it last changed, and when.
  ///
  /// The line itself is only rendered when no manoeuvre card is up, so every
  /// failure reported during a drive — no network, the service not answering,
  /// a stop that could not be added — was written to something the driver
  /// could not see, at exactly the moment it mattered. Tracked here so the
  /// same text can appear briefly over the driving screen instead.
  String _bannerText = '';
  DateTime _bannerAt = DateTime.fromMillisecondsSinceEpoch(0);

  void _pushToNotification(k.GuidanceState state) {
    final next = state.nextManeuver;
    final eta = _arrival;
    if (next == null || eta == null) return;
    final title =
        '${k.formatDistance(state.distanceToManeuver, metric: _settings.metric)}'
        ' · ${next.street ?? next.message ?? 'Continuez'}';
    final text =
        'Arrivée ${k.formatClock(eta.arrival)} · '
        '${k.formatRemaining(eta.remaining)}';
    final combined = '$title|$text';
    if (combined == _lastNotice) return;
    _lastNotice = combined;
    unawaited(Voice.guidanceNotice(title, text));
  }

  /// Mirror the live instruction onto the head unit.
  ///
  /// Sent on every fix: the car draws its own card and a stale distance on a
  /// dashboard is worse than none, since the driver has no second screen to
  /// check it against.
  void _pushToCar(k.GuidanceState state) {
    final next = state.nextManeuver;
    final eta = _arrival;
    if (next == null || eta == null) return;
    unawaited(CarLink.position(state.snapped));
    unawaited(
      CarLink.guidance(
        maneuver: next.kind,
        distanceMetres: state.distanceToManeuver,
        cue: next.message ?? next.street ?? 'Continuez',
        road: next.street,
        nextManeuver: state.followingManeuver?.kind,
        nextCue:
            state.followingManeuver?.message ?? state.followingManeuver?.street,
        remaining: eta.remaining,
        remainingMetres: eta.remainingMetres,
        arrival: eta.arrival,
      ),
    );
  }

  /// The layers MapLibre's LocationComponent draws its puck with. Hiding them
  /// removes the raw-GPS puck while leaving the location engine — and the
  /// onUserLocationUpdated feed guidance depends on — running.
  static const _puckLayers = [
    'mapbox-location-foreground-layer',
    'mapbox-location-background-layer',
    'mapbox-location-bearing-layer',
    'mapbox-location-shadow-layer',
    'mapbox-location-accuracy-layer',
  ];

  Future<void> _setPuckHidden(bool hidden) async {
    final map = _map;
    if (map == null) return;
    for (final id in _puckLayers) {
      try {
        await map.setLayerVisibility(id, !hidden);
      } catch (_) {
        // Layer not present yet or refused — best-effort.
      }
    }
    _puckHidden = hidden;
  }

  /// Register the chevron icon with the current style. Images are dropped on a
  /// style reload, so this runs on every style load. Icon images need no glyphs
  /// (unlike text), which is exactly why this renders where the '▲' did not.
  Future<void> _registerChevronImage() async {
    final map = _map;
    if (map == null) return;
    try {
      final bytes = await rootBundle.load('assets/chevron.png');
      await map.addImage('chevron', bytes.buffer.asUint8List());
      _chevronReady = true;
    } catch (_) {
      _chevronReady = false; // no icon -> we keep the built-in puck
    }
  }

  /// Move the snapped vehicle chevron, creating it on the first fix. Crucially,
  /// the built-in puck is hidden ONLY after the chevron is actually added, so a
  /// failure leaves the reliable arrow on the map rather than nothing.
  /// Rotation follows course-up (glyph points up) / north-up (rotate to bearing)
  /// under the viewport rotation-alignment icons use by default.
  Future<void> _updateChevron(k.LatLng at, double bearing) async {
    final map = _map;
    if (map == null || !_chevronReady) return;
    final rotate = _northUp ? bearing : 0.0;
    final geo = LatLng(at.lat, at.lng);
    final existing = _chevron;
    if (existing != null) {
      try {
        await map.updateSymbol(
          existing,
          SymbolOptions(geometry: geo, iconRotate: rotate),
        );
        return;
      } catch (_) {
        _chevron = null; // lost to a style reload; re-add below
      }
    }
    try {
      _chevron = await map.addSymbol(
        SymbolOptions(
          geometry: geo,
          iconImage: 'chevron',
          iconSize: 0.4,
          iconRotate: rotate,
        ),
      );
      if (!_puckHidden) await _setPuckHidden(true);
    } catch (_) {
      // Symbol failed — leave the built-in puck visible.
    }
  }

  Future<void> _removeChevron() async {
    final map = _map;
    final chevron = _chevron;
    _chevron = null;
    if (map != null && chevron != null) {
      try {
        await map.removeSymbol(chevron);
      } catch (_) {}
    }
    if (_puckHidden) await _setPuckHidden(false);
  }

  /// Grey out what is behind the driver, at most once every ten seconds.
  ///
  /// Rewriting a polyline on every fix would redraw the whole line several
  /// times a second for a change of a few metres, which is a lot of work to
  /// produce something nobody can see moving.
  Future<void> _dimTravelled(k.GuidanceState state) async {
    final map = _map;
    final geometry = _plan?.best?.candidate.geometry;
    if (map == null || geometry == null || state.geometryIndex < 1) return;

    final now = DateTime.now();
    final last = _passedDrawnAt;
    if (last != null && now.difference(last) < const Duration(seconds: 10)) {
      return;
    }
    _passedDrawnAt = now;

    final upTo = state.geometryIndex.clamp(1, geometry.length - 1);
    final passed = [
      for (final p in geometry.sublist(0, upTo + 1)) LatLng(p.lat, p.lng),
    ];

    final existing = _passedLine;
    if (existing != null) {
      // Updated rather than removed and re-added: the second flickers.
      await map.updateLine(existing, LineOptions(geometry: passed));
      return;
    }
    _passedLine = await map.addLine(
      LineOptions(
        geometry: passed,
        lineColor: '#8fa3bf',
        lineWidth: 8,
        lineOpacity: 0.95,
        lineJoin: 'round',
      ),
    );
  }

  /// Destination at the end of the line, stops where they were chosen.
  ///
  /// Two concentric circles rather than a pin: the style's sprite sheet is the
  /// map provider's business and may not carry the icon we ask for, whereas a
  /// circle is drawn by the renderer itself and cannot go missing.
  Future<void> _drawMarkers(List<k.LatLng> geometry) async {
    final map = _map;
    if (map == null) return;
    // Same hazard as the route lines: a style reload takes the circles with it
    // and leaves these references pointing at nothing.
    for (final marker in _markers) {
      try {
        await map.removeCircle(marker);
      } catch (_) {}
    }
    _markers.clear();
    if (geometry.isEmpty) return;

    for (final stop in _stopPoints) {
      _markers.add(
        await map.addCircle(
          CircleOptions(
            geometry: LatLng(stop.at.lat, stop.at.lng),
            circleRadius: 9,
            circleColor: '#f59e0b',
            circleStrokeWidth: 3,
            circleStrokeColor: '#ffffff',
          ),
        ),
      );
    }

    final end = geometry.last;
    _markers.add(
      await map.addCircle(
        CircleOptions(
          geometry: LatLng(end.lat, end.lng),
          circleRadius: 12,
          circleColor: '#ffffff',
          circleStrokeWidth: 3,
          circleStrokeColor: '#111827',
        ),
      ),
    );
    _markers.add(
      await map.addCircle(
        CircleOptions(
          geometry: LatLng(end.lat, end.lng),
          circleRadius: 6,
          circleColor: '#dc2626',
        ),
      ),
    );
  }

  Future<void> _drawRoute(k.Plan plan, {bool frame = true}) async {
    final map = _map;
    final best = plan.best;
    if (map == null || best == null) return;

    // Removing an annotation the map no longer knows about.
    //
    // The style is reloaded whenever it changes, and it changes on its own at
    // eight in the evening — mid-drive, without anyone asking. A reload
    // discards the annotation managers, so every Line held here becomes a
    // reference to something gone. An unguarded removeLine would throw, abort
    // this function before it draws, and leave the driver looking at a map
    // with no route on it at exactly the hour it gets dark.
    Future<void> forget(Line line) async {
      try {
        await map.removeLine(line);
      } catch (_) {}
    }

    for (final line in _altLines) {
      await forget(line);
    }
    _altLines.clear();
    _altRouteIndex.clear();
    if (_routeLine != null) await forget(_routeLine!);
    // A new route makes the old progress meaningless; leaving it behind
    // greys out part of a line it no longer belongs to.
    if (_passedLine != null) {
      await forget(_passedLine!);
      _passedLine = null;
      _passedDrawnAt = null;
    }

    // Alternatives first, so the chosen route draws on top of them. Grey and
    // thinner: visible as a choice without competing with the line being
    // followed.
    if (!_following) {
      for (final other in plan.routes.skip(1).take(2)) {
        _altLines.add(
          await map.addLine(
            LineOptions(
              geometry: [
                for (final p in other.candidate.geometry) LatLng(p.lat, p.lng),
              ],
              lineColor: '#94a3b8',
              lineWidth: 4,
              lineOpacity: 0.7,
              lineJoin: 'round',
            ),
          ),
        );
      }
    }

    // A dark casing under the route, then the route on top — the depth that
    // makes the line read as one thing over the map rather than paint on it,
    // and the thick vivid look a modern nav app has. Tracked in _altLines so it is cleared
    // with everything else on the next draw.
    final line = [
      for (final p in best.candidate.geometry) LatLng(p.lat, p.lng),
    ];
    _altLines.add(
      await map.addLine(
        LineOptions(
          geometry: line,
          lineColor: '#2a1466',
          lineWidth: 13,
          lineOpacity: 0.95,
          lineJoin: 'round',
        ),
      ),
    );
    _routeLine = await map.addLine(
      LineOptions(
        geometry: line,
        // a modern nav app’s indigo rather than a flat blue — it pops off both the light
        // and the dark map.
        lineColor: '#5b34e8',
        lineWidth: 8,
        lineOpacity: 1.0,
        // Round joins soften every corner so the line reads as a smooth ribbon
        // rather than a chain of straight segments.
        lineJoin: 'round',
      ),
    );

    // Incidents drawn over the route, red where it is blocked and orange where
    // it is merely slow. The incidents are already located on this geometry;
    // a uniformly blue line hides what we know.
    for (final incident in best.candidate.incidents) {
      final from = incident.fromIndex.clamp(
        0,
        best.candidate.geometry.length - 1,
      );
      final to = incident.toIndex.clamp(
        from,
        best.candidate.geometry.length - 1,
      );
      if (to - from < 1) continue;
      _altLines.add(
        await map.addLine(
          LineOptions(
            geometry: [
              for (final p in best.candidate.geometry.sublist(from, to + 1))
                LatLng(p.lat, p.lng),
            ],
            lineColor: incident.isBlocking ? '#dc2626' : '#f59e0b',
            lineWidth: 8,
            lineOpacity: 0.95,
            lineJoin: 'round',
          ),
        ),
      );
    }

    await _drawMarkers(best.candidate.geometry);

    final pts = best.candidate.geometry;
    if (pts.isNotEmpty && frame && !_following) {
      var minLat = pts.first.lat, maxLat = pts.first.lat;
      var minLng = pts.first.lng, maxLng = pts.first.lng;
      for (final p in pts) {
        minLat = p.lat < minLat ? p.lat : minLat;
        maxLat = p.lat > maxLat ? p.lat : maxLat;
        minLng = p.lng < minLng ? p.lng : minLng;
        maxLng = p.lng > maxLng ? p.lng : maxLng;
      }
      _selfMovingCamera = true;
      await map.animateCamera(
        CameraUpdate.newLatLngBounds(
          LatLngBounds(
            southwest: LatLng(minLat, minLng),
            northeast: LatLng(maxLat, maxLng),
          ),
          left: 40,
          right: 40,
          top: 120,
          bottom: 260,
        ),
      );
    }
  }

  /// Begin turn-by-turn on the chosen route.
  ///
  /// Announcements come from the engine rather than the widget: it owns what
  /// has already been said, so a rebuild cannot repeat an instruction.
  void _startGuidance(k.Plan plan) {
    final best = plan.best;
    if (best == null || best.candidate.maneuvers.isEmpty) {
      setState(() => _status = '$_status · pas d\'instructions disponibles');
      return;
    }
    // Any new route invalidates the incident keys, which are indices into the
    // geometry being replaced. Cleared here because every path that starts
    // guidance passes through — departure, and adding a stop mid-drive — and
    // the reroute path, which does not, clears them itself.
    _promptedIncidents.clear();

    // Stamp the departure once and keep it across reroutes: the arrival recap
    // is about the whole trip, not the last recomputed leg.
    _tripStartedAt ??= DateTime.now();
    _tripPlannedMetres ??= best.candidate.distanceMetres;

    // Hand the GPS over: two subscriptions on the same stream would double
    // the fix rate for nothing.
    _freeDrive?.cancel();
    _freeDrive = null;

    // Written down before the first fix, because the kill that loses a trip
    // is the one you did not see coming.
    final intent = _intent;
    final destination = _destination;
    if (intent != null && destination != null) {
      unawaited(
        _tripMemory?.remember(
              intent: intent,
              destination: destination,
              label: _destinationLabel ?? 'Destination',
              at: DateTime.now(),
            ) ??
            Future<void>.value(),
      );
    }

    // The head unit gets the line and the headline before the first fix, so
    // the car is not showing a placeholder while the phone already knows.
    unawaited(CarLink.route(best.candidate.geometry));
    unawaited(
      CarLink.trip(
        summary: _destinationLabel ?? 'Navigation',
        detail: k.formatDistance(
          best.candidate.distanceMetres,
          metric: _settings.metric,
        ),
      ),
    );

    _positions?.cancel();
    final engine0 = k.GuidanceEngine(
      geometry: best.candidate.geometry,
      maneuvers: best.candidate.maneuvers,
    );
    _guidance = engine0;
    _eta = k.EtaEstimator(
      routeDuration: best.candidate.duration,
      routeMetres: best.candidate.distanceMetres,
    );

    setState(() => _following = true);
    // A phone that sleeps mid-route is useless on a mount, and the driver
    // finds out at the junction.
    unawaited(Voice.keepScreenAwake(true));

    // Silence from the GPS is indistinguishable from a crashed app unless it
    // is named. In a tunnel the screen simply stops changing.
    _lastFix = DateTime.now();
    _fixWatchdog?.cancel();
    _fixWatchdog = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted) return;
      setState(() {});
    });

    // The route was computed once, at departure. Traffic does not hold still:
    // without this the app will keep a driver in a jam that formed ahead, and
    // the ETA drifts from reality with no way to notice.
    _trafficRefresh?.cancel();
    _rainAnnouncedKey = null;
    _trafficRefresh = Timer.periodic(const Duration(minutes: 4), (_) {
      unawaited(_checkForBetterRoute());
      unawaited(_checkRainAhead());
    });

    // Show guidance at once rather than after the first position event.
    //
    // The position stream filters at five metres, so a stationary car emits
    // nothing: the maneuver card, the ETA and the voice all stayed absent
    // until the driver had physically pulled away, which reads as "the
    // guidance is gone". The camera had the same fault and was fixed; the
    // state itself had not.
    final here = _position;
    if (here != null) {
      final state = engine0.update(here);
      setState(() {
        _guided = state;
        _limitKmh = best.candidate.speedLimits.limitAt(state.geometryIndex);
        _lanes = best.candidate.laneSections.approaching(state.geometryIndex);
        _arrival = _eta?.update(
          travelledMetres: state.travelledMetres,
          now: DateTime.now(),
        );
      });
      final first = engine0.announcementFor(
        state,
        speedMetresPerSecond: _speed,
      );
      if (first != null) unawaited(_voice.say(first.text));
    }

    if (here != null) {
      // moveCamera, not animateCamera: an instant placement cannot be
      // superseded by another camera call arriving in the same frame.
      _selfMovingCamera = true;
      unawaited(
        _map?.moveCamera(
              CameraUpdate.newCameraPosition(
                _driveCamera(here.lat, here.lng),
              ),
            ) ??
            Future<void>.value(),
      );
    }

    _positions = _session
        .positions(
          notificationText: _destinationLabel == null
              ? 'Navigation en cours'
              : 'Vers ${_destinationLabel!}',
        )
        .listen((sample) {
          // Only when MapLibre's own location feed is not already driving —
          // in the foreground it is, and it is the one that actually works on
          // devices where geolocator's stream stays silent. This branch is the
          // background/screen-off path, where MapLibre stops rendering and the
          // foreground-service stream is all that is left.
          final ml = _lastMapLibreFix;
          if (ml != null &&
              DateTime.now().difference(ml) < const Duration(seconds: 3)) {
            return;
          }
          unawaited(_onFix(sample.$1, sample.$2));
        }, onError: _onPositionStreamError);
  }

  /// Handle one position fix, whatever its source.
  ///
  /// Extracted because there are two: MapLibre's location callback, which fires
  /// in the foreground and is the reliable one, and geolocator's
  /// foreground-service stream, which carries the drive when the screen is off.
  /// Either calls this; the guidance loop does not care which.
  Future<void> _onFix(k.LatLng position, double speed) async {
    final engine = _guidance;
    if (engine == null) return;
    if (speed >= 0) {
      _speed = speed;
      _speedKnown = true;
    }
    // A fix arriving after a long silence is the signal coming back.
    final prevFix = _lastFix;
    final recovering =
        prevFix != null &&
        DateTime.now().difference(prevFix) > const Duration(seconds: 12);
    _lastFix = DateTime.now();

    final state = engine.update(position);

    // Started blind, now looking. If the trip was planned from a stale or
    // drifted fix while the signal was out, the first real position lands well
    // off the planned line — recompute at once rather than waiting out the
    // off-route streak.
    if (recovering &&
        !_busy &&
        _preview == null &&
        _destination != null &&
        state.offRouteMetres > 60) {
      await _reroute(position);
      return;
    }
    // Heading from movement: a phone on a mount reports its own orientation,
    // not the car's, so the direction of travel is the honest source.
    if (_position != null) {
      final b = _bearingBetween(_position!, position);
      if (b != null) _bearing = b;
    }
    final candidate = _plan?.best?.candidate;
    setState(() {
      _guided = state;
      _position = position;
      _limitKmh = candidate?.speedLimits.limitAt(state.geometryIndex);
      _lanes = candidate?.laneSections.approaching(state.geometryIndex);
      _arrival = _eta?.update(
        travelledMetres: state.travelledMetres,
        now: DateTime.now(),
      );
    });
    await _followCamera(state);
    await _dimTravelled(state);
    unawaited(_updateChevron(state.snapped, _bearing));
    _pushToCar(state);
    _pushToNotification(state);
    _checkOverspeed();

    final decision = _reroutes.evaluate(
      isOffRoute: state.isOffRoute,
      now: DateTime.now(),
    );

    switch (decision) {
      case k.RerouteDecision.go:
        await _reroute(position);
        return;
      case k.RerouteDecision.givenUp:
        if (!_saidGivenUp) {
          _saidGivenUp = true;
          await _voice.say(k.RerouteAnnouncements.givenUp);
          setState(() => _status = 'Recalcul abandonné');
        }
        return;
      case k.RerouteDecision.waiting:
        setState(() => _status = 'Hors itinéraire');
        return;
      case k.RerouteDecision.notNeeded:
        break;
    }

    // Arrival: within 40 m of the end, or the route says there is nothing
    // left. Distance alone is unreliable when the destination sits back from
    // the road, so either signal is enough.
    if (!_arrived &&
        (state.remainingMetres < 40 ||
            state.nextManeuver?.kind == k.ManeuverKind.arrive &&
                state.distanceToManeuver < 40)) {
      _arrived = true;
      // Freeze the real driving time now, before the recap can keep counting.
      final startedAt = _tripStartedAt;
      _tripElapsed = startedAt == null
          ? null
          : DateTime.now().difference(startedAt);
      unawaited(_tripMemory?.forget() ?? Future<void>.value());
      final where = _destinationLabel;
      await _voice.say(
        where == null ? 'Vous êtes arrivé.' : 'Vous êtes arrivé à $where.',
      );
      if (mounted) setState(() {});
      unawaited(Voice.keepScreenAwake(false));
      _lastNotice = null;
      unawaited(Voice.clearGuidanceNotice());
      unawaited(CarLink.clear());
      unawaited(
        CarLink.trip(summary: where == null ? 'Arrivé' : 'Arrivé à $where'),
      );
      return;
    }

    final announcement = engine.announcementFor(
      state,
      speedMetresPerSecond: _speed,
    );
    if (announcement != null) {
      if (announcement.stage == k.AnnouncementStage.immediate) {
        unawaited(HapticFeedback.mediumImpact());
      }
      await _voice.say(announcement.text);
    }
  }

  /// The location stream died — a permission revoked mid-drive, a
  /// foreground-service refusal, a provider error. Silently it looks exactly
  /// like the bug that froze the map: no fixes, stuck speed, false "GPS perdu".
  /// So it is named, and one restart is attempted, because the stream not
  /// coming back is the difference between a hiccup and a dead trip.
  void _onPositionStreamError(Object error, StackTrace _) {
    if (!mounted || _guidance == null) return;
    setState(() => _status = 'Signal GPS interrompu, reprise…');
    _positions?.cancel();
    _positions = null;
    Timer(const Duration(seconds: 2), () {
      final plan = _plan;
      if (mounted && _guidance != null && _positions == null && plan != null) {
        _startGuidance(plan);
      }
    });
  }

  /// Recalculate from where the vehicle actually is.
  ///
  /// Speaking first is deliberate. The silence between leaving the route and a
  /// new instruction is exactly where a driver decides the app has crashed, and
  /// it costs nothing to fill.
  Future<void> _reroute(k.LatLng from) async {
    final intent = _intent;
    final destination = _destination;
    if (intent == null || destination == null) return;

    _reroutes.start(DateTime.now());
    setState(() => _status = 'Recalcul…');
    await _voice.say(k.RerouteAnnouncements.started);

    try {
      // Recalculation keeps the stops too: a reroute that quietly drops the
      // café the driver asked for is a reroute that changed the trip. And it
      // passes the heading, so the new route snaps to the road the car is on
      // rather than a parallel one — the "Chemin des Combes not Chemin des
      // Maures" fix, which is exactly what a reroute mid-drive can honour.
      final trip = await _session.composeTrip(
        intent: intent,
        origin: from,
        destination: destination,
        heading: _headingHint(),
      );
      final plan = trip.plan;
      final best = plan.best;
      if (best == null || best.candidate.maneuvers.isEmpty) {
        await _voice.say(k.RerouteAnnouncements.failed);
        _reroutes.finish();
        return;
      }

      setState(() {
        _plan = plan;
        _status = 'Nouvel itinéraire';
        // Recomposing can pick different stops — a closer café now that we
        // are somewhere else — and the markers were still drawn at the ones
        // chosen before the driver left the route.
        _stopPoints = [
          for (final stop in trip.stops)
            if (stop.chosen != null)
              (name: stop.chosen!.name, at: stop.chosen!.position),
        ];
        // Belongs to the road we are no longer on. It comes back on the next
        // traffic refresh, measured against the road we are.
        _trafficDelay = null;
      });
      await _drawRoute(plan);

      // A fresh engine: the previous one's "already said" set belongs to a
      // route that no longer exists.
      _guidance = k.GuidanceEngine(
        geometry: best.candidate.geometry,
        maneuvers: best.candidate.maneuvers,
      );
      // The old estimator's speed history belongs to a route that no longer
      // exists, and its distances would be measured against the wrong total.
      _eta = k.EtaEstimator(
        routeDuration: best.candidate.duration,
        routeMetres: best.candidate.distanceMetres,
      );
      // The head unit is drawing the polyline it was given at departure, and
      // a reroute never reached it: the car would have shown the abandoned
      // route for the rest of the trip while the phone showed the real one.
      unawaited(CarLink.route(best.candidate.geometry));

      // Incident keys are positions on a geometry that no longer exists, so
      // they would either suppress a genuine incident on the new route or
      // fail to suppress the one we just drove around.
      _promptedIncidents.clear();

      // And the question itself, if one is still on screen. Its choices were
      // computed against the route that has just been replaced — "Contourner"
      // would apply a bypass built from geometry that no longer exists. A
      // driver who drifts off-route while deciding must not be able to answer
      // a question about a road they have already left.
      _promptTimeout?.cancel();
      unawaited(CarLink.clearQuestion());
      if (_prompt != null) setState(() => _prompt = null);
      _bypass = null;

      _reroutes.accepted(DateTime.now());
      await _voice.say(
        k.RerouteAnnouncements.succeeded(best.candidate.duration),
      );
    } catch (e) {
      await _voice.say(k.RerouteAnnouncements.failed);
      setState(() => _status = 'Recalcul impossible. ${_friendlyError(e)}');
      _reroutes.finish();
    }
  }

  /// Keep the vehicle on screen, facing where it is going.
  ///
  /// Snapped position rather than raw: a route line that stays under the
  /// vehicle marker reads as confident, and GPS jitter under a bridge does not
  /// throw the camera around.
  Future<void> _followCamera(k.GuidanceState state) async {
    final map = _map;
    if (map == null || !_following || !_cameraLocked) return;
    _selfMovingCamera = true;
    // How far to the next turn, but only for a turn worth zooming for — not
    // "arrive" or a distant "depart", which should not pull the camera in.
    final next = state.nextManeuver;
    final turnIn =
        next != null &&
            next.kind != k.ManeuverKind.arrive &&
            next.kind != k.ManeuverKind.depart
        ? state.distanceToManeuver
        : null;
    await map.animateCamera(
      CameraUpdate.newCameraPosition(
        _driveCamera(state.snapped.lat, state.snapped.lng, turnIn: turnIn),
      ),
      duration: const Duration(milliseconds: 900),
    );
  }

  /// The navigation camera, framed like a modern nav app: tilted well over, turned to the
  /// heading, zoomed to speed, and aimed a little ahead of the car so the puck
  /// drops into the lower third and the road the driver is about to take fills
  /// the screen. North-up mode overrides all of it — flat, unrotated, car
  /// centred — for the driver who wants a plan view.
  CameraPosition _driveCamera(double lat, double lng, {double? turnIn}) {
    // Approaching a turn, a modern nav app pulls in close so the junction fills the screen,
    // then opens back out once it is taken. A turn within ~220 m overrides the
    // speed-based zoom with a tight one that tightens further the nearer it is.
    final approaching = turnIn != null && turnIn < 220;
    // Zoom follows speed: at motorway pace the useful horizon is far ahead, in
    // town it is the next junction. A fixed zoom is wrong at one end or the
    // other. Tighter than before across the board — a modern nav app sits closer in.
    final zoom = approaching
        ? (turnIn < 90 ? 18.0 : 17.5)
        : _speed > 25
        ? 15.0
        : _speed > 12
        ? 16.0
        : 17.0;
    if (_northUp) {
      return CameraPosition(
        target: LatLng(lat, lng),
        zoom: zoom,
        tilt: 0,
        bearing: 0,
      );
    }
    // Push the camera target forward along the heading so the marker is not
    // centred but low, leaving the screen ahead for the road. Further out the
    // faster we go, matching the longer horizon a higher speed needs — but on
    // approach to a turn, pull the aim back so the junction itself, not the
    // road past it, sits in the middle of the screen.
    final ahead = approaching
        ? (turnIn * 0.5).clamp(40.0, 130.0)
        : _speed > 25
        ? 340.0
        : _speed > 12
        ? 180.0
        : 90.0;
    final target = _forward(lat, lng, _bearing, ahead);
    return CameraPosition(
      target: target,
      zoom: zoom,
      // A steeper tilt than before: 60° is the near-horizon 3D view a modern nav app uses,
      // where the road stands up off the screen rather than lying flat on it.
      tilt: 60,
      bearing: _bearing,
    );
  }

  /// A point [metres] ahead of (lat,lng) on the given [bearing] — great-circle,
  /// so it holds at any latitude. Used to aim the camera down the road.
  static LatLng _forward(double lat, double lng, double bearing, double metres) {
    const r = 6371000.0;
    final br = bearing * math.pi / 180;
    final dr = metres / r;
    final lat1 = lat * math.pi / 180, lng1 = lng * math.pi / 180;
    final lat2 = math.asin(
      math.sin(lat1) * math.cos(dr) +
          math.cos(lat1) * math.sin(dr) * math.cos(br),
    );
    final lng2 =
        lng1 +
        math.atan2(
          math.sin(br) * math.sin(dr) * math.cos(lat1),
          math.cos(dr) - math.sin(lat1) * math.sin(lat2),
        );
    return LatLng(lat2 * 180 / math.pi, lng2 * 180 / math.pi);
  }

  /// Walking distance, spelled out.
  ///
  /// Not [k.formatDistance]: that one answers "when do I turn" and reads
  /// anything under 25 m as « maintenant », which is right on a manoeuvre card
  /// and nonsense next to a car park twenty metres away.
  String _walk(double metres) {
    if (!_settings.metric) {
      final yards = metres * 1.09361;
      return yards < 1760
          ? '${yards.round()} yd'
          : '${(metres / 1609.344).toStringAsFixed(1).replaceAll('.', ',')} mi';
    }
    if (metres < 1000) return '${metres.round()} m';
    return '${(metres / 1000).toStringAsFixed(1).replaceAll('.', ',')} km';
  }

  /// Straight-line metres. Walking distance, not driving: the driver has
  /// parked, and the road network no longer decides how far away anything is.
  static double _metresTo(k.LatLng a, k.LatLng b) {
    const earth = 6371000.0;
    final dLat = (b.lat - a.lat) * math.pi / 180;
    final dLng = (b.lng - a.lng) * math.pi / 180;
    final lat1 = a.lat * math.pi / 180, lat2 = b.lat * math.pi / 180;
    final h =
        math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) *
            math.cos(lat2) *
            math.sin(dLng / 2) *
            math.sin(dLng / 2);
    return 2 * earth * math.asin(math.min(1, math.sqrt(h)));
  }

  static double? _bearingBetween(k.LatLng a, k.LatLng b) {
    final dLat = b.lat - a.lat, dLng = b.lng - a.lng;
    // Below a few metres the direction is noise, not movement.
    if (dLat.abs() < 1e-6 && dLng.abs() < 1e-6) return null;
    final y = dLng * math.cos(a.lat * math.pi / 180);
    return (math.atan2(y, dLat) * 180 / math.pi + 360) % 360;
  }

  /// Act on the answer.
  ///
  /// Acknowledging out loud comes first, before any work: it is what stops the
  /// driver wondering whether they were heard while a route recomputes.
  Future<void> _choose(k.DriverChoice choice) async {
    // An answered question must not be dismissed a second time by its own
    // timer, which would fire mid-reroute.
    _promptTimeout?.cancel();
    unawaited(CarLink.clearQuestion());
    setState(() => _prompt = null);
    await _voice.say('${choice.button}.');

    switch (choice.option) {
      case k.KeepRoute():
        // Nothing to do: the route already on screen is the one with the
        // incident on it. Saying so closes the exchange.
        setState(() => _status = 'On continue');

      case k.FullDetour(:final route):
        // The alternative was already computed as a plan candidate, so this
        // costs no request — just a switch.
        final plan = _plan;
        if (plan == null) return;
        final index = plan.routes.indexWhere(
          (r) => identical(r.candidate, route),
        );
        if (index < 0) return;
        // Core's copy, so this stops being a list of fields to keep in step.
        final swapped = plan.promoting(index);
        setState(() {
          _plan = swapped;
          _status = 'Grand détour';
        });
        await _drawRoute(swapped);
        _startGuidance(swapped);

      case k.LocalBypass(:final bypass, :final rejoinIndex):
        // Splice: the detour leg, then the original route from the rejoin
        // point onwards. Re-routing end to end would discard a road the driver
        // has already accepted.
        final plan = _plan;
        final current = plan?.best?.candidate;
        if (plan == null || current == null) return;

        final spliced = k.RouteCandidate(
          distanceMetres:
              bypass.distanceMetres +
              (current.distanceMetres *
                  (1 - rejoinIndex / current.geometry.length)),
          duration: bypass.duration,
          geometry: [...bypass.geometry, ...current.geometry.skip(rejoinIndex)],
          // Maneuvers belong to the original geometry and no longer line up
          // with the spliced one; guidance restarts from the bypass instead of
          // announcing turns at the wrong distances.
          maneuvers: const [],
          label: 'contournement',
        );

        final rerouted = k.Plan(
          routes: [
            k.ScoredRoute(candidate: spliced, total: 1, breakdown: const {}),
          ],
          provider: plan.provider,
        );
        setState(() {
          _plan = rerouted;
          _status = 'Contournement';
        });
        await _drawRoute(rerouted);
        // No maneuvers on a spliced route, so recompute properly from here.
        // The splice keeps only geometry and distance on purpose — every
        // other field belongs to the road it replaced — and it lives for the
        // one second until this returns.
        //
        // Without a position there is no recomputation, and the driver would
        // be left on a route with no instructions at all, silently, for the
        // rest of the trip. Say it instead.
        final position = _position;
        if (position == null) {
          setState(
            () => _status =
                'Contournement affiché, position inconnue — '
                'guidage indisponible.',
          );
          return;
        }
        await _reroute(position);
    }
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.of(context).size;
    // The system nav bar the ETA panel sits above: it lives inside a SafeArea,
    // so it floats `bottomInset` higher than the screen edge, while the speed
    // badge and street pill are Positioned from the true bottom. Without adding
    // it back the two-row panel swallowed both — the speedometer showed only
    // its top edge (user screenshot).
    final bottomInset = MediaQuery.of(context).padding.bottom;
    // Landscape puts the whole panel column down the left-hand 300 logical
    // pixels, so every overlay laid out from the left edge was sitting
    // underneath it, and the button stack — measured up from the bottom on a
    // display barely 360 tall — climbed off the top of the screen.
    if (_status != _bannerText) {
      _bannerText = _status;
      _bannerAt = DateTime.now();
    }
    // Eight seconds: long enough to read at a glance, short enough that it is
    // gone before the next junction. Rebuilds arrive with every GPS fix, so it
    // clears itself without a timer.
    final banner =
        _status.isNotEmpty &&
        _guided != null &&
        DateTime.now().difference(_bannerAt) < const Duration(seconds: 8);

    final wide = screen.width > screen.height;
    final overlayLeft = wide ? 316.0 : 16.0;
    final stackBase = wide ? 16.0 : 190.0;
    final stackStep = wide ? 64.0 : 70.0;
    return Scaffold(
      body: Stack(
        children: [
          MapLibreMap(
            // OpenFreeMap Liberty: real streets, vector, free and keyless.
            // The MapLibre demo style shipped in the first build is a political
            // world map with no roads on it at all — unusable for navigation.
            // Night is decided by the clock, not by the system theme: a phone
            // left on light mode is blinding on a dark road, which is exactly
            // when a navigation app is most used.
            // Positron, not Liberty. Liberty is a general-purpose style: it
            // extrudes buildings, draws footpaths, and labels shops — a map
            // for looking things up, which at the wheel is clutter competing
            // with the one line that matters. Positron mutes the land and
            // leaves the roads.
            // TomTom base tiles when the driver picks them (and a key exists),
            // so the map lines up with the TomTom route; OpenStreetMap
            // otherwise. Both honour the day/night choice.
            styleString:
                (_settings.basemap == 'tomtom'
                    ? _session.tomtomStyle(night: _isNight)
                    : null) ??
                (_isNight
                    ? 'https://tiles.openfreemap.org/styles/dark'
                    : 'https://tiles.openfreemap.org/styles/positron'),
            initialCameraPosition: CameraPosition(
              target: _position == null
                  ? const LatLng(43.2951, 5.3745)
                  : LatLng(_position!.lat, _position!.lng),
              zoom: 12,
            ),
            myLocationEnabled: true,
            // A dot says where you are; an arrow says which way you face,
            // which is the half a driver uses to match the map to the road.
            myLocationRenderMode: MyLocationRenderMode.gps,
            // The rotating compass shows which way is north once the map turns
            // off north-up. It sits top-right by default with a near-zero
            // margin, so the maneuver card — full width across the top —
            // covered it completely. Push it down (margins are logical pixels)
            // so it clears the card and lands in the free strip beneath it.
            // Moved to the top-left: the speed badge now owns the top-right.
            compassViewPosition: CompassViewPosition.topLeft,
            compassViewMargins: const math.Point(12, 165),
            // The source that visibly works: the same feed that moves the puck
            // drives the guidance. On the device where geolocator's stream
            // stayed silent, the arrow advanced down the route while the
            // maneuver card, the speed and the camera all sat frozen at the
            // start — because nothing was reaching the engine. This reaches it.
            onUserLocationUpdated: (loc) {
              _lastMapLibreFix = DateTime.now();
              // MapLibre's LatLng is a different type from the core's; the
              // guidance engine and everything downstream speak the core's.
              final where = k.LatLng(
                loc.position.latitude,
                loc.position.longitude,
              );
              final speed = loc.speed ?? -1;
              if (_guidance != null) {
                unawaited(_onFix(where, speed));
              } else if (mounted) {
                setState(() {
                  _position = where;
                  if (speed >= 0) {
                    _speed = speed;
                    _speedKnown = true;
                  }
                });
              }
            },
            onMapCreated: (c) {
              _map = c;
              c.onLineTapped.add((line) {
                final index = _altRouteIndex[line];
                // Only while choosing. Touching the route mid-drive must not
                // silently swap the one being followed.
                if (index != null && _preview != null) {
                  _choosePreviewRoute(index);
                }
              });
            },
            // A driver who pans the map wants to look ahead. Snapping them
            // back at the next fix makes the map unusable outside following
            // mode, so following yields and offers a way back instead.
            onCameraIdle: () {
              if (_selfMovingCamera) {
                _selfMovingCamera = false;
                return;
              }
              if (_following && _cameraLocked) {
                setState(() => _cameraLocked = false);
              }
            },
            onStyleLoadedCallback: () {
              // OpenFreeMap's dark style paints roads a near-black grey on
              // near-black land — legible on a desk, invisible in a car. a modern nav app’s
              // night map keeps the dark ground but lifts the roads well clear
              // of it. We repaint the road lines once the style is up rather
              // than shipping a whole custom style. No-op by day.
              unawaited(_brightenNightRoads());
              // A style reload drops images/symbols and re-adds the puck: forget
              // the chevron, re-register its icon, and let the next fix re-draw
              // it (and only then re-hide the puck).
              _chevron = null;
              _puckHidden = false;
              _chevronReady = false;
              unawaited(_registerChevronImage());
              if (_plan != null) _drawRoute(_plan!);
            },
          ),
          // Speed and posted limit, bottom-left, out of the way of the route.
          // Shown without a trip too: a car spends most of its life not being
          // navigated, and the speed is worth something in that state.
          if (_guided != null || _speedKnown)
            Positioned(
              right: 16,
              // Top-right. In guidance, below the manoeuvre card (full-width at
              // the top); in free drive, just under the status bar. Landscape
              // puts the card in the left panel, so the top-right map area is
              // already clear.
              top: wide
                  ? 12
                  : MediaQuery.of(context).padding.top +
                        (_guided != null ? 156 : 12),
              child: _speedBadge(),
            ),
          // Not while the signal is lost: the position is stale, so the street
          // it maps to is a guess, and naming the wrong road — "Chemin des
          // Maures" while the car is on Chemin des Combes — is worse than
          // naming none.
          if (_guided?.currentStreet != null && !_gpsLost)
            Positioned(
              left: overlayLeft,
              right: 16,
              // Low and centred, near the puck, the way a modern nav app pins the road you
              // are on — an indigo pill matching the route rather than a grey
              // one, so it reads as part of the line under the car. Stacked
              // clear above the speed badge so the two never collide over the
              // panel's left-hand hero number.
              bottom: wide ? 84 : bottomInset + 268,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF5b34e8),
                    borderRadius: BorderRadius.circular(20),
                    boxShadow: const [
                      BoxShadow(color: Colors.black45, blurRadius: 8),
                    ],
                  ),
                  // Where you are, as opposed to where you are going. It is
                  // what lets a driver place themselves without reading a map.
                  child: Text(
                    _guided!.currentStreet!,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
          if (banner)
            Positioned(
              left: overlayLeft,
              right: 16,
              // Under the manoeuvre card, which keeps its place: the
              // instruction outranks the message about why something else
              // failed.
              top: MediaQuery.of(context).padding.top + 108,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xF2B45309),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  _status,
                  style: const TextStyle(color: Colors.white, fontSize: 15),
                ),
              ),
            ),
          // The faster-route offer, nav-app-style: a tappable banner, not a modal.
          // Below the manoeuvre card, and below the status banner when both are
          // up, so neither hides the instruction.
          if (_fasterOffer != null && _guided != null)
            Positioned(
              left: overlayLeft,
              right: 16,
              top: MediaQuery.of(context).padding.top + (banner ? 156 : 108),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: _busy ? null : _acceptFasterRoute,
                  borderRadius: BorderRadius.circular(14),
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
                    decoration: BoxDecoration(
                      color: const Color(0xF2166534),
                      borderRadius: BorderRadius.circular(14),
                      boxShadow: const [
                        BoxShadow(color: Colors.black54, blurRadius: 12),
                      ],
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.alt_route, color: Colors.white),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                'Itinéraire plus rapide · '
                                '−${_fasterOffer!.saved.inMinutes} min',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 2),
                              const Text(
                                'Appuyer pour changer',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, color: Colors.white70),
                          tooltip: 'Garder mon itinéraire',
                          onPressed: _dismissFasterRoute,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (_gpsLost)
            Positioned(
              left: 0,
              right: 0,
              // Under the notch and the clock without this: the banner was
              // drawn at the top of the window, not the top of the screen.
              top: MediaQuery.of(context).padding.top + 8,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.red.shade900,
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.gps_off, color: Colors.white, size: 18),
                      SizedBox(width: 8),
                      Text(
                        'Signal GPS perdu',
                        style: TextStyle(color: Colors.white, fontSize: 15),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          // Whole-route view, and back. Panning shows the next few hundred
          // metres; this answers "how much is left and where does it go".
          if (_guided != null)
            Positioned(
              right: 16,
              bottom: stackBase + stackStep,
              child: FloatingActionButton.small(
                heroTag: 'overview',
                shape: const CircleBorder(),
                backgroundColor: const Color(0xF2111827),
                onPressed: () {
                  setState(() => _cameraLocked = false);
                  final plan = _plan;
                  if (plan != null) _drawRoute(plan, frame: true);
                },
                child: const Icon(Icons.zoom_out_map, color: Colors.white),
              ),
            ),
          if (_guided != null)
            Positioned(
              right: 16,
              bottom: stackBase + stackStep * 2,
              child: FloatingActionButton.small(
                heroTag: 'northup',
                shape: const CircleBorder(),
                backgroundColor: const Color(0xF2111827),
                onPressed: () {
                  // Recentres as well as rotates: a compass button that leaves
                  // the map where the driver panned it looks broken.
                  setState(() {
                    _northUp = !_northUp;
                    _cameraLocked = true;
                  });
                  final g = _guided;
                  if (g != null) _followCamera(g);
                },
                child: Icon(
                  _northUp ? Icons.explore : Icons.navigation,
                  color: _northUp ? Colors.white : const Color(0xFF60A5FA),
                ),
              ),
            ),
          if (_guided != null && !_cameraLocked)
            Positioned(
              right: 16,
              bottom: stackBase,
              child: FloatingActionButton(
                heroTag: 'recentre',
                shape: const CircleBorder(),
                backgroundColor: const Color(0xFF2563EB),
                onPressed: () {
                  setState(() => _cameraLocked = true);
                  final g = _guided;
                  if (g != null) _followCamera(g);
                },
                child: const Icon(Icons.my_location, color: Colors.white),
              ),
            ),
          SafeArea(
            child:
                MediaQuery.of(context).size.width >
                    MediaQuery.of(context).size.height
                ? _landscape()
                : _portrait(),
          ),
          // Listening overlay: a full-screen scrim with a spinning mic, so it
          // is unmistakable that the app is waiting for the driver to speak.
          if (_listening)
            Positioned.fill(
              child: Container(
                color: Colors.black.withValues(alpha: 0.6),
                alignment: Alignment.center,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Stack(
                      alignment: Alignment.center,
                      children: [
                        const SizedBox(
                          width: 116,
                          height: 116,
                          child: CircularProgressIndicator(
                            strokeWidth: 3,
                            valueColor: AlwaysStoppedAnimation(Colors.white24),
                          ),
                        ),
                        Container(
                          width: 96,
                          height: 96,
                          decoration: const BoxDecoration(
                            color: Color(0xFF2563EB),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.mic,
                            color: Colors.white,
                            size: 48,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 22),
                    const Text(
                      'Je vous écoute…',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Parlez maintenant',
                      style: TextStyle(color: Colors.white70, fontSize: 15),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Portrait: instruction on top, controls at the bottom.
  Widget _portrait() => Column(
    children: [
      if (_guided != null) ...[
        _maneuverCard(_guided!),
        const SizedBox(height: 6),
        _progressBar(_guided!),
        // Lanes sit right under the instruction, the way the big nav apps show
        // them — not at the bottom, where they buried the speed and limit.
        if (_lanes != null && _prompt == null) ...[
          const SizedBox(height: 6),
          _laneStrip(_lanes!),
        ],
      ] else if (_status.isNotEmpty)
        _statusBar(),
      const Spacer(),
      _attributionLine(),
      _bottomPanel(),
    ],
  );

  /// Provider attribution, required by the tile/data licences (ODbL for OSM,
  /// TomTom's terms for its tiles). A small line above the panel, always
  /// visible, reflecting the base map in use. See [mapAttribution].
  Widget _attributionLine() => Padding(
    padding: const EdgeInsets.only(right: 12, bottom: 3, left: 12),
    child: Align(
      alignment: Alignment.centerRight,
      child: Text(
        mapAttribution(tomtomBasemap: _settings.basemap == 'tomtom'),
        style: const TextStyle(color: Colors.white54, fontSize: 10),
      ),
    ),
  );

  /// Landscape — how a phone actually sits on a windscreen mount.
  ///
  /// Stacking the portrait layout leaves the map a letterbox strip. Side by
  /// side gives the instruction a column of its own and the map the rest.
  Widget _landscape() => Row(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SizedBox(
        width: 300,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_guided != null)
                  _maneuverCard(_guided!)
                else if (_status.isNotEmpty)
                  _statusBar(),
                if (_lanes != null && _prompt == null) ...[
                  const SizedBox(height: 6),
                  _laneStrip(_lanes!),
                ],
              ],
            ),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [_attributionLine(), _bottomPanel()],
            ),
          ],
        ),
      ),
      const Spacer(),
    ],
  );

  Widget _bottomPanel() {
    if (_arrived) return _arrivalPanel();
    if (_prompt != null) return _promptPanel(_prompt!);
    if (_preview != null) {
      return _previewMode == 'list'
          ? _previewListPanel(_preview!)
          : _previewPanel(_preview!);
    }
    if (_guided != null) return _etaBar();
    return _inputBar();
  }

  /// Lift the road lines out of the near-black night ground.
  ///
  /// Runs on every style load; a no-op by day, where positron's roads already
  /// stand out. At night it walks the style's layers and repaints anything
  /// that reads as a road, tiered so a motorway is brighter than a lane — the
  /// hierarchy a modern nav app keeps. Only the colour is touched, never the width: the
  /// width carries a zoom expression that keeps roads thin far out and fat up
  /// close, and a flat override would blow that up at high zoom.
  ///
  /// Layer ids are matched by substring rather than named: OpenFreeMap may
  /// rename a layer between style versions, but "motorway" or "primary" will
  /// still be in the id, and a style that drops a name simply keeps its own
  /// colour — worse than ideal, never broken.
  Future<void> _brightenNightRoads() async {
    final map = _map;
    if (map == null || !_isNight) return;
    // Casings first, then fills, so a fill is never hidden behind a casing
    // repainted after it. Tiers from brightest (motorway) to dimmest (lane).
    const casing = '#10151f';
    const motorway = '#8FA6C9';
    const major = '#6E82A6';
    const minor = '#515d73';
    List<dynamic> ids;
    try {
      ids = await map.getLayerIds();
    } catch (_) {
      return; // style torn down mid-call; the next load will retry
    }
    for (final raw in ids) {
      final id = '$raw';
      final l = id.toLowerCase();
      // Water and boundaries also draw as lines; leave them be.
      if (!l.contains('road') &&
          !l.contains('street') &&
          !l.contains('highway') &&
          !l.contains('motorway') &&
          !l.contains('trunk') &&
          !l.contains('primary') &&
          !l.contains('secondary') &&
          !l.contains('tertiary') &&
          !l.contains('transportation') &&
          !l.contains('bridge') &&
          !l.contains('tunnel')) {
        continue;
      }
      final String color;
      if (l.contains('casing') || l.contains('outline')) {
        color = casing;
      } else if (l.contains('motorway') || l.contains('trunk')) {
        color = motorway;
      } else if (l.contains('primary') || l.contains('secondary')) {
        color = major;
      } else {
        color = minor;
      }
      try {
        await map.setLayerProperties(id, LineLayerProperties(lineColor: color));
      } catch (_) {
        // Not a line layer (e.g. a road label symbol): skip it silently.
      }
    }
  }

  /// The maneuver card: the one thing worth reading at 90 km/h.
  ///
  /// Distance first and largest, because it answers "when", which is what the
  /// driver is actually asking. The instruction reads second.
  /// A road-number shield, coloured by class the way road signs are: motorways
  /// red, European routes green, departmental roads yellow.
  Widget _roadShield(String road) {
    final u = road.toUpperCase();
    final (Color bg, Color fg) = u.startsWith('A') || u.startsWith('N')
        ? (const Color(0xFFDC2626), Colors.white)
        : u.startsWith('E')
        ? (const Color(0xFF15803D), Colors.white)
        : u.startsWith('D')
        ? (const Color(0xFFFBBF24), Colors.black)
        : (const Color(0xFF6B7280), Colors.white);
    return Container(
      margin: const EdgeInsets.only(right: 6),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        road,
        style: TextStyle(color: fg, fontSize: 14, fontWeight: FontWeight.w700),
      ),
    );
  }

  /// The full list of upcoming maneuvers, a modern nav app’s "Étapes suivantes": each with
  /// its distance, road shields and the place it heads toward.
  Future<void> _showSteps() async {
    final candidate = _plan?.best?.candidate;
    if (candidate == null || candidate.maneuvers.isEmpty) return;
    final travelled = _guided?.travelledMetres ?? 0;
    final rows = <Widget>[];
    var prev = travelled;
    for (final m in candidate.maneuvers) {
      if (m.offsetMetres < travelled - 5) continue;
      final d = m.offsetMetres - prev;
      prev = m.offsetMetres;
      rows.add(_stepRow(m, d < 0 ? 0 : d));
    }
    if (rows.isEmpty || !mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF0F172A),
      isScrollControlled: true,
      builder: (_) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.8,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 14),
                child: Text(
                  'Étapes',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Flexible(
                child: ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  children: [
                    for (final row in rows) ...[
                      row,
                      const Divider(color: Colors.white12, height: 1),
                    ],
                  ],
                ),
              ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Fermer'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _stepRow(k.Maneuver m, double distance) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
    child: Row(
      children: [
        ManeuverArrow(kind: m.kind, size: 26),
        const SizedBox(width: 12),
        SizedBox(
          width: 88,
          child: Text(
            k.formatDistance(distance, metric: _settings.metric),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 17,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        for (final r in m.roadNumbers.take(2)) _roadShield(r),
        Expanded(
          child: Text(
            m.signpost ?? m.street ?? m.message ?? '',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Color(0xFF60A5FA), fontSize: 17),
          ),
        ),
      ],
    ),
  );

  Widget _maneuverCard(k.GuidanceState state) {
    final next = state.nextManeuver;
    final offRoute = state.isOffRoute;
    return Semantics(
      // A screen reader otherwise announces a distance and a street with no
      // relationship between them, and the icon not at all.
      label: offRoute
          ? 'Hors itinéraire, recalcul en cours'
          : 'Dans ${k.formatDistance(state.distanceToManeuver, metric: _settings.metric)}, '
                '${next?.message ?? next?.street ?? 'continuez'}',
      excludeSemantics: true,
      child: GestureDetector(
        onTap: _showSteps,
        child: Container(
        margin: const EdgeInsets.fromLTRB(10, 10, 10, 0),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
        decoration: BoxDecoration(
          color: offRoute ? const Color(0xFF7F1D1D) : const Color(0xF2111827),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Row(
          children: [
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 54,
                  height: 54,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    // A solid field behind the arrow. White-on-dark reads as
                    // another line of text; a coloured block reads as a sign.
                    color: offRoute
                        ? const Color(0xFFB91C1C)
                        : const Color(0xFF2F7DFA),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: ManeuverArrow(kind: next?.kind, size: 40),
                ),
                // The number on the gantry, in the green a French motorway sign
                // uses. This is what the driver is scanning for; the arrow only
                // tells them it is a slip road.
                if (!offRoute && next?.exit != null)
                  Container(
                    margin: const EdgeInsets.only(top: 4),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF15803D),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      next!.exit!,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    offRoute
                        ? 'Hors itinéraire'
                        : next?.kind == k.ManeuverKind.depart
                        // Departure sits at offset 0, so while stationary the
                        // card would read "maintenant" for the whole wait.
                        ? 'Départ'
                        : k.formatDistance(
                            state.distanceToManeuver,
                            metric: _settings.metric,
                          ),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 46,
                      fontWeight: FontWeight.w800,
                      height: 1.0,
                      letterSpacing: -1,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    offRoute
                        ? 'Recalcul…'
                        : next?.street ?? next?.message ?? 'Continuez',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    // a modern nav app prints the street you are turning onto in a light
                    // blue, a shade heavier than the distance's white so the eye
                    // lands on the name after reading the number.
                    style: TextStyle(
                      color: offRoute
                          ? Colors.white
                          : const Color(0xFF9EC5FF),
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                      height: 1.1,
                    ),
                  ),
                  // What the sign actually says, verbatim. Its whole value is
                  // that the driver can match it letter for letter against the
                  // panel coming up, so it is never reworded or abbreviated.
                  if (!offRoute &&
                      (next?.signpost != null ||
                          (next?.roadNumbers.isNotEmpty ?? false)))
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Row(
                        children: [
                          for (final road in next!.roadNumbers.take(2))
                            Container(
                              margin: const EdgeInsets.only(right: 6),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                border: Border.all(color: Colors.white54),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                road,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          if (next.signpost != null)
                            Expanded(
                              child: Text(
                                next.signpost!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Color(0xFF93C5FD),
                                  fontSize: 15,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  // The turn after this one. Two turns close together are how a
                  // driver takes the first correctly and misses the second.
                  if (!offRoute && state.followingManeuver != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Row(
                        children: [
                          const Text(
                            'puis ',
                            style: TextStyle(
                              color: Colors.white38,
                              fontSize: 15,
                            ),
                          ),
                          ManeuverArrow(
                            kind: state.followingManeuver!.kind,
                            size: 20,
                            color: Colors.white38,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              state.followingManeuver!.street ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white38,
                                fontSize: 15,
                              ),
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
        ),
      ),
    );
  }

  /// How much of the trip is done. a modern nav app keeps one because "45 minutes left"
  /// means little without knowing whether that is most of the drive or the
  /// tail of it.
  Widget _progressBar(k.GuidanceState state) {
    final total = _plan?.best?.candidate.distanceMetres ?? 0;
    final done = total <= 0
        ? 0.0
        : (state.travelledMetres / total).clamp(0.0, 1.0);
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 10),
      height: 4,
      decoration: BoxDecoration(
        color: Colors.white24,
        borderRadius: BorderRadius.circular(2),
      ),
      child: FractionallySizedBox(
        alignment: Alignment.centerLeft,
        widthFactor: done,
        child: Container(
          decoration: BoxDecoration(
            color: const Color(0xFF2563EB),
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      ),
    );
  }

  /// Arrival time, time left, distance left — and a way out.
  ///
  /// The arrival clock is first: "20:46" is what a passenger is told and what
  /// the driver is deciding against, more than "12 min".
  /// The trip as a whole, which the driving screen deliberately does not show.
  ///
  /// Everything on the map answers "what do I do next". This answers "what am
  /// I doing" — the destination, the stops still ahead, what the traffic is
  /// costing — and it belongs behind a tap rather than on screen, because it
  /// is read while stopped or by the passenger.
  /// Plan a trip by arrival time, and offer a reminder to leave.
  ///
  /// You pick when you want to *arrive* and it computes the departure — the
  /// question a driver planning ahead actually asks. "Me prévenir" then sets a
  /// system alarm for that departure, so the reminder fires even with the app
  /// closed and the phone in a pocket.
  Future<void> _showTripPlanner(k.ComposedTrip trip) async {
    final origin = _position ?? _session.saved['home'];
    final destination = _destination;
    if (origin == null || destination == null) {
      setState(() => _status = 'Position inconnue — planification impossible.');
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetContext) => TripPlannerSheet(
        destinationLabel: _destinationLabel ?? 'destination',
        travelTime: (arriveBy) => _session.travelTimeArrivingBy(
          origin: origin,
          destination: destination,
          arriveBy: arriveBy,
        ),
        onNotify: (departure, arrival) {
          Navigator.of(sheetContext).pop();
          final where = _destinationLabel ?? 'votre destination';
          unawaited(
            Voice.scheduleDeparture(
              departure,
              'C\'est l\'heure de partir',
              'Départ vers $where pour arriver à ${k.formatClock(arrival)}',
            ),
          );
          setState(
            () => _status = 'Rappel réglé pour ${k.formatClock(departure)}.',
          );
        },
      ),
    );
  }

  Future<void> _showTripDetails() async {
    final eta = _arrival;
    final candidate = _plan?.best?.candidate;
    if (!mounted) return;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF111827),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // The handle again, so the sheet reads as the panel unfolded
              // rather than a separate window that appeared.
              Center(
                child: Container(
                  width: 42,
                  height: 5,
                  margin: const EdgeInsets.only(top: 10, bottom: 4),
                  decoration: BoxDecoration(
                    color: Colors.white38,
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.flag, color: Color(0xFFDC2626)),
                title: Text(
                  _destinationLabel ?? 'Destination',
                  style: const TextStyle(color: Colors.white, fontSize: 19),
                ),
                subtitle: eta == null
                    ? null
                    : Text(
                        'Arrivée ${k.formatClock(eta.arrival)} · '
                        '${k.formatRemaining(eta.remaining)} · '
                        '${k.formatDistance(eta.remainingMetres, metric: _settings.metric)}',
                        style: const TextStyle(color: Colors.white54),
                      ),
              ),
              if (_trafficDelay != null)
                ListTile(
                  leading: const Icon(Icons.traffic, color: Color(0xFFF59E0B)),
                  title: Text(
                    '${_trafficDelay!.inMinutes} min de trafic sur ce qui reste',
                    style: const TextStyle(color: Color(0xFFF59E0B)),
                  ),
                ),
              for (final stop in _stopPoints)
                ListTile(
                  leading: const Icon(Icons.place, color: Color(0xFFF59E0B)),
                  title: Text(
                    stop.name,
                    style: const TextStyle(color: Colors.white70),
                  ),
                ),
              if (candidate != null)
                ListTile(
                  leading: const Icon(Icons.route, color: Colors.white38),
                  title: Text(
                    [
                      k.formatDistance(
                        candidate.distanceMetres,
                        metric: _settings.metric,
                      ),
                      if (candidate.hasToll) 'péage',
                      if (candidate.hasFerry) 'ferry',
                    ].join(' · '),
                    style: const TextStyle(color: Colors.white54),
                  ),
                  subtitle: Text(
                    'via ${_plan?.provider ?? 'inconnu'}',
                    style: const TextStyle(color: Colors.white24),
                  ),
                ),
              const Divider(color: Colors.white12),
              ListTile(
                leading: const Icon(Icons.close, color: Color(0xFFDC2626)),
                title: const Text(
                  'Terminer le trajet',
                  style: TextStyle(color: Color(0xFFDC2626), fontSize: 18),
                ),
                onTap: () {
                  Navigator.of(context).pop();
                  _stopNavigation();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The trip panel.
  ///
  /// A floating rounded card rather than a bar welded to the bottom edge: at
  /// night the flat version merged into a black map and read as part of it.
  /// a modern nav app floats its panel for the same reason, and the shadow is what says
  /// "this sits above the map" without a border drawn to say it.
  Widget _etaBar() {
    final eta = _arrival;
    return Semantics(
      container: true,
      label: eta == null
          ? 'Calcul de l\'arrivée'
          : 'Arrivée ${k.formatClock(eta.arrival)}, '
                '${k.formatRemaining(eta.remaining)} restantes',
      child: Container(
        margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
        padding: const EdgeInsets.fromLTRB(18, 8, 8, 12),
        decoration: BoxDecoration(
          color: const Color(0xF60F172A),
          borderRadius: BorderRadius.circular(22),
          boxShadow: const [
            BoxShadow(color: Colors.black54, blurRadius: 16, spreadRadius: 1),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // The pull affordance. It looked like a drawer to drag, but only a
            // tap opened it — so a drag, the obvious gesture, did nothing.
            // Now an upward swipe opens the details too, and the tap target is
            // tall enough to hit without aiming.
            GestureDetector(
              onTap: _showTripDetails,
              onVerticalDragEnd: (d) {
                if ((d.primaryVelocity ?? 0) < 0) _showTripDetails();
              },
              behavior: HitTestBehavior.opaque,
              child: Container(
                width: double.infinity,
                alignment: Alignment.center,
                padding: const EdgeInsets.only(top: 2, bottom: 10),
                child: Container(
                  width: 42,
                  height: 5,
                  decoration: BoxDecoration(
                    color: Colors.white38,
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
              ),
            ),
            // The three metrics, laid out like a modern nav app: time-to-go is the hero,
            // arrival clock and remaining distance flank it, each under its own
            // caption, split by faint dividers. The whole strip opens the trip
            // details on a tap or an upward swipe.
            GestureDetector(
              onTap: _showTripDetails,
              onVerticalDragEnd: (d) {
                if ((d.primaryVelocity ?? 0) < 0) _showTripDetails();
              },
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    // Arrival clock, hero-sized — the number a modern nav app leads with.
                    // Amber once traffic has cost a few minutes, the same signal
                    // a modern nav app paints its ETA with.
                    _metric(
                      eta == null
                          ? '--:--'
                          : '${k.formatClock(eta.arrival)}'
                                '${eta.isRough ? ' ~' : ''}',
                      'arrivée',
                      size: 30,
                      hero: true,
                      color:
                          _trafficDelay != null && _trafficDelay!.inMinutes >= 3
                          ? const Color(0xFFF59E0B)
                          : Colors.white,
                    ),
                    _etaDivider(),
                    // Time to go, secondary. Its caption carries the traffic
                    // cost when there is one.
                    _metric(
                      eta == null ? '--' : k.formatRemaining(eta.remaining),
                      _trafficDelay != null && _trafficDelay!.inMinutes >= 1
                          ? '+${_trafficDelay!.inMinutes} min trafic'
                          : 'restant',
                      labelColor:
                          _trafficDelay != null && _trafficDelay!.inMinutes >= 1
                          ? const Color(0xFFF59E0B)
                          : null,
                    ),
                    _etaDivider(),
                    _metric(
                      eta == null
                          ? '--'
                          : k.formatDistance(
                              eta.remainingMetres,
                              metric: _settings.metric,
                            ),
                      'distance',
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            Container(height: 1, color: Colors.white12),
            const SizedBox(height: 2),
            // Actions on their own row so the numbers above breathe, spread
            // evenly across the width rather than crammed beside the ETA.
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                // Ask the assistant, in words — "fais un détour toilettes",
                // "j'arrive avant 18 h ?". Labelled, not a lone icon, because a
                // sparkle among four utilities read as decoration, not a button.
                Tooltip(
                  message: 'Demander à l\'assistant (voix ou clavier)',
                  child: InkWell(
                    onTap: _busy ? null : _askOnTheWay,
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 6,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.assistant,
                            size: 24,
                            color: _busy
                                ? Colors.white24
                                : const Color(0xFF60A5FA),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Demander',
                            style: TextStyle(
                              color: _busy
                                  ? Colors.white24
                                  : const Color(0xFF60A5FA),
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                _etaAction(
                  Icons.ios_share,
                  'Partager mon heure d\'arrivée',
                  _shareEta,
                ),
                _etaAction(
                  Icons.add_location_alt,
                  'Ajouter un arrêt',
                  _busy ? null : _addStopEnRoute,
                ),
                _etaAction(
                  _muted ? Icons.volume_off : Icons.volume_up,
                  _muted ? 'Réactiver le son' : 'Couper le son',
                  () {
                    setState(() => _muted = !_muted);
                    _voice.muted = _muted;
                    if (_muted) _voice.stop();
                  },
                  tint: _muted ? const Color(0xFFF59E0B) : null,
                ),
                _etaAction(
                  Icons.close,
                  'Arrêter la navigation',
                  _stopNavigation,
                  // Ending the trip is the one irreversible button here.
                  tint: const Color(0xFFF87171),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// One metric in the ETA strip: a value over a small caption, centred, the
  /// a modern nav app bottom-bar column. [hero] makes it the dominant time-to-go.
  Widget _metric(
    String value,
    String? label, {
    Color? color,
    Color? labelColor,
    double size = 20,
    bool hero = false,
  }) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(
        value,
        style: TextStyle(
          color: color ?? Colors.white,
          fontSize: size,
          fontWeight: hero ? FontWeight.w800 : FontWeight.w700,
          height: 1.0,
        ),
      ),
      if (label != null) ...[
        const SizedBox(height: 3),
        Text(
          label,
          style: TextStyle(
            color: labelColor ?? Colors.white54,
            fontSize: 12,
            fontWeight: labelColor != null ? FontWeight.w600 : FontWeight.normal,
          ),
        ),
      ],
    ],
  );

  /// A faint vertical rule between two metrics.
  Widget _etaDivider() => Container(
    width: 1,
    height: 30,
    color: Colors.white12,
  );

  /// One panel button: 48 logical pixels of target, which is the smallest a
  /// moving thumb reliably hits, around a 24-pixel glyph.
  Widget _etaAction(
    IconData icon,
    String tooltip,
    VoidCallback? onPressed, {
    Color? tint,
  }) => Tooltip(
    message: tooltip,
    child: InkWell(
      onTap: onPressed,
      borderRadius: BorderRadius.circular(24),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Icon(
          icon,
          size: 24,
          color: onPressed == null ? Colors.white24 : (tint ?? Colors.white70),
        ),
      ),
    ),
  );

  /// Current speed, with the posted limit beside it when known.
  ///
  /// The limit is drawn as the European red disc rather than labelled, because
  /// it is recognised without being read.
  /// Beep and buzz once when the driver crosses the posted limit — a modern nav app’s
  /// speed alert. Rising edge only, so it fires on crossing rather than nagging
  /// the whole time over; silent when the driver has turned the alert off.
  void _checkOverspeed() {
    final limit = _limitKmh;
    final kmh = (_speed * 3.6).round();
    final over = _speedKnown && !_gpsLost && limit != null && kmh > limit + 3;
    if (over && !_wasOverLimit) {
      if (_settings.overspeedAlert) {
        unawaited(SystemSound.play(SystemSoundType.alert));
        unawaited(HapticFeedback.heavyImpact());
      }
    }
    _wasOverLimit = over;
  }

  Widget _speedBadge() {
    // Stale or assumed speed must not be dressed up as a reading. The seed is
    // 13.9 m/s, which renders as a confident "50 km/h" on a stationary car
    // with no signal — a number the app invented, shown in the same type as a
    // measured one.
    final known = _speedKnown && !_gpsLost;
    final kmh = (_speed * 3.6).round();
    final shown = known ? '$kmh' : '--';
    final limit = _limitKmh;
    final over = known && limit != null && kmh > limit + 3; // GPS noise
    return Semantics(
      label: !known
          ? 'Vitesse inconnue'
          : limit == null
          ? '$kmh kilomètres heure'
          : '$kmh kilomètres heure, limite $limit'
                '${over ? ', dépassement' : ''}',
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 82,
            height: 82,
            child: CustomPaint(
              // The graduated ring, like a modern nav app’s round speedometer: ticks sweep
              // to fill in proportion to speed, and turn red the moment the
              // limit is passed.
              painter: _SpeedGauge(
                fraction: known ? (kmh / 130).clamp(0.0, 1.0) : 0.0,
                filled: over
                    ? const Color(0xFFF87171)
                    : const Color(0xFF60A5FA),
                over: over,
              ),
              child: Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      shown,
                      style: TextStyle(
                        color: known ? Colors.white : Colors.white38,
                        fontSize: 30,
                        fontWeight: FontWeight.w800,
                        height: 1.0,
                      ),
                    ),
                    const Text(
                      'km/h',
                      style: TextStyle(color: Colors.white54, fontSize: 11),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (limit != null) ...[
            const SizedBox(width: 10),
            Container(
              width: 62,
              height: 62,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: Colors.white,
                shape: BoxShape.circle,
                border: Border.all(color: const Color(0xFFDC2626), width: 7),
              ),
              child: Text(
                '$limit',
                style: const TextStyle(
                  color: Colors.black,
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Which lane to be in, shown only when the provider marks some.
  ///
  /// Lanes to follow are white, the rest dimmed: five arrows are noise, two
  /// highlighted ones are an answer.
  Widget _laneStrip(k.LaneSection section) => Container(
    margin: const EdgeInsets.symmetric(horizontal: 10),
    padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
    decoration: BoxDecoration(
      color: const Color(0xF2111827),
      borderRadius: BorderRadius.circular(14),
    ),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (final lane in section.lanes)
          // Each lane in its own cell — the ones to take lit blue on a filled
          // pill, the rest dim, the way a modern nav app marks the file to be in rather
          // than leaving five equal arrows to read.
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 3),
            width: lane.follow ? 46 : 38,
            height: 48,
            decoration: BoxDecoration(
              color: lane.follow
                  ? const Color(0xFF2563EB)
                  : Colors.white.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              _laneIcon(lane.directions),
              size: lane.follow ? 34 : 26,
              color: lane.follow ? Colors.white : Colors.white30,
            ),
          ),
      ],
    ),
  );

  static IconData _laneIcon(List<String> directions) {
    final d = directions.isEmpty ? '' : directions.first;
    if (d.contains('SHARP_LEFT')) return Icons.turn_sharp_left;
    if (d.contains('SHARP_RIGHT')) return Icons.turn_sharp_right;
    if (d.contains('SLIGHT_LEFT')) return Icons.turn_slight_left;
    if (d.contains('SLIGHT_RIGHT')) return Icons.turn_slight_right;
    if (d.contains('LEFT')) return Icons.turn_left;
    if (d.contains('RIGHT')) return Icons.turn_right;
    return Icons.straight;
  }

  /// Parking near where the drive just ended.
  ///
  /// « Vous êtes arrivé » is true and unhelpful in a city centre: the driver
  /// has reached the address and still has nowhere to leave the car, which is
  /// the part of the trip the app was silent about. The search is deliberately
  /// only offered on arrival — asking earlier would be guessing.
  Future<void> _parkingNearby() async {
    final places = _session.search;
    final destination = _destination;
    if (places == null || destination == null) {
      setState(() => _status = 'Recherche de stationnement indisponible.');
      return;
    }

    setState(() {
      _busy = true;
      _status = 'Stationnement à proximité…';
    });

    List<k.Poi> found;
    try {
      found = await places.searchNear(
        const k.PoiQuery(category: 'parking', limit: 5),
        destination,
      );
      // The provider's own order is relevance, which put a car park 471 m away
      // above one at 75 m in the live check. On foot, after the drive, the only
      // ranking that means anything is how far you have to walk.
      found = [...found]
        ..sort(
          (a, b) => _metresTo(
            destination,
            a.position,
          ).compareTo(_metresTo(destination, b.position)),
        );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;

    if (found.isEmpty) {
      // Reported, not swallowed: a driver who taps and sees nothing happen
      // cannot tell an empty result from a broken button.
      setState(() => _status = 'Aucun parking trouvé à proximité.');
      return;
    }

    final chosen = await showModalBottomSheet<k.Poi>(
      context: context,
      backgroundColor: const Color(0xFF111827),
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final poi in found)
                ListTile(
                  leading: const Icon(
                    Icons.local_parking,
                    color: Colors.white70,
                    size: 30,
                  ),
                  title: Text(
                    poi.name,
                    style: const TextStyle(color: Colors.white, fontSize: 19),
                  ),
                  subtitle: poi.address == null
                      ? null
                      : Text(
                          poi.address!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white38),
                        ),
                  trailing: Text(
                    _walk(_metresTo(destination, poi.position)),
                    style: const TextStyle(color: Colors.white70, fontSize: 15),
                  ),
                  onTap: () => Navigator.of(context).pop(poi),
                ),
            ],
          ),
        ),
      ),
    );
    if (chosen == null || !mounted) return;

    // A fresh, short drive rather than an extension of the finished one: the
    // old guidance state is about a trip that is over.
    _stopNavigation();
    setState(() => _arrived = false);
    await _goTo(SearchResult(chosen.name, chosen.position));
  }

  Widget _arrivalPanel() => Container(
    width: double.infinity,
    margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
    padding: const EdgeInsets.all(24),
    decoration: BoxDecoration(
      color: const Color(0xFF065F46),
      borderRadius: BorderRadius.circular(22),
      boxShadow: const [
        BoxShadow(color: Colors.black54, blurRadius: 16, spreadRadius: 1),
      ],
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          // The label has been tracked since the trip sheet was added;
          // announcing an arrival without naming it throws away something
          // already known.
          _destinationLabel == null
              ? 'Vous êtes arrivé'
              : 'Vous êtes arrivé à ${_destinationLabel!}',
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 26,
            fontWeight: FontWeight.bold,
          ),
        ),
        // The trip in numbers, the way a modern nav app closes a drive: how long it took
        // and how far it was. Shown only when the figures exist.
        if (_tripElapsed != null || _tripPlannedMetres != null) ...[
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (_tripElapsed != null) ...[
                const Icon(Icons.schedule, color: Colors.white70, size: 18),
                const SizedBox(width: 6),
                Text(
                  k.formatRemaining(_tripElapsed!),
                  style: const TextStyle(color: Colors.white, fontSize: 17),
                ),
              ],
              if (_tripElapsed != null && _tripPlannedMetres != null)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 10),
                  child: Text('·', style: TextStyle(color: Colors.white54)),
                ),
              if (_tripPlannedMetres != null) ...[
                const Icon(Icons.straighten, color: Colors.white70, size: 18),
                const SizedBox(width: 6),
                Text(
                  k.formatDistance(
                    _tripPlannedMetres!,
                    metric: _settings.metric,
                  ),
                  style: const TextStyle(color: Colors.white, fontSize: 17),
                ),
              ],
            ],
          ),
        ],
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: SizedBox(
                height: 60,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white54),
                    textStyle: const TextStyle(fontSize: 18),
                  ),
                  icon: const Icon(Icons.local_parking),
                  label: const Text('Parking'),
                  onPressed: _busy ? null : _parkingNearby,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: SizedBox(
                height: 60,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: Colors.black,
                    textStyle: const TextStyle(fontSize: 20),
                  ),
                  onPressed: () {
                    setState(() => _arrived = false);
                    _stopNavigation();
                  },
                  child: const Text('Terminer'),
                ),
              ),
            ),
          ],
        ),
      ],
    ),
  );

  /// The route, before committing to it.
  ///
  /// Distance and time first, then what it costs — tolls, incidents, the stop
  /// that was found. Alternatives are tappable. Nothing starts until "Go".
  /// The Carte / Liste switch, a modern nav app’s route-preview toggle.
  Widget _carteListeToggle() => Center(
    child: Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final mode in const [('map', 'Carte'), ('list', 'Liste')])
            GestureDetector(
              onTap: () => setState(() => _previewMode = mode.$1),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: _previewMode == mode.$1
                      ? const Color(0xFF2563EB)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Text(
                  mode.$2,
                  style: TextStyle(
                    color: _previewMode == mode.$1
                        ? Colors.white
                        : Colors.white60,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );

  /// The "via A8" road name, from the route's most-used road numbers, so a card
  /// can name the road the way a modern nav app does rather than the internal variant tag.
  String _viaLabel(k.RouteCandidate c) {
    final counts = <String, int>{};
    for (final m in c.maneuvers) {
      for (final r in m.roadNumbers) {
        counts[r] = (counts[r] ?? 0) + 1;
      }
    }
    if (counts.isEmpty) return _routeDescription(c);
    final ranked = counts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return 'Via ${ranked.take(2).map((e) => e.key).join(' · ')}';
  }

  /// Select route [index] and depart on it — the per-card "Y aller".
  void _goWithRoute(int index) {
    _choosePreviewRoute(index);
    final trip = _preview;
    if (trip != null) unawaited(_acceptPreview(trip));
  }

  /// a modern nav app’s list of route choices: a card per route with its time, arrival,
  /// road, toll and a go button.
  Widget _previewListPanel(k.ComposedTrip trip) {
    final best = trip.plan.best!;
    return Container(
      margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
      padding: const EdgeInsets.fromLTRB(12, 14, 12, 14),
      decoration: BoxDecoration(
        color: const Color(0xF60F172A),
        borderRadius: BorderRadius.circular(22),
        boxShadow: const [
          BoxShadow(color: Colors.black54, blurRadius: 16, spreadRadius: 1),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _carteListeToggle(),
          const SizedBox(height: 10),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.5,
            ),
            child: SingleChildScrollView(
              child: Column(
                children: [
                  for (final (i, r) in trip.plan.routes.take(3).indexed)
                    _routeCard(i, r, best),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// One nav-app-style route card: big time, go button, arrival · distance, road,
  /// toll chip.
  Widget _routeCard(int index, k.ScoredRoute r, k.ScoredRoute best) {
    final c = r.candidate;
    final arrival = DateTime.now().add(c.duration);
    final selected = identical(r, best);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: selected ? const Color(0xFF60A5FA) : Colors.transparent,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  k.formatRemaining(c.duration),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 30,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF2563EB),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                ),
                icon: const Icon(Icons.navigation, size: 18),
                label: Text(selected ? 'C\'est parti' : 'Y aller'),
                onPressed: _busy ? null : () => _goWithRoute(index),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            '${k.formatClock(arrival)}  ·  '
            '${k.formatDistance(c.distanceMetres, metric: _settings.metric)}',
            style: const TextStyle(color: Colors.white70, fontSize: 16),
          ),
          const SizedBox(height: 4),
          Text(
            _viaLabel(c),
            style: const TextStyle(color: Colors.white54, fontSize: 14),
          ),
          if (c.hasToll)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    'Péage',
                    style: TextStyle(color: Colors.white, fontSize: 13),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _previewPanel(k.ComposedTrip trip) {
    final best = trip.plan.best!;
    final c = best.candidate;
    return Container(
      margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
      decoration: BoxDecoration(
        color: const Color(0xF60F172A),
        borderRadius: BorderRadius.circular(22),
        boxShadow: const [
          BoxShadow(color: Colors.black54, blurRadius: 16, spreadRadius: 1),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _carteListeToggle(),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                k.formatRemaining(c.duration),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 30,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                k.formatDistance(c.distanceMetres, metric: _settings.metric),
                style: const TextStyle(color: Colors.white70, fontSize: 20),
              ),
              const SizedBox(width: 10),
              // The clock time, not only the duration. "Une heure quarante"
              // has to be added to the current time before it means anything,
              // and the thing being decided is whether you get there in time.
              Text(
                'arrivée ${k.formatClock(DateTime.now().add(c.duration))}',
                style: const TextStyle(color: Colors.white54, fontSize: 15),
              ),
              const Spacer(),
              // Per-trip avoids, without a trip to the settings screen. a modern nav app
              // and Maps both keep this one tap from the route.
              _avoidMenu(),
              IconButton(
                iconSize: 30,
                icon: const Icon(Icons.close, color: Colors.white54),
                onPressed: () => setState(() => _preview = null),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: 2, bottom: 6),
            child: Text(
              _routeDescription(c),
              style: const TextStyle(color: Colors.white54, fontSize: 14),
            ),
          ),
          // The deadline verdict, computed by the core and until now discarded:
          // whether the driver actually makes the arrival time they asked for,
          // with the honest optimistic/pessimistic band behind it.
          if (best.deadline != null &&
              best.deadline!.verdict != k.DeadlineVerdict.notApplicable)
            _deadlineBanner(best.deadline!),
          // Preferences the planner could not apply, said out loud rather than
          // dropped — including the "leave later" hint for a time-of-day wish.
          if (trip.plan.unhonoured.isNotEmpty)
            _unhonouredNote(trip.plan.unhonoured),
          // A long drive with no stop planned: suggest a break, one tap to add
          // it. Fatigue is a real hazard the route knows nothing about.
          if (c.duration >= const Duration(hours: 2) && trip.stops.isEmpty)
            _breakSuggestion(c.duration),
          // Leaving-later-arrives-sooner, when there is a jam worth waiting out.
          FutureBuilder<({int inMin, int saveMin})?>(
            future: _depShiftFor(trip),
            builder: (_, snap) {
              final s = snap.data;
              return s == null
                  ? const SizedBox.shrink()
                  : _depShiftBanner(s.inMin, s.saveMin);
            },
          ),
          // Electric-vehicle charge plan: the battery slider and, once solved,
          // whether the range covers it or where to charge.
          if (_settings.evEnabled) ...[
            _socControl(),
            FutureBuilder<k.EvPlan?>(
              future: _evPlanFor(trip),
              builder: (_, snap) =>
                  _evPanel(snap.data, snap.connectionState),
            ),
          ],
          Wrap(
            spacing: 8,
            children: [
              if (c.hasToll)
                const Chip(
                  label: Text('péage'),
                  visualDensity: VisualDensity.compact,
                ),
              for (final s in trip.stops.where((s) => s.honoured))
                Chip(
                  label: Text('via ${s.chosen!.name}'),
                  visualDensity: VisualDensity.compact,
                ),
              // Only incidents that actually tell the driver something: a known
              // kind, or a real delay. A bare "incident" with no type and no
              // minutes is noise — the map already marks its spot in red.
              for (final i in c.incidents
                  .where(
                    (i) =>
                        i.kind != k.IncidentKind.other ||
                        i.delay.inMinutes >= 1,
                  )
                  .take(2))
                Chip(
                  avatar: const Icon(
                    Icons.warning_amber_rounded,
                    color: Colors.white,
                    size: 18,
                  ),
                  // A French word, not the raw enum name — the driver saw
                  // "other" where the map data had IncidentKind.other.
                  label: Text(
                    '${_incidentLabel(i.kind)}'
                    '${i.delay.inMinutes >= 1 ? ' +${i.delay.inMinutes} min' : ''}',
                  ),
                  labelStyle: const TextStyle(color: Colors.white),
                  backgroundColor: Colors.orange.shade900,
                  visualDensity: VisualDensity.compact,
                ),
            ],
          ),
          // Stops that could not be honoured are shown here, before departure,
          // where the driver can still do something about it.
          for (final missed in trip.unhonoured)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '! ${missed.reason}',
                style: TextStyle(color: Colors.orange.shade200, fontSize: 14),
              ),
            ),
          if (trip.plan.routes.length > 1) ...[
            const SizedBox(height: 10),
            // Alternatives as full rows, not chips: a modern nav app lists each route with
            // its time and how it compares, the selected one lit, all also
            // drawn on the map and tappable there.
            for (final (i, r) in trip.plan.routes.take(3).indexed)
              _alternativeRow(i, r, best),
          ],
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              icon: const Icon(
                Icons.schedule,
                size: 18,
                color: Color(0xFF60A5FA),
              ),
              label: const Text(
                'Planifier un trajet',
                style: TextStyle(color: Color(0xFF60A5FA), fontSize: 15),
              ),
              onPressed: _busy ? null : () => _showTripPlanner(trip),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              // Adding a stop was only possible once under way, which is the
              // worse moment to think of it: the route has already been
              // chosen around a trip that was missing one.
              SizedBox(
                height: 62,
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white38),
                    padding: const EdgeInsets.symmetric(horizontal: 18),
                  ),
                  onPressed: _busy ? null : _addStopEnRoute,
                  child: const Icon(Icons.add_location_alt, size: 26),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SizedBox(
                  height: 62,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF2563EB),
                      foregroundColor: Colors.white,
                      elevation: 5,
                      shadowColor: Colors.black.withValues(alpha: 0.5),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      textStyle: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.3,
                      ),
                    ),
                    icon: const Icon(Icons.navigation_rounded, size: 26),
                    label: const Text('C\'est parti'),
                    onPressed: () => _acceptPreview(trip),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// What separates this route from the one currently chosen.
  ///
  /// Three absolute durations side by side make the reader do the subtraction,
  /// and the difference is the entire reason a second route is offered. Tolls
  /// are named because they are the other axis people choose on.
  /// One selectable route row in the preview: time on the left, then distance
  /// and traits, the chosen one lit blue with a check. Tapping it selects the
  /// route, which also redraws it as the active line on the map.
  Widget _alternativeRow(int index, k.ScoredRoute route, k.ScoredRoute best) {
    final selected = identical(route, best);
    final c = route.candidate;
    final delta = c.duration - best.candidate.duration;
    final minutes = delta.inMinutes;
    final compare = selected
        ? 'le plus rapide'
        : minutes > 0
        ? '+$minutes min'
        : minutes < 0
        ? '$minutes min'
        : 'même durée';
    final traits = <String>[
      k.formatDistance(c.distanceMetres, metric: _settings.metric),
      if (c.hasToll) 'péage' else 'sans péage',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () => _choosePreviewRoute(index),
          borderRadius: BorderRadius.circular(12),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: selected
                  ? const Color(0xFF1D4ED8).withValues(alpha: 0.35)
                  : Colors.white.withValues(alpha: 0.05),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: selected
                    ? const Color(0xFF60A5FA)
                    : Colors.transparent,
              ),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 74,
                  child: Text(
                    k.formatRemaining(c.duration),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        compare,
                        style: TextStyle(
                          color: selected
                              ? const Color(0xFF93C5FD)
                              : minutes > 0
                              ? const Color(0xFFF59E0B)
                              : Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        traits,
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
                if (selected)
                  const Icon(Icons.check_circle, color: Color(0xFF60A5FA)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// A short French noun for an incident kind, for the preview chips. The raw
  /// enum name leaked to the screen as "other"; this is what the driver reads.
  static String _incidentLabel(k.IncidentKind kind) => switch (kind) {
    k.IncidentKind.accident => 'accident',
    k.IncidentKind.roadWorks => 'travaux',
    k.IncidentKind.closure => 'route coupée',
    k.IncidentKind.congestion => 'ralentissement',
    k.IncidentKind.weather => 'météo',
    k.IncidentKind.other => 'incident',
  };

  /// A break suggestion for a long drive: a note plus one tap to add a café
  /// stop on the way. Uses the same recompose path as any other stop.
  Widget _breakSuggestion(Duration d) => Container(
    margin: const EdgeInsets.only(top: 8),
    padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
    decoration: BoxDecoration(
      color: const Color(0x33F59E0B),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Row(
      children: [
        const Icon(Icons.coffee, color: Color(0xFFFBBF24), size: 20),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            'Trajet de ${k.formatRemaining(d)} — une pause est conseillée.',
            style: const TextStyle(color: Color(0xFFFDE68A), fontSize: 14),
          ),
        ),
        TextButton(
          onPressed: _busy
              ? null
              : () => _applyTripChange(
                  newStops: [
                    k.Stop(kind: k.PlaceKind.category, value: 'cafe'),
                  ],
                ),
          child: const Text('Ajouter'),
        ),
      ],
    ),
  );

  /// Whether leaving later beats leaving now, probed only when the trip has a
  /// real jam to escape — otherwise the extra routing requests are wasted.
  /// Memoised on the route so it runs once per preview.
  Future<({int inMin, int saveMin})?>? _depShiftFor(k.ComposedTrip trip) {
    final c = trip.plan.best?.candidate;
    final origin = _position;
    final dest = _destination;
    if (c == null || origin == null || dest == null) return null;
    final free = c.durationNoTraffic;
    final delay = free == null ? Duration.zero : c.duration - free;
    // Only worth probing when the current departure sits in a meaningful jam.
    if (delay.inMinutes < 8) return Future.value(null);
    final key = 'dep:${identityHashCode(c)}';
    if (key != _depShiftKey) {
      _depShiftKey = key;
      _depShiftFuture = _computeDepShift(origin, dest, c.duration);
    }
    return _depShiftFuture;
  }

  Future<({int inMin, int saveMin})?> _computeDepShift(
    k.LatLng origin,
    k.LatLng dest,
    Duration now,
  ) async {
    // Leaving later only helps if the drive shortens by MORE than the wait —
    // the honest test is whether arrival (wait + drive) beats leaving now.
    for (final wait in const [20, 40]) {
      final dur = await _session.travelTimeLeavingAt(
        origin: origin,
        destination: dest,
        departAt: DateTime.now().add(Duration(minutes: wait)),
      );
      if (dur == null) continue;
      final arriveLater = wait + dur.inMinutes;
      if (arriveLater + 1 < now.inMinutes) {
        return (inMin: wait, saveMin: now.inMinutes - arriveLater);
      }
    }
    return null;
  }

  /// The departure-shift suggestion box, when waiting out the jam pays off.
  Widget _depShiftBanner(int inMin, int saveMin) => Container(
    margin: const EdgeInsets.only(top: 8),
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
    decoration: BoxDecoration(
      color: const Color(0x3322C55E),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Row(
      children: [
        const Icon(Icons.schedule, color: Color(0xFF4ADE80), size: 20),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            'Partir dans $inMin min : arrivée ~$saveMin min plus tôt '
            '(le trafic se résorbe).',
            style: const TextStyle(color: Color(0xFFBBF7D0), fontSize: 14),
          ),
        ),
      ],
    ),
  );

  /// The EV charge plan for a preview, memoised on (route, charge) so it is not
  /// recomputed — and re-searched against TomTom — on every unrelated rebuild.
  Future<k.EvPlan?>? _evPlanFor(k.ComposedTrip trip) {
    final c = trip.plan.best?.candidate;
    if (c == null) return null;
    final key =
        '${identityHashCode(c)}:${_settings.evSocPercent.round()}'
        ':${_settings.evConnector}';
    if (key != _evKey) {
      _evKey = key;
      _evFuture = _session.evPlan(
        route: c,
        profile: k.EvProfile(
          usableKwh: _settings.evUsableKwh,
          consumptionKwhPer100km: _settings.evConsumptionKwhPer100km,
          socPercent: _settings.evSocPercent,
        ),
        connector: _settings.evConnector,
      );
    }
    return _evFuture;
  }

  /// The battery-at-departure slider. Changing it re-solves the charge plan.
  Widget _socControl() => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Row(
      children: [
        const Icon(Icons.battery_charging_full, color: Color(0xFF60A5FA), size: 20),
        const SizedBox(width: 8),
        SizedBox(
          width: 92,
          child: Text(
            'Batterie ${_settings.evSocPercent.round()}%',
            style: const TextStyle(color: Colors.white, fontSize: 14),
          ),
        ),
        Expanded(
          child: Slider(
            value: _settings.evSocPercent.clamp(0, 100),
            max: 100,
            divisions: 20,
            label: '${_settings.evSocPercent.round()}%',
            onChanged: (v) => setState(() => _settings.evSocPercent = v),
            onChangeEnd: (v) {
              _settings.evSocPercent = v;
              _settings.save();
            },
          ),
        ),
      ],
    ),
  );

  Widget _evBox(Color color, IconData icon, String text) => Container(
    margin: const EdgeInsets.only(top: 8),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(12),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: Colors.white, size: 20),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14,
              height: 1.25,
            ),
          ),
        ),
      ],
    ),
  );

  /// The charge plan, once solved: range OK, where to charge, or infeasible.
  Widget _evPanel(k.EvPlan? plan, ConnectionState state) {
    if (state != ConnectionState.done) {
      return _evBox(
        const Color(0xF21F2937),
        Icons.ev_station,
        'Calcul de la recharge…',
      );
    }
    if (plan == null) {
      return _evBox(
        const Color(0xF21F2937),
        Icons.ev_station,
        'Recharge indisponible (clé TomTom requise).',
      );
    }
    if (!plan.feasible) {
      final why = plan.problem == k.EvInfeasibility.gapTooLong
          ? 'écart entre bornes trop long'
          : 'aucune borne à portée';
      return _evBox(
        const Color(0xFF7F1D1D),
        Icons.error_outline,
        'Trajet infaisable sur charge — $why.',
      );
    }
    if (plan.stops.isEmpty) {
      return _evBox(
        const Color(0xFF166534),
        Icons.check_circle,
        'Autonomie suffisante — arrivée à ~${plan.arrivalSocPercent.round()} %.',
      );
    }
    final totalMin = plan.stops.fold<int>(0, (s, e) => s + e.chargeMinutes);
    final names = plan.stops.map((s) => s.charger.name).take(2).join(' · ');
    final n = plan.stops.length;
    return _evBox(
      const Color(0xFF92400E),
      Icons.ev_station,
      'Recharge : $n arrêt${n > 1 ? 's' : ''} · +$totalMin min\n$names\n'
      'Arrivée à ~${plan.arrivalSocPercent.round()} %.',
    );
  }

  /// The deadline verdict, surfaced. The core computes this whenever an
  /// arrival time is asked for; the app used to throw it away.
  Widget _deadlineBanner(k.DeadlineAssessment d) {
    final (Color color, IconData icon, String text) = switch (d.verdict) {
      k.DeadlineVerdict.comfortable => (
        const Color(0xFF166534),
        Icons.check_circle,
        'À l\'heure — ${k.formatRemaining(d.slack)} de marge',
      ),
      k.DeadlineVerdict.risky => (
        const Color(0xFF92400E),
        Icons.warning_amber_rounded,
        'Juste — risque d\'arriver à ${k.formatClock(d.pessimisticArrival)} '
            'pour ${k.formatClock(d.deadline)}',
      ),
      k.DeadlineVerdict.impossible => (
        const Color(0xFF7F1D1D),
        Icons.error_outline,
        'Trop tard — au mieux ${k.formatClock(d.optimisticArrival)} '
            'pour ${k.formatClock(d.deadline)}',
      ),
      k.DeadlineVerdict.notApplicable => (Colors.transparent, Icons.info, ''),
    };
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(icon, color: Colors.white, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Preferences the planner could not honour, in French — the reasons the core
  /// records are developer English, so they are relabelled here, not shown raw.
  Widget _unhonouredNote(Map<k.SoftPreference, String> unhonoured) {
    final lines = <String>[
      for (final pref in unhonoured.keys)
        if (pref == k.SoftPreference.night)
          'Astuce : partir plus tard éviterait des ralentissements.'
        else
          'Préférence non appliquée : ${_softPrefLabel(pref)}.',
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final line in lines)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  Icons.lightbulb_outline,
                  color: Color(0xFFFBBF24),
                  size: 16,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    line,
                    style: const TextStyle(
                      color: Color(0xFFFDE68A),
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  static String _softPrefLabel(k.SoftPreference p) => switch (p) {
    k.SoftPreference.scenic => 'route agréable',
    k.SoftPreference.lowStress => 'route peu stressante',
    k.SoftPreference.night => 'départ en soirée',
    k.SoftPreference.fuelEconomy => 'économie de carburant',
    k.SoftPreference.avoidTraffic => 'évitement du trafic',
    k.SoftPreference.fast => 'le plus rapide',
    k.SoftPreference.short => 'au plus court',
  };

  /// A sentence about the chosen route, from what the candidate actually
  /// carries rather than a quality score no free provider gives us.
  String _routeDescription(k.RouteCandidate c) {
    final via = c.label;
    final traits = <String>[
      if (c.hasToll) 'péage' else 'sans péage',
      if (c.hasFerry) 'ferry',
    ];
    final incidents = c.incidents.where((i) => i.isBlocking).length;
    final parts = <String>[
      if (via != null && via.isNotEmpty) 'via $via',
      traits.join(', '),
      if (incidents > 0)
        '$incidents incident${incidents > 1 ? 's' : ''} sur la route',
    ];
    return parts.join(' · ');
  }

  /// The avoid menu, reflecting and toggling the current trip's hard
  /// constraints. Changing one recomputes the preview.
  Widget _avoidMenu() {
    bool avoiding<T>() => _intent?.hard.any((c) => c is T) ?? false;
    return PopupMenuButton<String>(
      tooltip: 'Éviter',
      icon: const Icon(Icons.tune, color: Colors.white54),
      color: const Color(0xFF1F2937),
      itemBuilder: (_) => [
        CheckedPopupMenuItem(
          value: 'tolls',
          checked: avoiding<k.AvoidTolls>(),
          child: const Text(
            'Éviter les péages',
            style: TextStyle(color: Colors.white),
          ),
        ),
        CheckedPopupMenuItem(
          value: 'highways',
          checked: avoiding<k.AvoidHighways>(),
          child: const Text(
            'Éviter les autoroutes',
            style: TextStyle(color: Colors.white),
          ),
        ),
      ],
      onSelected: (choice) => _toggleAvoid(choice),
    );
  }

  Future<void> _toggleAvoid(String which) async {
    final intent = _intent;
    final destination = _destination;
    final origin = _position ?? _session.saved['home'];
    if (intent == null || destination == null || origin == null) return;

    final hard = [...intent.hard];
    bool remove<T>() {
      final before = hard.length;
      hard.removeWhere((c) => c is T);
      return hard.length != before;
    }

    if (which == 'tolls') {
      if (!remove<k.AvoidTolls>()) hard.add(const k.AvoidTolls());
    } else {
      if (!remove<k.AvoidHighways>()) hard.add(const k.AvoidHighways());
    }

    final updated = intent.withHard(hard);
    _intent = updated;
    setState(() {
      _busy = true;
      _status = 'Recalcul…';
    });
    try {
      final trip = await _session.composeTrip(
        intent: updated,
        origin: origin,
        destination: destination,
      );
      if (!mounted) return;
      if (trip.plan.best == null) {
        setState(() => _status = 'Aucun itinéraire avec ces contraintes.');
        return;
      }
      setState(() {
        _preview = trip;
        _plan = trip.plan;
        _status = '';
      });
      await _drawRoute(trip.plan, frame: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _choosePreviewRoute(int index) {
    final trip = _preview;
    if (trip == null || index >= trip.plan.routes.length) return;
    // Core owns the copy now: building a Plan here meant listing its fields,
    // and this one had already stopped listing singleCorridor.
    final reordered = trip.plan.promoting(index);
    final swapped = k.ComposedTrip(
      plan: reordered,
      stops: trip.stops,
      destinationPoi: trip.destinationPoi,
    );
    setState(() {
      _preview = swapped;
      _plan = reordered;
    });
    _drawRoute(reordered, frame: true);
  }

  Future<void> _acceptPreview(k.ComposedTrip trip) async {
    setState(() => _preview = null);
    _startGuidance(trip.plan);
    unawaited(_learnFromTrip());

    // The spoken briefing a copilot gives as you pull away: the state of the
    // traffic, anything on the road worth naming, and when you will arrive —
    // in one natural sentence rather than a dashboard of figures.
    await _departureBriefing(trip);

    // Then, only if something on the route calls for a decision, the choice —
    // with its buttons. The briefing has already described the situation, so
    // the question is not spoken again; it is offered.
    final warning = k.warningFor(trip.plan);
    if (warning != null && warning.worthSaying()) {
      final origin = _position;
      final bypassPort = _session.bypassPort;
      _bypass = (bypassPort == null || origin == null)
          ? null
          : await k.computeLocalBypass(
              route: warning.chosen,
              incident: warning.incidents.first,
              port: bypassPort,
              from: origin,
            );
      final incident = warning.incidents.first;
      final prompt = k.driverPrompt(
        warning,
        localBypassAvailable: _bypass != null,
        metresAhead: k.TripMonitor.distanceBetween(
          warning.chosen.geometry,
          0,
          incident.fromIndex,
        ),
        metric: _settings.metric,
      );
      setState(() => _prompt = prompt);
      _armPromptTimeout();
      // Recorded so the four-minute refresh does not raise the same incident
      // again a moment after it has been answered. _startGuidance cleared the
      // set just above, so this is the one that counts.
      _promptedIncidents.add('${incident.fromIndex}:${incident.kind.name}');
      unawaited(
        CarLink.ask(prompt.announcement, [
          for (final c in prompt.choices) c.button,
        ]),
      );
      final answered = await _voice.ask(prompt, announce: false);
      if (answered != null && mounted) await _choose(answered);
    }
  }

  /// Learn from a trip the moment it is committed, and act once a pattern is
  /// clear. What is learnt is toll/motorway avoidance and cuisine choice; what
  /// is acted on is flipping the matching default so the driver stops being
  /// asked. Reversible in Settings; the notice is shown, not spoken, so it does
  /// not talk over the departure briefing.
  Future<void> _learnFromTrip() async {
    final profile = _driverProfile;
    final intent = _intent;
    if (profile == null || intent == null) return;
    final avoidedTolls = intent.hard.any((c) => c is k.AvoidTolls);
    final avoidedHwy = intent.hard.any((c) => c is k.AvoidHighways);
    final cuisines = <String>[
      for (final s in intent.stops)
        for (final f in s.filters)
          if (DriverProfile.cuisineFilters.contains(f)) f,
    ];
    await profile.record(
      avoidedTolls: avoidedTolls,
      avoidedHighways: avoidedHwy,
      cuisines: cuisines,
    );
    if (profile.suggestsAvoidTolls && !_settings.avoidTollsByDefault) {
      _settings.avoidTollsByDefault = true;
      await _settings.save();
      _learnedNotice(
        'Vous évitez souvent les péages : désormais évités par défaut '
        '(modifiable dans Réglages).',
      );
    } else if (profile.suggestsAvoidHighways &&
        !_settings.avoidHighwaysByDefault) {
      _settings.avoidHighwaysByDefault = true;
      await _settings.save();
      _learnedNotice(
        'Vous préférez souvent les nationales : autoroutes évitées par défaut '
        '(modifiable dans Réglages).',
      );
    }
  }

  /// A one-line, plain-language summary of what the app has picked up, for the
  /// settings screen — so the learning is legible and never a black box.
  String _learnedSummary(DriverProfile p) {
    final bits = <String>[
      if (p.suggestsAvoidTolls) 'évite les péages',
      if (p.suggestsAvoidHighways) 'préfère les nationales',
      if (p.topCuisine != null) 'cuisine ${_cuisineLabel(p.topCuisine!)}',
    ];
    return bits.isEmpty ? 'Aucune habitude marquée' : bits.join(' · ');
  }

  static String _cuisineLabel(String c) => switch (c) {
    'italian' => 'italienne',
    'chinese' => 'chinoise',
    'japanese' => 'japonaise',
    'french' => 'française',
    'vegetarian' => 'végétarienne',
    'halal' => 'halal',
    'kosher' => 'casher',
    _ => c,
  };

  /// Assistant feedback — listening, thinking, the answer — shown as a floating
  /// bar lifted clear of the bottom panel, NOT the top status line, which the
  /// manoeuvre card covered (the driver saw nothing and thought it dead).
  void _assistantFeedback(String message, {int seconds = 4}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context)..clearSnackBars();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message, style: const TextStyle(fontSize: 15)),
        duration: Duration(seconds: seconds),
        behavior: SnackBarBehavior.floating,
        backgroundColor: const Color(0xF21D4ED8),
        margin: EdgeInsets.fromLTRB(
          12,
          0,
          12,
          190 + MediaQuery.of(context).padding.bottom,
        ),
      ),
    );
  }

  void _learnedNotice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 6),
        backgroundColor: const Color(0xFF1D4ED8),
      ),
    );
  }

  /// Speak a one-sentence trip summary at departure.
  ///
  /// The facts are assembled here from the route — traffic state, incidents
  /// and where they are, whether a faster way exists, the arrival — and the
  /// model only phrases them. A plain sentence is built the same way as a
  /// fallback, so the briefing happens even when the model is slow or off.
  Future<void> _departureBriefing(k.ComposedTrip trip) async {
    if (_muted) return;
    final c = trip.plan.best?.candidate;
    if (c == null) return;

    final arrival = DateTime.now().add(c.duration);
    final free = c.durationNoTraffic ?? c.duration;
    final delay = c.duration - free;
    final delayMin = delay.inMinutes;
    final state = delayMin < 3
        ? 'fluide'
        : delayMin < 12
        ? 'quelques ralentissements'
        : 'saturée';

    // Name where the incidents are, up to two, by reverse-geocoding their
    // midpoint. Capped: each is a rate-limited request and a briefing is not
    // worth making the driver wait on five of them.
    final labels = <String>[];
    for (final inc in c.incidents.take(2)) {
      final geo = c.geometry;
      if (geo.isEmpty) break;
      final mid = ((inc.fromIndex + inc.toIndex) ~/ 2).clamp(0, geo.length - 1);
      final town = await _session.nominatim.reverseTown(geo[mid]);
      final what = switch (inc.kind) {
        k.IncidentKind.accident => 'un accident',
        k.IncidentKind.roadWorks => 'des travaux',
        k.IncidentKind.closure => 'une route coupée',
        k.IncidentKind.congestion => 'un ralentissement',
        k.IncidentKind.weather => 'une zone de météo difficile',
        k.IncidentKind.other => 'un incident',
      };
      final delayPart = inc.delay.inMinutes >= 1
          ? ', ${inc.delay.inMinutes} min'
          : '';
      labels.add(
        town == null ? '$what$delayPart' : '$what vers $town$delayPart',
      );
    }

    // A clean route that is meaningfully faster, offered as a proposal.
    final chosen = c;
    final faster =
        trip.plan.routes
            .map((r) => r.candidate)
            .where(
              (r) =>
                  r != chosen &&
                  r.incidents.isEmpty &&
                  chosen.duration - r.duration >= const Duration(minutes: 5),
            )
            .toList()
          ..sort((a, b) => a.duration.compareTo(b.duration));
    final saving = faster.isEmpty
        ? null
        : (chosen.duration - faster.first.duration).inMinutes;

    // Rain on the road ahead, sampled at points down the route paired with the
    // time the driver reaches each. One keyless Open-Meteo call; null when dry
    // or when the lookup fails — a briefing must never wait on the weather.
    final geo = c.geometry;
    final rainSamples = <(k.LatLng, DateTime)>[
      if (geo.isNotEmpty)
        for (final f in const [0.15, 0.35, 0.55, 0.75, 0.95])
          (
            geo[(geo.length * f).floor().clamp(0, geo.length - 1)],
            DateTime.now().add(c.duration * f),
          ),
    ];
    final rain = await _session.rainAhead(rainSamples);
    String? rainFact;
    if (rain != null) {
      final town = await _session.nominatim.reverseTown(rain.where);
      final mins = rain.when.difference(DateTime.now()).inMinutes;
      final whenPart = mins <= 5 ? 'bientôt' : 'dans environ $mins min';
      rainFact = town == null
          ? 'pluie prévue sur le parcours $whenPart'
          : 'pluie prévue vers $town $whenPart';
    }

    // Arrival after the destination closes — only meaningful for a place with
    // hours (a shop, pharmacy, restaurant), so gated on a category destination.
    // One extra POI lookup; skipped silently when the hours are unknown.
    String? closingFact;
    final destPlace = _intent?.destination;
    final dest = _destination;
    if (destPlace != null &&
        destPlace.kind == k.PlaceKind.category &&
        destPlace.value != null &&
        dest != null) {
      final hours = await _session.destinationHours(destPlace.value!, dest);
      if (hours.isNotEmpty && !hours.any((r) => r.contains(arrival))) {
        closingFact =
            'la destination sera probablement fermée à votre arrivée '
            '(${k.formatClock(arrival)})';
      }
    }

    final facts = StringBuffer()
      ..writeln('Circulation: $state')
      ..writeln(
        'Arrivée: à ${k.formatClock(arrival)} '
        '(dans ${k.formatRemaining(c.duration)})',
      );
    if (delayMin >= 3) facts.writeln('Retard dû au trafic: $delayMin min');
    if (closingFact != null) facts.writeln('Attention: $closingFact');
    for (final l in labels) {
      facts.writeln('Incident: $l');
    }
    if (saving != null) {
      facts.writeln('Contournement plus rapide disponible: gain $saving min');
    }
    if (rainFact != null) facts.writeln('Météo: $rainFact');

    final line =
        await _session.briefTrip(facts.toString()) ??
        _briefingFallback(
          state: state,
          arrival: arrival,
          duration: c.duration,
          labels: labels,
          saving: saving,
          rain: rainFact,
          closing: closingFact,
        );
    if (mounted && !_muted) await _voice.say(line);
  }

  /// A plain briefing when the model is unavailable — same facts, flat phrasing.
  String _briefingFallback({
    required String state,
    required DateTime arrival,
    required Duration duration,
    required List<String> labels,
    required int? saving,
    String? rain,
    String? closing,
  }) {
    final parts = <String>['Circulation $state'];
    if (labels.isNotEmpty) parts.add(labels.join(', '));
    if (rain != null) parts.add(rain);
    if (closing != null) parts.add(closing);
    if (saving != null) {
      parts.add('un itinéraire plus rapide ferait gagner $saving minutes');
    }
    parts.add(
      'arrivée vers ${k.formatClock(arrival)}, '
      'dans ${k.formatRemaining(duration)}',
    );
    return '${parts.join('. ')}.';
  }

  /// True when no fix has arrived recently — a tunnel, a dead sky view, or a
  /// revoked permission. All three look identical to the driver otherwise.
  bool get _gpsLost {
    final last = _lastFix;
    return _guided != null &&
        last != null &&
        DateTime.now().difference(last) > const Duration(seconds: 12);
  }

  /// The heading to hand the router, or null when it would be a guess.
  ///
  /// Only when actually moving: a bearing computed between two nearly-identical
  /// stationary fixes is noise, and feeding the router a random heading is
  /// worse than feeding it none.
  int? _headingHint() =>
      _speedKnown && _speed > 2.0 ? (_bearing.round() % 360 + 360) % 360 : null;

  /// Watch the weather on the road AHEAD, not just at departure.
  ///
  /// Sampled from the car's current position forward, at the times it will
  /// reach each point. Announced once per shower (rounded location) and only
  /// when it is close enough to matter — a warning about rain in two hours is
  /// noise now.
  Future<void> _checkRainAhead() async {
    if (_muted) return;
    final g = _guided;
    final c = _plan?.best?.candidate;
    if (g == null || c == null) return;
    final geo = c.geometry;
    if (geo.isEmpty) return;

    final startIdx = g.geometryIndex.clamp(0, geo.length - 1);
    final remaining = _arrival?.remaining ?? c.duration;
    final samples = <(k.LatLng, DateTime)>[
      for (final f in const [0.1, 0.3, 0.5, 0.8])
        (
          geo[(startIdx + (geo.length - 1 - startIdx) * f).floor().clamp(
            startIdx,
            geo.length - 1,
          )],
          DateTime.now().add(remaining * f),
        ),
    ];

    final rain = await _session.rainAhead(samples);
    if (rain == null || !mounted) return;
    final mins = rain.when.difference(DateTime.now()).inMinutes;
    if (mins > 40) return; // too far ahead to act on now
    final key =
        '${rain.where.lat.toStringAsFixed(2)},${rain.where.lng.toStringAsFixed(2)}';
    if (key == _rainAnnouncedKey) return;
    _rainAnnouncedKey = key;

    final town = await _session.nominatim.reverseTown(rain.where);
    final whenPart = mins <= 5 ? 'bientôt' : 'dans environ $mins minutes';
    final line = town == null
        ? 'Pluie prévue sur votre parcours $whenPart.'
        : 'Pluie prévue vers $town $whenPart.';
    if (!mounted) return;
    setState(() => _status = line);
    if (!_muted) await _voice.say(line);
  }

  /// Recompute quietly, and offer only if it is clearly worth it.
  ///
  /// Asked, never applied silently: a route that changes under the driver is
  /// how an app loses their trust, and the one time it matters they will not
  /// believe it.
  Future<void> _checkForBetterRoute() async {
    final from = _position;
    final destination = _destination;
    final intent = _intent;
    final current = _guided;
    final eta = _arrival;
    if (from == null ||
        destination == null ||
        intent == null ||
        current == null ||
        eta == null ||
        _busy ||
        _prompt != null ||
        _preview != null) {
      return;
    }

    try {
      final trip = await _session.composeTrip(
        intent: intent,
        origin: from,
        destination: destination,
        heading: _headingHint(),
      );
      final candidate = trip.plan.best?.candidate;
      if (candidate == null || !mounted) return;

      // An incident that forms while you are driving is the case this app was
      // built around, and it was only ever checked at planning time — so a
      // jam appearing ten minutes in went unmentioned while the app quietly
      // recomputed around it, or worse, kept you in it.
      final warning = k.warningFor(trip.plan);
      if (warning != null && warning.worthSaying()) {
        final incident = warning.incidents.first;
        final key = '${incident.fromIndex}:${incident.kind.name}';

        // On approach, not on detection.
        //
        // TripMonitor exists to make exactly this judgement — "announcing an
        // incident twenty minutes before the junction that matters is noise;
        // the driver will have forgotten by the time it counts" — and nothing
        // in the app had ever instantiated it. The prompt added this morning
        // fired the moment the four-minute refresh saw a jam, which is the
        // noise that reasoning was written to prevent.
        //
        // The full machinery finds the last junction where a bypass is still
        // possible, at the cost of several routing probes. That is right at
        // departure and too expensive every four minutes, so the cheap half is
        // used here: how long until we reach it, at the speed we are doing.
        final ahead = k.TripMonitor.distanceBetween(
          warning.chosen.geometry,
          0,
          incident.fromIndex,
        );
        final secondsAway = _speedKnown && _speed > 1
            ? ahead / _speed
            : double.infinity;
        if (secondsAway > const Duration(minutes: 10).inSeconds) {
          // Too far to be actionable. Deliberately not recorded as prompted:
          // it must be raised again once it is close.
          return;
        }

        if (_promptedIncidents.add(key)) {
          final bypassPort = _session.bypassPort;
          _bypass = bypassPort == null
              ? null
              : await k.computeLocalBypass(
                  route: warning.chosen,
                  incident: incident,
                  port: bypassPort,
                  from: from,
                );
          if (!mounted) return;
          final prompt = k.driverPrompt(
            warning,
            localBypassAvailable: _bypass != null,
            metresAhead: ahead,
            metric: _settings.metric,
          );
          setState(() => _prompt = prompt);
          _armPromptTimeout();
          unawaited(
            CarLink.ask(prompt.announcement, [
              for (final c in prompt.choices) c.button,
            ]),
          );
          final answered = await _voice.ask(prompt);
          if (answered != null && mounted) await _choose(answered);
          // Asking twice in one pass would talk over the driver.
          return;
        }
      }

      // Recorded before the better-route test, which returns early most of the
      // time: the delay is worth showing whether or not a faster way exists.
      final free = candidate.durationNoTraffic;
      setState(() {
        _trafficDelay =
            free == null ||
                candidate.duration - free < const Duration(minutes: 1)
            ? null
            : candidate.duration - free;
      });

      final now = DateTime.now();
      if (!_betterRoutes.worthOffering(
        current: eta.remaining,
        candidate: candidate.duration,
        now: now,
      )) {
        return;
      }
      _betterRoutes.offered(now);

      final saved = eta.remaining - candidate.duration;
      if (!_muted) await _voice.say(k.betterRouteOffer(saved));
      if (!mounted) return;

      // A dismissable banner, not a modal. a modern nav app never stops the drive to ask;
      // it offers the faster way and lets the driver tap to take it or ignore
      // it. The banner clears itself after a while so a stale offer does not
      // linger over a junction.
      setState(() => _fasterOffer = (plan: trip.plan, saved: saved));
      _fasterOfferTimer?.cancel();
      _fasterOfferTimer = Timer(const Duration(seconds: 20), () {
        if (mounted) setState(() => _fasterOffer = null);
      });
    } catch (_) {
      // A failed refresh must never disturb a working trip.
    }
  }

  /// Take the faster route the banner is offering.
  Future<void> _acceptFasterRoute() async {
    final offer = _fasterOffer;
    if (offer == null) return;
    _fasterOfferTimer?.cancel();
    setState(() {
      _plan = offer.plan;
      _status = 'Nouvel itinéraire';
      _fasterOffer = null;
    });
    await _drawRoute(offer.plan, frame: false);
    _startGuidance(offer.plan);
  }

  void _dismissFasterRoute() {
    _fasterOfferTimer?.cancel();
    setState(() => _fasterOffer = null);
  }

  void _stopNavigation() {
    _trafficRefresh?.cancel();
    _fixWatchdog?.cancel();
    _fasterOfferTimer?.cancel();
    unawaited(_removeChevron());
    _positions?.cancel();
    _voice.stop();
    unawaited(Voice.keepScreenAwake(false));
    setState(() {
      _following = false;
      _guidance = null;
      _guided = null;
      _eta = null;
      _arrival = null;
      _status = '';
      _stopPoints = const [];
      _northUp = false;
      _trafficDelay = null;
      _speedKnown = false;
      _passedDrawnAt = null;
      _promptedIncidents.clear();
      _destinationLabel = null;
      _tripStartedAt = null;
      _tripPlannedMetres = null;
      _tripElapsed = null;
      _fasterOffer = null;
    });
    // A trip that ended on purpose must not be offered back on the next start.
    unawaited(_tripMemory?.forget() ?? Future<void>.value());
    // Back to showing speed without a trip, which is what the app does the
    // rest of the time.
    _startFreeDrive();
    _lastNotice = null;
    unawaited(Voice.clearGuidanceNotice());
    unawaited(CarLink.clear());
    unawaited(
      CarLink.trip(summary: 'Dites votre destination sur le téléphone'),
    );
    // The destination marker outlives the guidance state otherwise, leaving a
    // target on the map for a trip that is over.
    unawaited(_drawMarkers(const []));
  }

  Widget _statusBar() => Container(
    margin: const EdgeInsets.all(12),
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    decoration: BoxDecoration(
      color: Colors.black.withValues(alpha: 0.8),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Text(
      _status,
      style: const TextStyle(color: Colors.white, fontSize: 18),
    ),
  );

  /// One category shortcut: an icon over a label, searching for that kind of
  /// place near here when tapped.
  Widget _categoryButton(IconData icon, String label, String query) => InkWell(
    onTap: _busy ? null : () => _go('$query à proximité'),
    borderRadius: BorderRadius.circular(12),
    child: Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: const Color(0xFF60A5FA), size: 24),
          const SizedBox(height: 4),
          Text(
            label,
            style: const TextStyle(color: Colors.white, fontSize: 12),
          ),
        ],
      ),
    ),
  );

  Widget _inputBar() => Container(
    padding: const EdgeInsets.all(12),
    color: Colors.black.withValues(alpha: 0.85),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_session.saved.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                for (final key in ['home', 'work'])
                  if (_session.saved[key] != null)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: SizedBox(
                          height: 48,
                          child: FilledButton.icon(
                            icon: Icon(key == 'home' ? Icons.home : Icons.work),
                            label: Text(key == 'home' ? 'Maison' : 'Travail'),
                            onPressed: _busy
                                ? null
                                : () => _goTo(
                                    SearchResult(
                                      key == 'home' ? 'Maison' : 'Travail',
                                      _session.saved[key]!,
                                    ),
                                  ),
                          ),
                        ),
                      ),
                    ),
              ],
            ),
          ),
        // Category shortcuts, the row a modern nav app puts under the search bar: the
        // things a driver looks for by kind, not by name. Each is just a spoken
        // search sent through the parser, so "à proximité" resolves near here.
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            children: [
              for (final cat in const [
                (Icons.local_gas_station, 'Essence', 'station-service'),
                (Icons.local_parking, 'Parking', 'parking'),
                (Icons.restaurant, 'Resto', 'restaurant'),
                (Icons.local_cafe, 'Café', 'café'),
              ])
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: _categoryButton(cat.$1, cat.$2, cat.$3),
                  ),
                ),
            ],
          ),
        ),
        if (_recents.isNotEmpty)
          SizedBox(
            height: 46,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final r in _recents)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ActionChip(
                      label: Text(
                        r.label,
                        style: const TextStyle(fontSize: 15),
                        overflow: TextOverflow.ellipsis,
                      ),
                      // A resolved place routes straight to its point; a phrase
                      // goes back through the parser, since it may carry a time
                      // or a stop.
                      onPressed: _busy
                          ? null
                          : () => r.isPlace
                                ? _goTo(
                                    SearchResult(
                                      r.label,
                                      r.position!,
                                      address: r.address,
                                    ),
                                  )
                                : _go(r.label),
                    ),
                  ),
              ],
            ),
          ),
        _inputRow(),
      ],
    ),
  );

  Widget _inputRow() => Row(
    children: [
      Expanded(
        child: GestureDetector(
          onTap: _busy ? null : _openSearch,
          child: Container(
            height: 48,
            alignment: Alignment.centerLeft,
            child: Text(
              _input.text.isEmpty ? 'Où allons-nous ?' : _input.text,
              style: TextStyle(
                color: _input.text.isEmpty ? Colors.white54 : Colors.white,
                fontSize: 18,
              ),
            ),
          ),
        ),
      ),
      // Large targets: 64 px is about the smallest a driver can hit
      // without looking straight at it.
      IconButton(
        iconSize: 40,
        icon: Icon(
          _busy ? Icons.hourglass_empty : Icons.mic,
          color: Colors.white,
        ),
        onPressed: _busy ? null : _listenAndGo,
      ),
      IconButton(
        iconSize: 34,
        icon: const Icon(Icons.menu, color: Colors.white54),
        tooltip: 'Menu',
        onPressed: _busy ? null : _openMenu,
      ),
    ],
  );

  /// The main menu, the drawer the big nav apps put behind the hamburger:
  /// settings and an about/licences screen. Only real entries — no inbox or
  /// help shell that would go nowhere.
  Future<void> _openMenu() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF111827),
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 6),
              child: Row(
                children: [
                  const Icon(
                    Icons.navigation_rounded,
                    color: Color(0xFF60A5FA),
                    size: 30,
                  ),
                  const SizedBox(width: 12),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: const [
                      Text(
                        'Kartha',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        'Copilote de navigation open source',
                        style: TextStyle(color: Colors.white38, fontSize: 13),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const Divider(color: Colors.white12),
            ListTile(
              leading: const Icon(Icons.settings, color: Colors.white70),
              title: const Text(
                'Réglages',
                style: TextStyle(color: Colors.white, fontSize: 17),
              ),
              onTap: () {
                Navigator.of(context).pop();
                _openSettings();
              },
            ),
            ListTile(
              leading: const Icon(Icons.info_outline, color: Colors.white70),
              title: const Text(
                'À propos & licences',
                style: TextStyle(color: Colors.white, fontSize: 17),
              ),
              onTap: () {
                Navigator.of(context).pop();
                _showAbout();
              },
            ),
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'Kartha 0.1.0',
                style: TextStyle(color: Colors.white24, fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// About + licences. showAboutDialog carries a built-in "Voir les licences"
  /// button that lists every dependency's licence — the licences screen for
  /// free, on top of the on-map attribution.
  void _showAbout() {
    showAboutDialog(
      context: context,
      applicationName: 'Kartha',
      applicationVersion: '0.1.0',
      applicationIcon: const Icon(
        Icons.navigation_rounded,
        color: Color(0xFF60A5FA),
        size: 40,
      ),
      applicationLegalese: '© 2026 Olivier Saighi — Licence Apache-2.0',
      children: const [
        SizedBox(height: 12),
        Text('Copilote de navigation open source, IA-native.'),
        SizedBox(height: 8),
        Text(
          'Cartes © OpenStreetMap contributors · Itinéraire, trafic et '
          'recherche © TomTom · Météo Open-Meteo.',
        ),
      ],
    );
  }

  /// The prompt panel: one line of text, then buttons big enough to hit at
  /// speed. The voice has already asked the question by the time this appears.
  Widget _promptPanel(k.DriverPrompt prompt) {
    // The choice that costs the least time, highlighted so the eye lands on
    // the sensible pick without reading three rows and doing the arithmetic.
    var bestIndex = 0;
    for (var i = 1; i < prompt.choices.length; i++) {
      if (prompt.choices[i].option.estimatedArrivalDelta <
          prompt.choices[bestIndex].option.estimatedArrivalDelta) {
        bestIndex = i;
      }
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      decoration: BoxDecoration(
        color: const Color(0xF60F172A),
        borderRadius: BorderRadius.circular(22),
        boxShadow: const [
          BoxShadow(color: Colors.black54, blurRadius: 16, spreadRadius: 1),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Center(
            child: Container(
              width: 42,
              height: 4,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: Colors.white24,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          // The alert, on an amber strip: an incident is a warning, and the
          // colour says so before the words are read.
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0x33F59E0B),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.warning_amber_rounded,
                  color: Color(0xFFF59E0B),
                  size: 26,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    prompt.announcement,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      height: 1.15,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          for (final (i, choice) in prompt.choices.indexed)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _promptChoice(choice, recommended: i == bestIndex),
            ),
        ],
      ),
    );
  }

  Widget _promptChoice(k.DriverChoice choice, {required bool recommended}) {
    final delta = choice.option.estimatedArrivalDelta.inMinutes;
    // Green when it saves time, amber when it costs, grey when it is a wash —
    // the number the driver is actually weighing, coloured so its sign reads
    // at a glance.
    final deltaColour = delta < 0
        ? const Color(0xFF34D399)
        : delta > 0
        ? const Color(0xFFF59E0B)
        : Colors.white54;
    final icon = switch (choice.option) {
      k.KeepRoute() => Icons.straight_rounded,
      k.LocalBypass() => Icons.alt_route_rounded,
      k.FullDetour() => Icons.fork_right_rounded,
    };
    return SizedBox(
      height: 64,
      child: Material(
        color: recommended ? const Color(0xFF2563EB) : const Color(0xFF1F2937),
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => _choose(choice),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Icon(icon, color: Colors.white, size: 24),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    choice.button,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Text(
                  delta == 0
                      ? 'même durée'
                      : '${delta > 0 ? '+' : ''}$delta min',
                  style: TextStyle(
                    color: recommended ? Colors.white : deltaColour,
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The graduated ring behind the speed number — a modern nav app’s round speedometer.
///
/// Ticks sweep a 270° arc (a gap at the bottom, where a real dial sits). The
/// ones up to the current speed are lit; the rest are dim. It is a gauge, not
/// a progress bar, so the ticks stay evenly spaced whatever the reading — the
/// eye reads "how full" without reading the number.
class _SpeedGauge extends CustomPainter {
  const _SpeedGauge({
    required this.fraction,
    required this.filled,
    required this.over,
  });

  /// 0..1 of the dial swept by the current speed (130 km/h is full).
  final double fraction;

  /// Colour of the lit ticks.
  final Color filled;

  /// Over the posted limit: the whole face gets a red wash so it reads before
  /// the ticks do.
  final bool over;

  static const _ticks = 30;
  static const _sweep = math.pi * 1.5; // 270°
  static const _start = math.pi * 0.75; // bottom-left, sweeping clockwise

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2;

    // The dark disc the number sits on.
    canvas.drawCircle(
      center,
      radius - 6,
      Paint()
        ..color = over ? const Color(0xF2611414) : const Color(0xF2111827),
    );

    final lit = (fraction * _ticks).round();
    final tick = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 3;
    for (var i = 0; i < _ticks; i++) {
      final a = _start + _sweep * (i / (_ticks - 1));
      final outer = Offset(
        center.dx + math.cos(a) * (radius - 2),
        center.dy + math.sin(a) * (radius - 2),
      );
      final inner = Offset(
        center.dx + math.cos(a) * (radius - 9),
        center.dy + math.sin(a) * (radius - 9),
      );
      tick.color = i < lit ? filled : Colors.white24;
      canvas.drawLine(inner, outer, tick);
    }
  }

  @override
  bool shouldRepaint(_SpeedGauge old) =>
      old.fraction != fraction || old.filled != filled || old.over != over;
}
