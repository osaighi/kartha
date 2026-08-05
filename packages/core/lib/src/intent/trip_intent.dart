/// `TripIntent` v1 — what an utterance means, in a form the planner can act on.
///
/// The parsing model produces this and nothing else: it never sees the road
/// graph, never emits coordinates, never ranks routes. See ARCHITECTURE.md §3.
library;

import 'vocabulary.dart';

/// A place, which may be underspecified at parse time.
///
/// « un café avec parking » has no coordinates until a corridor search resolves
/// it against a first-pass route.
class Place {
  const Place({
    required this.kind,
    this.value,
    this.near,
    this.filters = const {},
  });

  final PlaceKind kind;

  /// For [PlaceKind.saved]: `home` or `work`. For [PlaceKind.category]: a token
  /// from [poiCategories]. For [PlaceKind.named]: the proper name as written.
  final String? value;

  /// Spatial anchor for a category search: « un parking près du Vieux-Port ».
  final String? near;

  final Set<String> filters;

  bool get isUnspecified => kind == PlaceKind.unspecified;

  Map<String, dynamic> toJson() => {
    'kind': kind.name,
    if (value != null) 'value': value,
    if (near != null) 'near': near,
    if (filters.isNotEmpty) 'filters': filters.toList()..sort(),
  };

  static Place fromJson(Map<String, dynamic> json) => Place(
    kind: PlaceKind.values.firstWhere(
      (k) => k.name == json['kind'],
      orElse: () => PlaceKind.named,
    ),
    value: json['value'] as String?,
    near: json['near'] as String?,
    filters: {...?(json['filters'] as List?)?.cast<String>()},
  );

  @override
  bool operator ==(Object other) =>
      other is Place &&
      other.kind == kind &&
      other.value == value &&
      other.near == near &&
      other.filters.length == filters.length &&
      other.filters.containsAll(filters);

  @override
  int get hashCode => Object.hash(kind, value, near, filters.length);

  @override
  String toString() =>
      'Place(${kind.name}'
      '${value != null ? ':$value' : ''}'
      '${near != null ? ' near $near' : ''}'
      '${filters.isNotEmpty ? ' $filters' : ''})';
}

/// A place the user wants to pass through rather than end at.
///
/// The stop-versus-destination rule, which v0 lacked entirely: a place is a
/// stop only when the utterance marks it as en route — « passe par »,
/// « sur la route », « avant de rentrer ». Without such a marker a lone place
/// is the destination, even when the sentence sounds like an errand.
/// Decidable from the sentence alone, so the parser never needs trip context.
class Stop extends Place {
  const Stop({
    required super.kind,
    super.value,
    super.near,
    super.filters,
    this.dwellMinutes,
    this.before,
    this.at,
  });

  final int? dwellMinutes;

  /// A deadline: be there *before* this. `HH:MM`.
  final String? before;

  /// A target: be there *around* this. `HH:MM`.
  ///
  /// Distinct from [before] on purpose. « Une halte à midi » is not « avant
  /// midi » — a lunch stop is placed where the driver will actually be at
  /// noon, while a deadline is a constraint to satisfy as early as possible.
  /// Collapsing them puts lunch ten minutes from home.
  final String? at;

  /// The time this stop is anchored to, whichever kind it is.
  String? get anchorTime => at ?? before;

  @override
  Map<String, dynamic> toJson() => {
    ...super.toJson(),
    if (dwellMinutes != null) 'dwell_min': dwellMinutes,
    if (before != null) 'before': before,
    if (at != null) 'at': at,
  };

  static Stop stopFromJson(Map<String, dynamic> json) {
    final place = Place.fromJson(json);
    return Stop(
      kind: place.kind,
      value: place.value,
      near: place.near,
      filters: place.filters,
      dwellMinutes: json['dwell_min'] as int?,
      before: json['before'] as String?,
      at: json['at'] as String?,
    );
  }
}

