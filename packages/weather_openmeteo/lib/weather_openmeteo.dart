/// Precipitation along a route, via Open-Meteo.
///
/// Open-Meteo is free, keyless and run in the EU — the same "open European
/// stack" the rest of the app leans on. It answers the one weather question a
/// driver actually has at the wheel: is it going to rain on the road ahead, and
/// roughly when. Not a full forecast, not a widget — a single honest flag.
///
/// The whole route is queried in ONE request: Open-Meteo takes comma-separated
/// coordinate lists and returns a result per point, so sampling ten points down
/// the corridor costs one round trip rather than ten.
library;

import 'dart:convert';
import 'dart:io';

import 'package:kartha_core/kartha_core.dart';

/// Rain expected at a point on the route, at the time the driver reaches it.
class RainAhead {
  const RainAhead({
    required this.where,
    required this.when,
    required this.millimetres,
  });

  final LatLng where;
  final DateTime when;

  /// Precipitation for the 15-minute bucket, in millimetres.
  final double millimetres;
}

class Meteo {
  Meteo({Uri? baseUrl, HttpClient? client})
    : baseUrl = baseUrl ?? Uri.parse('https://api.open-meteo.com'),
      _client = (client ?? HttpClient())
        ..connectionTimeout = const Duration(seconds: 10);

  final Uri baseUrl;
  final HttpClient _client;

  /// Above this, a 15-minute bucket counts as rain worth warning about. Below
  /// it is drizzle the wipers handle without anyone needing to be told.
  static const _thresholdMm = 0.3;

  /// The soonest point in [samples] expected to see rain when the driver gets
  /// there, or null if the road ahead is dry. Each sample is a point on the
  /// route paired with the time the driver will reach it.
  ///
  /// Returns null on any failure — a weather lookup that does not answer must
  /// never hold up a departure.
  Future<RainAhead?> precipitationAhead(
    List<(LatLng point, DateTime when)> samples,
  ) async {
    if (samples.isEmpty) return null;
    try {
      final lats = samples.map((s) => s.$1.lat.toStringAsFixed(3)).join(',');
      final lngs = samples.map((s) => s.$1.lng.toStringAsFixed(3)).join(',');
      final uri = baseUrl.resolve('/v1/forecast').replace(
        queryParameters: {
          'latitude': lats,
          'longitude': lngs,
          'minutely_15': 'precipitation',
          'timeformat': 'unixtime',
          'forecast_days': '1',
        },
      );
      final req = await _client.getUrl(uri);
      final res = await req.close().timeout(const Duration(seconds: 12));
      if (res.statusCode != 200) return null;
      final body = await res
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 12));
      final decoded = jsonDecode(body);

      // One location comes back as an object, several as an array. Normalise.
      final results = decoded is List
          ? decoded.cast<Map<String, dynamic>>()
          : [decoded as Map<String, dynamic>];

      RainAhead? soonest;
      for (var i = 0; i < samples.length && i < results.length; i++) {
        final block = results[i]['minutely_15'];
        if (block is! Map) continue;
        final times = (block['time'] as List?)?.cast<num>();
        final precip = (block['precipitation'] as List?);
        if (times == null || precip == null) continue;

        final target = samples[i].$2.millisecondsSinceEpoch ~/ 1000;
        // Nearest 15-minute bucket to the arrival time at this point.
        var bestIdx = -1;
        var bestGap = 1 << 62;
        for (var t = 0; t < times.length; t++) {
          final gap = (times[t].toInt() - target).abs();
          if (gap < bestGap) {
            bestGap = gap;
            bestIdx = t;
          }
        }
        if (bestIdx < 0 || bestIdx >= precip.length) continue;
        // Bucket must actually be near the arrival time (within ~20 min), not
        // just the closest one in a short forecast.
        if (bestGap > 20 * 60) continue;
        final mm = (precip[bestIdx] as num?)?.toDouble() ?? 0;
        if (mm < _thresholdMm) continue;

        final hit = RainAhead(
          where: samples[i].$1,
          when: samples[i].$2,
          millimetres: mm,
        );
        if (soonest == null || hit.when.isBefore(soonest.when)) soonest = hit;
      }
      return soonest;
    } catch (_) {
      return null;
    }
  }

  void close() => _client.close(force: true);
}
