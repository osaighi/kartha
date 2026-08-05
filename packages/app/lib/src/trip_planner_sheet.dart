/// Plan a trip by arrival time, and ask to be reminded when to leave.
///
/// A real widget rather than a StatefulBuilder because it holds async state:
/// the travel time for the chosen arrival is fetched when the choice changes,
/// and both the result and the reminder button need it. A closure over a
/// builder could not keep that straight.
library;

import 'package:flutter/material.dart';
import 'package:kartha_core/kartha_core.dart' as k;

class TripPlannerSheet extends StatefulWidget {
  const TripPlannerSheet({
    super.key,
    required this.destinationLabel,
    required this.travelTime,
    required this.onNotify,
  });

  final String destinationLabel;

  /// Travel time to arrive by the given instant, or null if no route.
  final Future<Duration?> Function(DateTime arriveBy) travelTime;

  /// The driver asked to be reminded: departure instant and the arrival it
  /// serves. The parent schedules the alarm and closes the sheet.
  final void Function(DateTime departure, DateTime arrival) onNotify;

  @override
  State<TripPlannerSheet> createState() => _TripPlannerSheetState();
}

class _TripPlannerSheetState extends State<TripPlannerSheet> {
  late DateTime _day;
  late DateTime _selected;
  Duration? _duration;
  bool _loading = true;

  /// Whether the earliest-reachable auto-jump has already happened for the
  /// current day. A manual pick sets it so the driver's choice is not
  /// overridden even when it is too soon; a day change resets it.
  bool _autoAdjusted = false;

