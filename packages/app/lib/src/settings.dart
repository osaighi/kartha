/// Preferences that survive a restart.
///
/// Deliberately small. Every setting is one the driver would otherwise have to
/// restate on each trip — a default they hold, not a knob for its own sake.
library;

import 'dart:async';
import 'dart:convert';

import 'package:kartha_core/kartha_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class Settings {
  Settings({
    this.voice = true,
    this.metric = true,
    this.avoidTollsByDefault = false,
    this.avoidHighwaysByDefault = false,
    this.autoNight = true,
    this.confirmBeforeDeparting = true,
    this.overspeedAlert = true,
    this.basemap = 'osm',
    this.evEnabled = false,
    this.evUsableKwh = 50,
    this.evConsumptionKwhPer100km = 17,
    this.evSocPercent = 80,
    this.evConnector = 'any',
    this.voiceName,
    this.tomtomKey,
    this.ollamaKey,
  });

  /// Spoken guidance. Distinct from the in-drive mute, which is temporary:
  /// this one is the driver saying they never want it.
  bool voice;

  bool metric;

  /// Applied to every trip unless the utterance says otherwise. Someone who
  /// never takes tolls should not have to say so each time.
  bool avoidTollsByDefault;
  bool avoidHighwaysByDefault;

  /// Dark map between 20:00 and 07:00.
  bool autoNight;

  /// Show the route and wait for "C'est parti" before guiding.
  ///
  /// On by default: a route you never saw is a route you cannot check. But it
  /// costs a tap on every trip, and whether that is worth it depends on how
  /// much the driver trusts the app — which is their call, not mine.
  bool confirmBeforeDeparting;

  /// Sound a short beep (and buzz) when the driver crosses the posted limit,
  /// like a modern nav app’s speed alert. Some drivers find it nagging, so it is a toggle.
  bool overspeedAlert;

  /// Which base map to draw: 'osm' (OpenStreetMap tiles, open and keyless) or
  /// 'tomtom' (TomTom's own tiles, which line up with the TomTom route but
  /// spend the API quota). Falls back to OSM when no TomTom key is present.
  String basemap;

  /// Electric-vehicle profile. When on, a route longer than the range gets
  /// charge-stop planning. Capacity and consumption are the car; charge is the
  /// state of the battery now, edited per trip but remembered between them.
  bool evEnabled;
  double evUsableKwh;
  double evConsumptionKwhPer100km;
  double evSocPercent;

  /// Preferred charge connector: 'any', 'type2', 'ccs', 'chademo'. Passed to
  /// the charger search as a filter term — it narrows, it does not guarantee,
  /// the same honest limit as every other free-text filter.
  String evConnector;

  /// The synthesised voice to use, when the driver has picked one. Null means
  /// the system default.
  String? voiceName;

  /// API keys the driver entered, overriding the ones compiled in. Null means
  /// "use the built-in key". Stored in plain SharedPreferences: these are the
  /// user's own keys on the user's own device, not a secret the app is keeping
  /// from them — and they never leave the phone except in the provider request
  /// they authorise.
  String? tomtomKey;
  String? ollamaKey;

  static const _kVoice = 'voice';
  static const _kMetric = 'metric';
  static const _kTolls = 'avoid_tolls';
  static const _kHighways = 'avoid_highways';
  static const _kNight = 'auto_night';
  static const _kConfirm = 'confirm_departure';
  static const _kOverspeed = 'overspeed_alert';
  static const _kBasemap = 'basemap';
  static const _kEvEnabled = 'ev_enabled';
  static const _kEvKwh = 'ev_usable_kwh';
  static const _kEvCons = 'ev_consumption';
  static const _kEvSoc = 'ev_soc';
  static const _kEvConnector = 'ev_connector';
  static const _kVoiceName = 'voice_name';
  static const _kTomtomKey = 'tomtom_key';
  static const _kOllamaKey = 'ollama_key';

  static Future<Settings> load() async {
    final p = await SharedPreferences.getInstance();
    return Settings(
      voice: p.getBool(_kVoice) ?? true,
      metric: p.getBool(_kMetric) ?? true,
      avoidTollsByDefault: p.getBool(_kTolls) ?? false,
      avoidHighwaysByDefault: p.getBool(_kHighways) ?? false,
      autoNight: p.getBool(_kNight) ?? true,
      confirmBeforeDeparting: p.getBool(_kConfirm) ?? true,
      overspeedAlert: p.getBool(_kOverspeed) ?? true,
      basemap: p.getString(_kBasemap) ?? 'osm',
      evEnabled: p.getBool(_kEvEnabled) ?? false,
      evUsableKwh: p.getDouble(_kEvKwh) ?? 50,
      evConsumptionKwhPer100km: p.getDouble(_kEvCons) ?? 17,
      evSocPercent: p.getDouble(_kEvSoc) ?? 80,
      evConnector: p.getString(_kEvConnector) ?? 'any',
      voiceName: p.getString(_kVoiceName),
      tomtomKey: p.getString(_kTomtomKey),
      ollamaKey: p.getString(_kOllamaKey),
    );
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool(_kVoice, voice);
    await p.setBool(_kMetric, metric);
    await p.setBool(_kTolls, avoidTollsByDefault);
    await p.setBool(_kHighways, avoidHighwaysByDefault);
    await p.setBool(_kNight, autoNight);
    await p.setBool(_kConfirm, confirmBeforeDeparting);
    await p.setBool(_kOverspeed, overspeedAlert);
    await p.setString(_kBasemap, basemap);
    await p.setBool(_kEvEnabled, evEnabled);
    await p.setDouble(_kEvKwh, evUsableKwh);
    await p.setDouble(_kEvCons, evConsumptionKwhPer100km);
    await p.setDouble(_kEvSoc, evSocPercent);
    await p.setString(_kEvConnector, evConnector);
    final name = voiceName;
    if (name == null) {
      await p.remove(_kVoiceName);
    } else {
      await p.setString(_kVoiceName, name);
    }
    await _put(p, _kTomtomKey, tomtomKey);
    await _put(p, _kOllamaKey, ollamaKey);
  }

  static Future<void> _put(SharedPreferences p, String key, String? value) =>
      value == null || value.isEmpty ? p.remove(key) : p.setString(key, value);
}

