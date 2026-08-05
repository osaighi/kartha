# Spike A (partiel) — le cœur Ferrostar

Exécuté le 2026-07-30 sur la machine de développement Linux. Ferrostar 0.53.0, Rust 1.97.1.
Harnais dans [`rust/`](rust/), reproduction plus bas.

**Résultat : le cœur de navigation fonctionne, piloté par notre propre serveur Valhalla.
25 manœuvres sur 25 franchies, arrivée détectée, zéro faux positif hors-route sur 3 223 points.
Le binding Flutter, lui, reste entièrement à faire.**

---

## Ce que ce spike prouve — et ce qu'il ne prouve pas

Spike A tel que défini dans la [feuille de route](../../ROADMAP.md) demande de valider le shim
`flutter_rust_bridge` sur un Android et un iPhone physiques. Cette machine n'a ni NDK, ni macOS, ni
appareil. Le spike a donc été découpé, et c'est la moitié la plus informative qui a été traitée.

| Question | Statut |
|---|---|
| Ferrostar compile-t-il, et à quel coût ? | ✅ **2 min 02 s**, pic RSS **376 Mo** |
| `default-features = false` évite-t-il uniffi ? | ✅ oui — frb génère sa propre FFI |
| Ferrostar sait-il lire un itinéraire de *notre* Valhalla ? | ✅ via le format OSRM |
| La machine à états avance-t-elle jusqu'à l'arrivée ? | ✅ 25/25 manœuvres |
| Y a-t-il des faux positifs hors-route ? | ✅ **0** sur 3 223 points |
| La détection hors-route fonctionne-t-elle ? | ✅ avec **un tick de retard** (§3) |
| L'API est-elle exposable proprement en Dart ? | ✅ pure, sans état interne (§4) |
| Le shim `flutter_rust_bridge` compile-t-il ? | ❌ **non testé** |
| Cross-compilation NDK Android | ❌ non testé |
| Build iOS | ❌ impossible ici (exige macOS) |
| Comportement sur appareil réel | ❌ impossible ici |

Le risque résiduel n'est donc plus « est-ce que Ferrostar fait le travail » — la réponse est oui —
mais « est-ce que la couche FFI et la cross-compilation tiennent ». C'est un risque d'ingénierie
connu, pas un risque de conception.

## 1. La chaîne complète tourne

L'enchaînement testé est exactement celui du produit :

```
Valhalla (Spike B)  ->  format OSRM  ->  OsrmResponseParser  ->  Route
                                                                  |
                          simulation GPS le long du tracé  <------+
                                       |
                                       v
                             NavigationController  ->  TripState
```

Sur Marseille Vieux-Port → Cassis, itinéraire réel servi par notre propre serveur :

```
route parsed      : 26.39 km, 26.9 min, 25 steps, 1176 geometry points
initial state     : 25 steps remaining
ticks simulated   : 3223
maneuvers advanced: 25 of 25
spurious off-route: 0
arrival reached   : true
```

Deux choses valent d'être notées. D'abord, **Valhalla sait servir du OSRM** (`"format": "osrm"`), ce
qui évite d'écrire un parser : le seul `RouteResponseParser` implémenté dans Ferrostar est celui
d'OSRM, et il ingère notre sortie sans adaptation. Ensuite, **zéro faux positif** sur 3 223 mises à
jour : la détection de déviation ne se déclenche pas par accident sur une trace propre, ce qui est la
qualité qu'on ne peut pas mesurer autrement qu'en la mesurant.

## 2. Coût de compilation

| | |
|---|---|
| Compilation à froid, `-j1` | **2 min 02 s** |
| Pic mémoire (RSS max) | **376 Mo** |
| Sortie disque | ~1,5 Go (`target/`) |

Confortable même sur une machine contrainte — ce spike a tourné avec moins de 2 Go de RAM
disponible. La compilation Rust n'est pas l'obstacle qu'on pouvait craindre.