  bool get _isToday {
    final now = DateTime.now();
    return _day.year == now.year &&
        _day.month == now.month &&
        _day.day == now.day;
  }

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _day = DateTime(now.year, now.month, now.day);
    _selected = _slotsFor(_day).first;
    _load();
  }

  List<DateTime> _slotsFor(DateTime day) {
    final now = DateTime.now();
    final isToday =
        day.year == now.year && day.month == now.month && day.day == now.day;
    var t = isToday
        ? DateTime(
            day.year,
            day.month,
            day.day,
            now.hour,
          ).add(Duration(minutes: ((now.minute ~/ 15) + 1) * 15))
        : DateTime(day.year, day.month, day.day);
    final end = DateTime(day.year, day.month, day.day, 23, 59);
    final out = <DateTime>[];
    while (!t.isAfter(end)) {
      out.add(t);
      t = t.add(const Duration(minutes: 15));
    }
    return out;
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final target = _selected;
    final d = await widget.travelTime(target);
    // A newer selection may have landed while this was in flight; ignore a
    // stale answer rather than showing it against the wrong time.
    if (!mounted || target != _selected) return;

    // The default arrival was the next quarter hour, which for anything but
    // the shortest trip is already unreachable — "départ à 13:44" when it is
    // 14:00. On the first load of today, jump once to the earliest arrival the
    // trip can actually make, rounded up to a quarter hour, so the sheet opens
    // on a real option rather than a time in the past.
    if (d != null && _isToday && !_autoAdjusted) {
      final now = DateTime.now();
      final earliest = now.add(d + const Duration(minutes: 5));
      if (target.subtract(d).isBefore(now) && earliest.isBefore(_endOfDay)) {
        _autoAdjusted = true;
        final jumped = _ceilQuarter(earliest);
        if (jumped != target) {
          setState(() => _selected = jumped);
          await _load();
          return;
        }
      }
    }

    setState(() {
      _duration = d;
      _loading = false;
    });
  }

  DateTime get _endOfDay => DateTime(_day.year, _day.month, _day.day, 23, 45);

  DateTime _ceilQuarter(DateTime t) {
    final base = DateTime(t.year, t.month, t.day, t.hour);
    final q = ((t.minute + 14) ~/ 15) * 15;
    return base.add(Duration(minutes: q));
  }

  void _pick(DateTime slot) {
    // A deliberate choice, even an unreachable one, is respected: no auto-jump
    // over it, and the card says plainly if it cannot be made.
    _autoAdjusted = true;
    setState(() => _selected = slot);
    _load();
  }

  void _pickDay(DateTime day) {
    setState(() {
      _day = day;
      _selected = _slotsFor(day).first;
      _autoAdjusted = false;
    });
    _load();
  }

  static String _clock(DateTime t) => k.formatClock(t);

  static String _dayLabel(DateTime d) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final diff = DateTime(d.year, d.month, d.day).difference(today).inDays;
    if (diff == 0) return 'Aujourd\'hui';
    if (diff == 1) return 'Demain';
    const days = ['lun.', 'mar.', 'mer.', 'jeu.', 'ven.', 'sam.', 'dim.'];
    const months = [
      'janv.',
      'févr.',
      'mars',
      'avr.',
      'mai',
      'juin',
      'juil.',
      'août',
      'sept.',
      'oct.',
      'nov.',
      'déc.',
    ];
    return '${days[d.weekday - 1]} ${d.day} ${months[d.month - 1]}';
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final slots = _slotsFor(_day);
    final duration = _duration;
    final departure = duration == null ? null : _selected.subtract(duration);
    // Cannot be reminded to leave at a time already past.
    final canNotify = departure != null && departure.isAfter(now);
    // A departure already behind us: the chosen arrival cannot be made. Say so
    // rather than printing a past clock time as if it were a plan.
    final tooSoon = departure != null && !departure.isAfter(now);

    return Container(
      margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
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
          const Text(
            'Planifier un trajet',
            style: TextStyle(
              color: Colors.white,
              fontSize: 20,
              fontWeight: FontWeight.w700,
            ),
          ),
          Text(
            'Arrivée souhaitée à ${widget.destinationLabel}',
            style: const TextStyle(color: Colors.white54, fontSize: 13),
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white10,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _loading
                      ? '…'
                      : duration == null
                      ? 'Itinéraire indisponible'
                      : tooSoon
                      ? 'Trop tard'
                      : k.formatRemaining(duration),
                  style: TextStyle(
                    color: tooSoon ? const Color(0xFFF59E0B) : Colors.white,
                    fontSize: 26,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  _loading
                      ? 'Calcul…'
                      : departure == null
                      ? 'Réessayez'
                      : tooSoon
                      ? 'Il faudrait déjà être parti — choisissez plus tard'
                      : 'Départ à ${_clock(departure)} '
                            'pour arriver à ${_clock(_selected)}',
                  style: const TextStyle(color: Colors.white60, fontSize: 14),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            'Jour',
            style: TextStyle(color: Colors.white38, fontSize: 12),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (var i = 0; i < 7; i++)
                  Builder(
                    builder: (_) {
                      final d = DateTime(
                        now.year,
                        now.month,
                        now.day,
                      ).add(Duration(days: i));
                      final sel =
                          d.year == _day.year &&
                          d.month == _day.month &&
                          d.day == _day.day;
                      return Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                          label: Text(_dayLabel(d)),
                          selected: sel,
                          labelStyle: TextStyle(
                            color: sel ? Colors.white : Colors.white70,
                            fontWeight: FontWeight.w600,
                          ),
                          selectedColor: const Color(0xFF2563EB),
                          backgroundColor: const Color(0xFF1F2937),
                          side: BorderSide.none,
                          onSelected: (_) => _pickDay(d),
                        ),
                      );
                    },
                  ),
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ActionChip(
                    avatar: const Icon(
                      Icons.calendar_month,
                      size: 18,
                      color: Colors.white70,
                    ),
                    label: const Text('Autre date'),
                    labelStyle: const TextStyle(color: Colors.white70),
                    backgroundColor: const Color(0xFF1F2937),
                    side: BorderSide.none,
                    onPressed: () async {
                      final picked = await showDatePicker(
                        context: context,
                        initialDate: _day,
                        firstDate: DateTime(now.year, now.month, now.day),
                        lastDate: DateTime(
                          now.year,
                          now.month,
                          now.day,
                        ).add(const Duration(days: 30)),
                      );
                      if (picked != null) {
                        _pickDay(
                          DateTime(picked.year, picked.month, picked.day),
                        );
                      }
                    },
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          const Text(
            'Heure d\'arrivée',
            style: TextStyle(color: Colors.white38, fontSize: 12),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 46,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              itemCount: slots.length,
              itemBuilder: (_, i) {
                final slot = slots[i];
                final sel = slot == _selected;
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(_clock(slot)),
                    selected: sel,
                    labelStyle: TextStyle(
                      color: sel ? Colors.white : Colors.white70,
                      fontWeight: FontWeight.w600,
                    ),
                    selectedColor: const Color(0xFF2563EB),
                    backgroundColor: const Color(0xFF1F2937),
                    side: BorderSide.none,
                    onSelected: (_) => _pick(slot),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 14),
          SizedBox(
            height: 54,
            width: double.infinity,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF2563EB),
                disabledBackgroundColor: const Color(0xFF1F2937),
                textStyle: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                ),
              ),
              icon: const Icon(Icons.notifications_active, size: 22),
              label: Text(
                canNotify
                    ? 'Me prévenir à ${_clock(departure)}'
                    : 'Me prévenir au départ',
              ),
              onPressed: canNotify
                  ? () => widget.onNotify(departure, _selected)
                  : null,
            ),
          ),
        ],
      ),
    );
  }
}
