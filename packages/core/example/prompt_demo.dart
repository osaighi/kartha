import 'package:kartha_core/kartha_core.dart';

void main() {
  const accident = RouteIncident(
    kind: IncidentKind.accident,
    fromIndex: 780,
    toIndex: 795,
    delay: Duration(minutes: 14),
    effectiveSpeedKmh: 6,
  );
  final blocked = RouteCandidate(
    distanceMetres: 31000, duration: const Duration(minutes: 46),
    geometry: const [LatLng(48.85, 2.35), LatLng(48.86, 2.36), LatLng(48.87, 2.37)],
    incidents: const [accident], label: 'principal',
  );
  final detour = RouteCandidate(
    distanceMetres: 38000, duration: const Duration(minutes: 41),
    geometry: const [LatLng(48.85, 2.35), LatLng(48.88, 2.30), LatLng(48.87, 2.37)],
    label: 'alternatif',
  );

  final plan = Plan(provider: 'tomtom', routes: [
    ScoredRoute(candidate: blocked, total: 1, breakdown: const {}),
    ScoredRoute(candidate: detour, total: .8, breakdown: const {}),
  ]);

  final warning = warningFor(plan)!;
  final prompt = driverPrompt(warning, localBypassAvailable: true);

  print('🔊  ${prompt.spoken}\n');
  for (final c in prompt.choices) {
    final d = c.option.estimatedArrivalDelta.inMinutes;
    print('    ┌──────────────────┐');
    print('    │ ${c.button.padRight(16)} │  ${d >= 0 ? "+" : ""}$d min');
    print('    └──────────────────┘');
  }
  print('\n    ou à la voix :');
  for (final said in ['vas-y continue', 'non on contourne', 'prends le grand détour', 'euh attends']) {
    final hit = prompt.interpret(said);
    print('      « $said » → ${hit?.button ?? "rien décidé, les boutons restent"}');
  }
}
