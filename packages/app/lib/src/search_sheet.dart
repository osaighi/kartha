/// Where the driver picks a destination while parked.
///
/// Two paths, on purpose. Typing a name goes straight to the provider's
/// autocomplete — someone typing « Gare Saint-Charles » already knows what
/// they want, and sending that to a language model to be told it is a named
/// place spends latency to learn nothing. Speaking goes through the intent
/// parser, because « un café avec parking avant 18 h » is not a search query.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kartha_core/kartha_core.dart' as k;

class SearchResult {
  const SearchResult(this.label, this.position, {this.address});
  final String label;
  final k.LatLng position;

  /// The provider's freeform address, when the pick came from a suggestion.
  /// Carried so a recent can show it later without a second lookup.
  final String? address;
}

/// A past destination.
///
/// Two kinds in one list. A resolved place has coordinates and usually an
/// address, and tapping it goes straight back to that point. A spoken phrase
/// — « un café avec parking avant 18 h » — has neither and must be parsed
/// again, so [position] is null and the tap hands the words back to the model.
class Recent {
  const Recent({required this.label, this.address, this.position});

  final String label;
  final String? address;
  final k.LatLng? position;

  bool get isPlace => position != null;

  Map<String, dynamic> toJson() => {
    'label': label,
    if (address != null) 'address': address,
    if (position != null) 'lat': position!.lat,
    if (position != null) 'lng': position!.lng,
  };

  static Recent fromJson(Map<String, dynamic> j) => Recent(
    label: j['label'] as String,
    address: j['address'] as String?,
    position: j['lat'] == null
        ? null
        : k.LatLng((j['lat'] as num).toDouble(), (j['lng'] as num).toDouble()),
  );
}

class SearchSheet extends StatefulWidget {
  const SearchSheet({
    super.key,
    required this.suggest,
    required this.recents,
    required this.favourites,
    required this.nearby,
    required this.onSpeak,
    required this.onRecent,
  });

  final Future<List<k.Poi>> Function(String query) suggest;
  final List<Recent> recents;

  /// Label to position, for the saved places that exist.
  final Map<String, k.LatLng> favourites;

  /// Category search around the driver, for the one-tap shortcuts.
  ///
  /// Null means the position is unknown; an empty list means the search ran
  /// and found nothing. The sheet says something different for each, because
  /// "rien à proximité" is a lie when the app has no idea where you are.
  final Future<List<k.Poi>?> Function(String category) nearby;

  /// Hands control back for a spoken utterance, which needs the parser.
  final VoidCallback onSpeak;

  /// Re-runs a past utterance through the parser.
  ///
  /// A recent is a phrase, not a place — « un café avec parking avant 18 h »
  /// has no coordinates until it is parsed again — so it cannot be returned as
  /// a result and has to go back the way it came.
  final void Function(String utterance) onRecent;

  @override
  State<SearchSheet> createState() => _SearchSheetState();
}

class _SearchSheetState extends State<SearchSheet> {
  final _controller = TextEditingController();
  Timer? _debounce;
  List<k.Poi> _results = const [];
  bool _searching = false;
  String? _note;

  /// The handful worth a permanent button. a modern nav app leads with these because most
  /// unplanned stops are one of them, and typing « station-service » while
  /// parked at a pump is nobody's idea of a good time.
  static const _categories = <(String, String, IconData)>[
    ('fuel', 'Essence', Icons.local_gas_station),
    ('parking', 'Parking', Icons.local_parking),
    ('restaurant', 'Restaurant', Icons.restaurant),
    ('cafe', 'Café', Icons.local_cafe),
    ('ev_charger', 'Recharge', Icons.ev_station),
    ('supermarket', 'Courses', Icons.shopping_cart),
  ];