## 3. La détection hors-route a un tick de retard

Le premier essai a conclu à un échec : position décalée de 200 m, `NoDeviation`. Puis de 500 m, puis
de **10 km** — toujours `NoDeviation`. Un seuil mal réglé n'explique pas ça.

La cause est dans `update_user_location` :

```rust
let deviation = self.config.route_deviation_tracking
    .check_route_deviation(&self.route, &state.trip_state());
```

La déviation est calculée à partir de **l'état précédent**, pas de la position qui vient d'être
fournie. Elle reflète donc toujours le point d'avant. En envoyant deux fois la même position
hors-route, le comportement attendu apparaît :

| écart imposé | tick 1 | tick 2 |
|---|---|---|
| +50 m | `NoDeviation` | `NoDeviation` — 43 m perpendiculaire, sous le seuil de 50 m : correct |
| +100 m | `NoDeviation` | `Deviation` — 85,9 m |
| +200 m | `NoDeviation` | `Deviation` — 172,1 m |
| +500 m | `NoDeviation` | `Deviation` — 452,7 m |

Les distances mesurées valent ~86 % de l'écart imposé, ce qui est cohérent : le décalage est imposé
plein est tandis que le tracé est oblique, donc la distance perpendiculaire est plus courte.

**Conséquences produit.** Le hors-route est signalé avec un cycle de retard, soit typiquement ~1 s à
1 Hz. Acceptable, mais à connaître : le recalcul d'itinéraire hérite de ce retard, et un test
d'intégration naïf conclurait que la détection est cassée. C'est exactement la conclusion qu'on a
faillu tirer.

À vérifier plus tard : si la fréquence GPS chute (tunnel, canyon urbain), un « tick » peut durer
plusieurs secondes. Le retard n'est pas borné en temps, seulement en nombre de mises à jour.

## 4. L'API se prête bien à une frontière FFI

Point important pour la suite, et pas acquis d'avance : `NavigationController` est documenté comme
*« a pure type (no interior mutability) »*. Le contrat est

```rust
fn update_user_location(&self, location: UserLocation, state: NavState) -> NavState
```

L'état est passé et rendu explicitement, jamais conservé dans le contrôleur. C'est le cas le plus
simple à faire passer par une FFI : pas d'objet mutable partagé entre Rust et Dart, pas de
synchronisation, pas de cycle de vie à gérer. La contrepartie est que **le côté Dart devient
responsable de conserver le `NavState`** — ce qui doit être une décision consciente dans le
`nav_ferrostar` package, pas un accident.

## 5. Reproduire

```bash
# 1. Valhalla doit tourner (voir Spike B)
curl -s http://localhost:8002/route -H 'Content-Type: application/json' \
  -d '{"locations":[{"lat":43.2951,"lon":5.3745},{"lat":43.2148,"lon":5.5387}],
       "costing":"auto","format":"osrm"}' -o rust/marseille-cassis.osrm.json

# 2. Rejouer
cd rust && CARGO_BUILD_JOBS=1 cargo run -- marseille-cassis.osrm.json
```

Sortie attendue : `RESULT: PASS`, code de sortie 0. Le harnais échoue s'il manque une manœuvre, s'il
n'atteint pas l'arrivée, s'il produit un faux positif hors-route, ou si la déviation ne se déclenche
jamais.

## 6. Le binding Dart fonctionne, et la FFI ne coûte rien

Fait dans la foulée : `flutter_rust_bridge` 2.12.0 (stable, pas la beta), Dart SDK 3.12.2 autonome,
bindings générés depuis le shim [`frb/rust`](frb/rust/src/api/nav.rs), banc de mesure en
[Dart](frb/dart/bin/bench.dart). La navigation complète tourne **depuis Dart** : arrivée atteinte,
zéro faux positif hors-route.

### Conception retenue : l'état reste en Rust

