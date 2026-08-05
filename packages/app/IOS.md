# iOS — état

L'app **cible** iOS : le dossier `ios/` est généré, les permissions sont
déclarées dans `Info.plist` (position, micro, reconnaissance vocale) et les
modes d'arrière-plan (`location`, `audio`) sont là pour que le guidage
continue écran verrouillé et que la voix parle en tâche de fond.

**Ce qui n'a pas pu être vérifié ici :** cette machine n'a ni macOS ni Xcode,
donc rien de ce dossier n'a été compilé. Il faut un Mac pour `flutter build ios`.

## Ce qui devrait marcher tel quel sur iPhone
Interface de conduite, carte (maplibre_gl), routage, position (geolocator),
synthèse et reconnaissance vocales (flutter_tts, speech_to_text) — tous ces
plugins gèrent iOS.

## Ce qui manque sur iOS, et pourquoi
Les canaux natifs sont écrits en **Kotlin pour Android uniquement**. Le Dart
les enveloppe dans des `try/catch`, donc ils ne planteront pas — ils ne feront
rien tant que l'équivalent Swift n'existe pas :

- **Ducking audio** — à réimplémenter avec `AVAudioSession`.
- **Notification de manœuvre / topo sur l'écran verrouillé** — `UNUserNotifications`.
- **Rappel de départ** (l'alarme) — `UNTimeIntervalNotificationTrigger` plutôt
  qu'`AlarmManager`.
- **Partage d'ETA** — `UIActivityViewController`.
- **Android Auto → CarPlay** — surface entièrement distincte, framework Apple,
  approbation `com.apple.developer.carplay-maps` requise.

Autrement dit : l'app **tourne** sur iPhone, mais sans ses extras natifs tant
que la couche Swift n'est pas écrite sur un Mac.