  Future<void> _byCategory(String category) async {
    setState(() {
      _searching = true;
      _note = null;
    });
    final found = await widget.nearby(category);
    if (!mounted) return;
    setState(() {
      _results = found ?? const [];
      _searching = false;
      _note = found == null
          ? 'Position inconnue, recherche impossible.'
          : found.isEmpty
          ? 'Rien trouvé à proximité.'
          : null;
    });
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    // Typing fires a request per keystroke without this, which burns quota and
    // returns answers for prefixes the driver has already moved past.
    _debounce?.cancel();
    if (value.trim().length < 3) {
      setState(() {
        _results = const [];
        _note = null;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 350), () async {
      setState(() => _searching = true);
      final found = await widget.suggest(value);
      if (mounted) {
        setState(() {
          _results = found;
          _searching = false;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: const BoxDecoration(
          color: Color(0xFF111827),
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _controller,
                    autofocus: true,
                    style: const TextStyle(color: Colors.white, fontSize: 20),
                    decoration: const InputDecoration(
                      hintText: 'Où allons-nous ?',
                      hintStyle: TextStyle(color: Colors.white38),
                      border: InputBorder.none,
                    ),
                    onChanged: _onChanged,
                  ),
                ),
                IconButton(
                  iconSize: 34,
                  icon: const Icon(Icons.mic, color: Colors.white),
                  onPressed: () {
                    Navigator.of(context).pop();
                    widget.onSpeak();
                  },
                ),
              ],
            ),
            const Divider(height: 20, color: Colors.white12),

            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  SizedBox(
                    height: 40,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      children: [
                        for (final (key, label, icon) in _categories)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ActionChip(
                              avatar: Icon(
                                icon,
                                size: 18,
                                color: Colors.white70,
                              ),
                              label: Text(
                                label,
                                style: const TextStyle(color: Colors.white),
                              ),
                              backgroundColor: const Color(0xFF1F2937),
                              side: BorderSide.none,
                              onPressed: () => _byCategory(key),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),

                  // Saved places, biggest targets on the screen: they are what most
                  // trips actually are.
                  if (widget.favourites.isNotEmpty)
                    Row(
                      children: [
                        for (final entry in widget.favourites.entries)
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: SizedBox(
                                height: 56,
                                child: FilledButton.icon(
                                  icon: Icon(
                                    entry.key == 'home'
                                        ? Icons.home
                                        : Icons.work,
                                  ),
                                  label: Text(
                                    entry.key == 'home' ? 'Maison' : 'Travail',
                                  ),
                                  onPressed: () => Navigator.of(context).pop(
                                    SearchResult(
                                      entry.key == 'home'
                                          ? 'Maison'
                                          : 'Travail',
                                      entry.value,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),

                  if (_note != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text(
                        _note!,
                        style: const TextStyle(color: Colors.white54),
                      ),
                    ),

                  if (_searching)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: LinearProgressIndicator(minHeight: 2),
                    ),

                  for (final poi in _results)
                    ListTile(
                      leading: const Icon(Icons.place, color: Colors.white54),
                      title: Text(
                        poi.name,
                        style: const TextStyle(color: Colors.white),
                      ),
                      subtitle: poi.address == null
                          ? null
                          : Text(
                              poi.address!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white38),
                            ),
                      onTap: () => Navigator.of(context).pop(
                        SearchResult(
                          poi.name,
                          poi.position,
                          address: poi.address,
                        ),
                      ),
                    ),

                  // Recents only while nothing has been typed: they are a
                  // shortcut, not a competing answer.
                  if (_results.isEmpty && !_searching)
                    for (final r in widget.recents)
                      ListTile(
                        leading: const Icon(
                          Icons.history,
                          color: Colors.white38,
                        ),
                        title: Text(
                          r.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white70),
                        ),
                        // The address, as in the big map apps — a name alone does
                        // not distinguish two towns that share it.
                        subtitle: r.address == null
                            ? null
                            : Text(
                                r.address!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white38),
                              ),
                        onTap: () {
                          // A resolved place goes back as a result and gets the
                          // place card; a phrase goes back through the parser.
                          if (r.isPlace) {
                            Navigator.of(context).pop(
                              SearchResult(
                                r.label,
                                r.position!,
                                address: r.address,
                              ),
                            );
                          } else {
                            Navigator.of(context).pop();
                            widget.onRecent(r.label);
                          }
                        },
                      ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