/// Saved places, kept here because they are settings the driver edits rather
/// than data the app derives.
class Favourites {
  Favourites(this._prefs);
  final SharedPreferences _prefs;

  static Future<Favourites> load() async =>
      Favourites(await SharedPreferences.getInstance());

  /// `home` and `work` only — the same two the intent schema allows, so what
  /// the parser can say and what the app can resolve stay in step.
  (double, double)? get(String key) {
    final raw = _prefs.getStringList('fav_$key');
    if (raw == null || raw.length != 2) return null;
    return (double.parse(raw[0]), double.parse(raw[1]));
  }

  Future<void> set(String key, double lat, double lng) =>
      _prefs.setStringList('fav_$key', ['$lat', '$lng']);

  Future<void> clear(String key) => _prefs.remove('fav_$key');
}

/// What the app has learned from how the driver actually travels.
///
/// Not settings the driver sets, but a pattern the app observes and then acts
/// on: someone who keeps picking toll-free routes should stop being asked. Kept
/// deliberately simple and legible — plain counts, a stated threshold, and a
/// reset — rather than an opaque model. Everything is local; nothing leaves the
/// phone.
class DriverProfile {
  DriverProfile(this._prefs);
  final SharedPreferences _prefs;

  static Future<DriverProfile> load() async =>
      DriverProfile(await SharedPreferences.getInstance());

  static const _kTrips = 'learn_trips';
  static const _kToll = 'learn_toll_avoided';
  static const _kHwy = 'learn_hwy_avoided';
  static const _kCuisines = 'learn_cuisines';

  /// Filter tokens that name a cuisine, so a taste can be told from a facility.
  static const cuisineFilters = {
    'italian',
    'chinese',
    'japanese',
    'french',
    'vegetarian',
    'halal',
    'kosher',
  };

  int get trips => _prefs.getInt(_kTrips) ?? 0;
  int get tollAvoided => _prefs.getInt(_kToll) ?? 0;
  int get highwayAvoided => _prefs.getInt(_kHwy) ?? 0;