Ferrostar expose un contrat pur `(location, state) -> state`. Le binding évident donnerait donc le
`NavState` à Dart et le reprendrait à chaque tick — sauf que `NavState` transporte la géométrie
restante de l'itinéraire. On paierait la sérialisation du reste du trajet **à chaque point GPS**.

Le shim garde donc la session côté Rust derrière un handle opaque (`#[frb(opaque)]`), et ne fait
traverser qu'un DTO de taille fixe : distance à la prochaine manœuvre, distance et durée restantes,
position recalée, drapeau hors-route, instruction visuelle.

C'est précisément ce que les platform channels **ne permettent pas** : leur codec sérialise tout ce
qui traverse, il n'y a pas de notion de handle opaque. La comparaison est donc tranchée par la
conception autant que par les chiffres.

### Mesures — 3 226 ticks sur le trajet Marseille → Cassis

| | µs/tick | surcoût FFI |
|---|---:|---:|
| Boucle entièrement en Rust (référence) | 84,8 | — |
| Dart, appels **asynchrones** (défaut frb) | 622,7 | **+537,9** |
| Dart, appels **`#[frb(sync)]`** | **106,3** | **+21,5** |

**Le mode synchrone est 5,9× plus rapide par tick.** Par défaut, frb exécute chaque appel sur un
thread worker ; pour un appel aussi court, ce transfert domine complètement le travail utile. Marqué
`sync`, l'appel s'exécute sur l'isolate appelant et le surcoût tombe à **21,5 µs**.

Rapporté à la réalité : un point GPS arrive environ une fois par seconde, donc 21,5 µs représentent
**0,002 %** du budget disponible. Même les 538 µs du mode asynchrone n'en consomment que 0,06 %. La
FFI n'est pas un sujet de performance — mais le facteur 6 est gratuit, donc autant le prendre.

### Conséquences pour `nav_ferrostar`

1. **`flutter_rust_bridge`, pas les platform channels.** Un cœur Rust, une API Dart, aucune logique
   dupliquée — ce que le vision exige — et les surfaces CarPlay/Android Auto pourront lier le *même*
   crate via UniFFI.
2. **Marquer `sync` les appels du chemin chaud** (le tick GPS). Garder l'asynchrone pour ce qui est
   réellement long : parsing d'itinéraire, recalcul.
3. **Ne jamais faire traverser `NavState`.** Le handle opaque n'est pas une optimisation, c'est la
   décision structurante. C'est aussi ce qui répond à la réserve notée en §4 : le côté Dart ne
   détient pas l'état, il détient une poignée vers lui.

### Mise en place, pour mémoire

Le chemin n'est pas totalement lisse et vaut d'être documenté : `frb` exige `cargo-expand` **et** un
toolchain nightly (pour l'expansion de macros), un vrai package Dart avec `pubspec.yaml` avant même
de générer, et `ExternalLibrary` n'est pas exporté par le point d'entrée public du package — il faut
importer `package:flutter_rust_bridge/src/platform_types/_io.dart`, ce qui est un chemin privé. À
encapsuler dans `nav_ferrostar` plutôt que de le laisser fuiter dans l'application.

## Ce qui reste à faire pour clore Spike A

1. ~~**Le shim `flutter_rust_bridge`**~~ — **fait, voir §6.** frb l'emporte, surcoût 21,5 µs/tick.
2. **Cross-compilation Android** — installer le NDK et viser `aarch64-linux-android`. Rien
   n'indique de difficulté particulière, mais ce n'est pas mesuré.
3. **iOS** — exige une machine macOS. Aucun contournement.
4. **Appareil réel** — le seul moyen de valider avec un GPS bruité, des tunnels, une mise en veille
   et un budget batterie. C'est là que se logent les surprises restantes.

La décision d'architecture, elle, est prise : **frb**, état opaque côté Rust, appels `sync` sur le
chemin chaud. Ce qui reste est de la mise en œuvre sur des plateformes cibles, pas un choix de
conception ([ARCHITECTURE.md §5](../../ARCHITECTURE.md)).
