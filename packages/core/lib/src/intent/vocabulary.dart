/// The closed vocabularies of `TripIntent` v1.
///
/// Spike C's central finding: every field left open in v0 was filled
/// differently by every model, and that — not comprehension — was what capped
/// accuracy at 73%. Closing these took the same model to 96%.
///
/// They are also a production requirement independent of parsing: POI lookup
/// must map one category to exactly one OSM tag, and `station-service`,
/// `gas_station` and `fuel` cannot all be that tag.
library;

/// What a place *is*, as far as the parser can tell from the sentence alone.
enum PlaceKind {
  /// The user's current position.
  current,

  /// A personal saved place. Deliberately limited to [savedPlaces]: whether
  /// « l'école » is a saved place is unknowable from the utterance, so the
  /// parser must not guess. The resolver matches categories against the user's
  /// own places afterwards.
  saved,

  /// A geocodable proper name: « Aix-en-Provence », « gare Saint-Charles ».
  named,

  /// A POI class from [poiCategories], resolved along the route.
  category,

  /// A journey was requested with no named endpoint:
  /// « fais-moi découvrir une belle route ».
  unspecified,
}

/// The only two values `PlaceKind.saved` may take.
const Set<String> savedPlaces = {'home', 'work'};

/// POI classes. English tokens, so that one category maps to one OSM tag.
const Set<String> poiCategories = {
  'fuel',
  'ev_charger',
  'cafe',
  'restaurant',
  'supermarket',
  'pharmacy',
  'parking',
  'parcel_locker',
  'school',
  'hotel',
  'toilets',
  'bakery',
  'hospital',
  'atm',
};

/// Qualifiers on a POI search.
///
/// Proximity is deliberately absent: « la plus proche » is a *weight*
/// ([SoftPreference.short]), not a filter. A weight is actionable by the
/// planner; a filter string is not. The models argued this by construction in
/// Spike C v0 and were right.
const Set<String> poiFilters = {
  'parking',
  'open_now',
  'open_on_arrival',
  'ev_charger',
  'drive_through',
  'wheelchair',
  'cheap',
  'italian',
  'chinese',
  'japanese',
  'french',
  'vegetarian',
  'halal',
  'kosher',
};

/// Vehicle profiles. `camping-car` maps to [motorhome].
enum VehicleProfile {
  car,
  truck,
  motorcycle,
  bicycle,
  pedestrian,
  motorhome,
  bus,
  scooter;

  static VehicleProfile? tryParse(String? raw) {
    if (raw == null) return null;
    for (final p in VehicleProfile.values) {
      if (p.name == raw) return p;
    }
    return null;
  }
}

/// Scoring weights, 0..1. Absent means zero.
enum SoftPreference {
  scenic,
  lowStress,
  night,
  fuelEconomy,
  avoidTraffic,
  fast,

  /// Proximity. See the note on [poiFilters].
  short;

  /// The wire name, which is snake_case to match the parser's schema.
  String get wire => switch (this) {
    SoftPreference.lowStress => 'low_stress',
    SoftPreference.fuelEconomy => 'fuel_economy',
    SoftPreference.avoidTraffic => 'avoid_traffic',
    _ => name,
  };

  static SoftPreference? tryParse(String raw) {
    for (final p in SoftPreference.values) {
      if (p.wire == raw) return p;
    }
    return null;
  }
}

/// Why an utterance was not a navigation request.
///
/// `too_vague` was removed in v1: « emmène-moi quelque part de sympa » is a
/// journey with an open endpoint, not a non-request.
enum RejectReason {
  notNavigation,
  tripStatusQuery,
  cancel;

  String get wire => switch (this) {
    RejectReason.notNavigation => 'not_navigation',
    RejectReason.tripStatusQuery => 'trip_status_query',
    RejectReason.cancel => 'cancel',
  };

  static RejectReason? tryParse(String? raw) {
    if (raw == null) return null;
    for (final r in RejectReason.values) {
      if (r.wire == raw) return r;
    }
    return null;
  }
}