/// A constraint that makes a route *infeasible* rather than merely worse.
///
/// The hard/soft split is the one distinction that must not blur. An
/// unsatisfiable hard constraint is a reportable outcome — "you cannot reach
/// the parcel locker before 18:00" is the correct answer to a request, and a
/// GPS that silently returns an 18:20 arrival has failed.
sealed class HardConstraint {
  const HardConstraint();

  Map<String, dynamic> toJson();

  static HardConstraint? fromJson(Map<String, dynamic> json) {
    final value = json['value'];
    return switch (json['type']) {
      'arrive_before' => ArriveBefore(value as String),
      'depart_after' => DepartAfter(value as String),
      'avoid_tolls' => const AvoidTolls(),
      'avoid_highways' => const AvoidHighways(),
      'avoid_ferries' => const AvoidFerries(),
      'avoid_zfe' => AvoidZfe(value as String?),
      'vehicle_profile' => switch (VehicleProfile.tryParse(value as String?)) {
        final VehicleProfile p => VehicleProfileConstraint(p),
        null => null,
      },
      'battery_pct' => BatteryPercent((value as num).round()),
      'max_range_km' => MaxRangeKm((value as num).toDouble()),
      _ => null,
    };
  }
}

/// `HH:MM`, 24h, local.
class ArriveBefore extends HardConstraint {
  const ArriveBefore(this.time);
  final String time;
  @override
  Map<String, dynamic> toJson() => {'type': 'arrive_before', 'value': time};
}

/// When to leave.
///
/// Three accepted forms, and the third is why this exists: `HH:MM` (today),
/// `+Nmin` (relative), or a full `YYYY-MM-DDTHH:MM`. Without the last one
/// « demain matin » had nowhere to go and the model simply dropped it —
/// silently losing the only part of the request that fixes the whole trip in
/// time.
class DepartAfter extends HardConstraint {
  const DepartAfter(this.time);
  final String time;

  /// The absolute instant, when one was given.
  DateTime? get instant => DateTime.tryParse(time);
  @override
  Map<String, dynamic> toJson() => {'type': 'depart_after', 'value': time};
}

class AvoidTolls extends HardConstraint {
  const AvoidTolls();
  @override
  Map<String, dynamic> toJson() => {'type': 'avoid_tolls'};
}

class AvoidHighways extends HardConstraint {
  const AvoidHighways();
  @override
  Map<String, dynamic> toJson() => {'type': 'avoid_highways'};
}

class AvoidFerries extends HardConstraint {
  const AvoidFerries();
  @override
  Map<String, dynamic> toJson() => {'type': 'avoid_ferries'};
}

/// Unlike the other `avoid_*`, this one carries the zone or city name.
///
/// Spike C v1 learned this the hard way: a schema clause saying "`avoid_*` —
/// omit the value entirely" made all three models drop « de Marseille ».
class AvoidZfe extends HardConstraint {
  const AvoidZfe(this.zone);
  final String? zone;
  @override
  Map<String, dynamic> toJson() => {
    'type': 'avoid_zfe',
    if (zone != null) 'value': zone,
  };
}

class VehicleProfileConstraint extends HardConstraint {
  const VehicleProfileConstraint(this.profile);
  final VehicleProfile profile;
  @override
  Map<String, dynamic> toJson() => {
    'type': 'vehicle_profile',
    'value': profile.name,
  };
}

class BatteryPercent extends HardConstraint {
  const BatteryPercent(this.percent);
  final int percent;
  @override
  Map<String, dynamic> toJson() => {'type': 'battery_pct', 'value': percent};
}

class MaxRangeKm extends HardConstraint {
  const MaxRangeKm(this.km);
  final double km;
  @override
  Map<String, dynamic> toJson() => {'type': 'max_range_km', 'value': km};
}