  Map<String, int> get cuisines {
    final raw = _prefs.getString(_kCuisines);
    if (raw == null) return {};
    try {
      return (jsonDecode(raw) as Map).map(
        (key, v) => MapEntry(key as String, (v as num).toInt()),
      );
    } catch (_) {
      return {};
    }
  }

  Future<void> record({
    required bool avoidedTolls,
    required bool avoidedHighways,
    List<String> cuisines = const [],
  }) async {
    await _prefs.setInt(_kTrips, trips + 1);
    if (avoidedTolls) await _prefs.setInt(_kToll, tollAvoided + 1);
    if (avoidedHighways) await _prefs.setInt(_kHwy, highwayAvoided + 1);
    if (cuisines.isNotEmpty) {
      final map = this.cuisines;
      for (final c in cuisines) {
        map[c] = (map[c] ?? 0) + 1;
      }
      await _prefs.setString(_kCuisines, jsonEncode(map));
    }
  }

  /// A pattern strong enough to act on: seen over at least three trips and
  /// holding in more than half of them. Low bar on purpose — a preference the
  /// driver can undo in one tap costs little if it is wrong, and asking forever
  /// is the failure this exists to fix.
  bool get suggestsAvoidTolls => trips >= 3 && tollAvoided / trips >= 0.6;
  bool get suggestsAvoidHighways => trips >= 3 && highwayAvoided / trips >= 0.6;

  /// The cuisine chosen most often, once it has been chosen at least twice.
  String? get topCuisine {
    final m = cuisines;
    if (m.isEmpty) return null;
    final top = m.entries.reduce((a, b) => a.value >= b.value ? a : b);
    return top.value >= 2 ? top.key : null;
  }

  Future<void> reset() async {
    await _prefs.remove(_kTrips);
    await _prefs.remove(_kToll);
    await _prefs.remove(_kHwy);
    await _prefs.remove(_kCuisines);
  }
}

/// A trip that was under way when the app stopped.
///
/// Android kills backgrounded apps, and a driver who answers a call on a phone
/// under memory pressure comes back to a navigation app that has forgotten
/// where they were going. a modern nav app picks the trip back up; there was nothing here
/// to pick up, because nothing was written down.
///
/// The *intent* is stored rather than the route: a route computed twenty
/// minutes ago is stale, and the driver has moved since. Everything needed to
/// ask again is kept — including the stops, so a reprise does not quietly drop
/// the café that was part of the trip.
class TripMemory {
  const TripMemory(this._prefs);
  final SharedPreferences _prefs;

  static Future<TripMemory> load() async =>
      TripMemory(await SharedPreferences.getInstance());

  static const _key = 'trip_in_progress';

  Future<void> remember({
    required TripIntent intent,
    required LatLng destination,
    required String label,
    required DateTime at,
  }) => _prefs.setString(
    _key,
    jsonEncode({
      'intent': intent.toJson(),
      'lat': destination.lat,
      'lng': destination.lng,
      'label': label,
      'at': at.millisecondsSinceEpoch,
    }),
  );

  Future<void> forget() => _prefs.remove(_key);

  /// Null when nothing was stored, or when it is old enough that offering it
  /// would be a nuisance rather than a rescue. Two hours covers a long drive
  /// interrupted by a stop; beyond that the trip is almost certainly over and
  /// the driver just wants the app.
  ({TripIntent intent, LatLng destination, String label})? recall({
    required DateTime now,
    Duration within = const Duration(hours: 2),
  }) {
    final raw = _prefs.getString(_key);
    if (raw == null) return null;
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      final at = DateTime.fromMillisecondsSinceEpoch(json['at'] as int);
      if (now.difference(at) > within) return null;
      return (
        intent: TripIntent.fromJson(
          (json['intent'] as Map).cast<String, dynamic>(),
        ),
        destination: LatLng(
          (json['lat'] as num).toDouble(),
          (json['lng'] as num).toDouble(),
        ),
        label: json['label'] as String,
      );
    } catch (_) {
      // A stored trip we can no longer read is not worth crashing the app for,
      // and not worth keeping either.
      unawaited(forget());
      return null;
    }
  }
}