/// The parsed meaning of one utterance.
class TripIntent {
  const TripIntent({
    this.reject = false,
    this.rejectReason,
    this.origin,
    this.destination,
    this.stops = const [],
    this.hard = const [],
    this.soft = const {},
  });

  /// True only when the utterance is not about a journey at all. A statement
  /// about vehicle state — battery, fuel, tiredness — is a constraint, not a
  /// rejection. A parser that never rejects will route you somewhere in
  /// response to « quel temps fait-il ? ».
  final bool reject;
  final RejectReason? rejectReason;

  /// `null` means the current location.
  final Place? origin;

  /// Three distinct states, which v0 conflated into two:
  ///
  /// - `null` — no journey requested; the utterance modifies the current trip.
  /// - [PlaceKind.unspecified] — journey requested, endpoint open.
  /// - anything else — a destination was named or described.
  final Place? destination;

  final List<Stop> stops;
  final List<HardConstraint> hard;
  final Map<SoftPreference, double> soft;

  /// True when a journey is being asked for, whether or not it has an endpoint.
  bool get requestsJourney =>
      !reject && (destination != null || stops.isNotEmpty);

  /// The same intent with different hard constraints.
  ///
  /// Exists so callers do not rebuild a TripIntent field by field to add one.
  /// A copy that lists seven fields is a copy that will list seven after an
  /// eighth is added — which is how a route once lost its manoeuvres and a
  /// plan lost singleCorridor.
  TripIntent withHard(List<HardConstraint> constraints) => TripIntent(
    reject: reject,
    rejectReason: rejectReason,
    origin: origin,
    destination: destination,
    stops: stops,
    hard: constraints,
    soft: soft,
  );

  /// The same intent with different stops. Same reasoning as [withHard]: a
  /// field-by-field copy is the bug that drops the field added next.
  TripIntent withStops(List<Stop> newStops) => TripIntent(
    reject: reject,
    rejectReason: rejectReason,
    origin: origin,
    destination: destination,
    stops: newStops,
    hard: hard,
    soft: soft,
  );

  Map<String, dynamic> toJson() => {
    'reject': reject,
    if (rejectReason != null) 'reject_reason': rejectReason!.wire,
    'origin': origin?.toJson(),
    'destination': destination?.toJson(),
    'stops': stops.map((s) => s.toJson()).toList(),
    'hard': hard.map((h) => h.toJson()).toList(),
    'soft': {for (final e in soft.entries) e.key.wire: e.value},
  };

  static TripIntent fromJson(Map<String, dynamic> json) {
    final soft = <SoftPreference, double>{};
    final rawSoft = json['soft'];
    if (rawSoft is Map) {
      for (final entry in rawSoft.entries) {
        final key = SoftPreference.tryParse(entry.key as String);
        final weight = entry.value;
        if (key != null && weight is num) soft[key] = weight.toDouble();
      }
    }

    return TripIntent(
      reject: json['reject'] == true,
      rejectReason: RejectReason.tryParse(json['reject_reason'] as String?),
      origin: json['origin'] is Map
          ? Place.fromJson((json['origin'] as Map).cast<String, dynamic>())
          : null,
      destination: json['destination'] is Map
          ? Place.fromJson((json['destination'] as Map).cast<String, dynamic>())
          : null,
      stops: [
        for (final s in (json['stops'] as List?) ?? const [])
          Stop.stopFromJson((s as Map).cast<String, dynamic>()),
      ],
      hard: [
        for (final h in (json['hard'] as List?) ?? const [])
          ?HardConstraint.fromJson((h as Map).cast<String, dynamic>()),
      ],
      soft: soft,
    );
  }

  @override
  String toString() =>
      'TripIntent(${reject ? 'reject' : 'dest=$destination'}'
      '${stops.isNotEmpty ? ', stops=$stops' : ''}'
      '${hard.isNotEmpty ? ', hard=${hard.length}' : ''}'
      '${soft.isNotEmpty ? ', soft=$soft' : ''})';
}
