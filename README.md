# Kartha

**The open source navigation copilot.**
*Tu parles. L'IA construit l'itinéraire.*

Un GPS calcule le chemin le plus rapide. Un humain, lui, veut parfois éviter les bouchons, trouver un
café avec parking, arriver avant une fermeture, recharger sa voiture, ou simplement rouler sur une
belle route. Kartha comprend l'intention, pas seulement la destination.

> **État : Phase 0 terminée, le code commence.** Les trois spikes de dérisquage ont répondu, et
> aucune décision d'architecture n'est plus en suspens. Le premier package —
> [`packages/core`](packages/core), le domaine en Dart pur — existe et passe ses tests. **Il n'y a pas
> encore d'application.**

## Ce que c'est

Une plateforme de navigation où l'IA n'est pas une fonctionnalité mais le cœur. L'utilisateur exprime
une intention — *« ramène-moi à la maison en évitant les bouchons »*, *« j'ai 20 % de batterie »*,
*« je dois récupérer un colis avant 18 h »* — et le système construit le trajet correspondant.

Le principe technique central : **le modèle analyse, il ne planifie pas.** Il traduit une phrase en
une intention typée et validée ; la génération et le classement des itinéraires sont du code
déterministe. C'est ce qui rend le résultat testable, auditable, et compatible avec de petits modèles
qui peuvent tourner localement.

## Documents

| | |
|---|---|
| [VISION.md](VISION.md) | Le produit visé, et pourquoi |
| [ARCHITECTURE.md](ARCHITECTURE.md) | La forme technique et le raisonnement derrière chaque décision |
| [ROADMAP.md](ROADMAP.md) | Les phases, chacune avec un critère de sortie observable |

## Ce qui est déjà mesuré

Les spikes de la Phase 0 existent pour remplacer les hypothèses par des chiffres. Deux sur trois sont
faits.

**[Spike B — moteur d'itinéraire](spikes/spike-b-valhalla/FINDINGS.md).** Valhalla auto-hébergé, dix
trajets réels × dix-huit jeux d'options. Le vocabulaire réellement exploitable se réduit à cinq
leviers, pas des dizaines. Deux surprises : le routage sensible à l'heure est **inerte** sans données
trafic, ce qui rend `arriveBefore` infaisable en l'état ; et l'itinéraire par défaut du moteur n'est
pas le plus rapide.

**[Spike C — analyse d'intention](spikes/spike-c-intent/FINDINGS.md).** 51 énoncés français, trois
modèles. Le schéma s'est révélé être le goulot d'étranglement, pas les modèles : après correction,
`gemma4:31b` passe de 73 % à **96 %**. Environ la moitié du gain est réelle, l'autre vient d'attentes
que nous avons nous-mêmes redéfinies — la distinction est documentée.

**[Spike A — cœur de navigation](spikes/spike-a-ferrostar/FINDINGS.md).** Ferrostar validé de bout en
bout contre notre propre Valhalla : 25 manœuvres sur 25, zéro faux positif hors-route sur 3 223
points. Le binding Dart est construit et mesuré — `flutter_rust_bridge` l'emporte avec **21,5 µs de
surcoût par point GPS**, l'état restant en Rust derrière un handle opaque. Restent la
cross-compilation, iOS et l'appareil réel : de la mise en œuvre, plus de la conception.

## Le code

[`packages/core`](packages/core) — le domaine en Dart pur, sans Flutter ni I/O. Contient `TripIntent`
v1 et son validateur. Le corpus des 51 énoncés du Spike C lui sert de suite de non-régression : si le
type Dart et le schéma du parser divergent, le test casse.

```bash
cd packages/core && dart test
```

**La CLI** — le pipeline complet sans téléphone :

```bash
source ~/.kartha-secrets
cd packages/cli
dart run bin/kartha.dart route "emmène-moi à Cassis en évitant l'autoroute"
```

```
intention   vers Place(named:Cassis), avoid_highways
destination Cassis, Bouches-du-Rhône, Provence-Alpes-Côte d'Azur, France

1 itinéraire(s) via valhalla  — un seul corridor possible
→ 23.2 km  23 min  sans péage  [default/primary]  score 1.00
```

Valhalla est préféré parce qu'il est gratuit et auto-hébergé ; TomTom n'est
sollicité que lorsque l'intention exige une capacité qui lui manque — en
pratique, une échéance.

## Principes

- **IA native** — l'intention est le point d'entrée, pas une surcouche
- **Open source** — chaque brique est remplaçable, aucun verrou propriétaire
- **Privacy first** — trois niveaux déclarés par fonctionnalité, du local au tiers, et le choix des
  modèles est contraint pour que le chemin vers le local reste ouvert
- **Extensible** — mais l'API de plugins ne sera écrite qu'une fois deux implémentations réelles
  existantes, pas avant

## Licence

[Apache 2.0](LICENSE). Elle porte une concession de brevet et convient à l'écosystème visé ; une
licence copyleft lui serait hostile.

Kartha n'est affilié à aucun fournisseur de cartographie, de routage ou de modèles cité dans ces
documents.

## Fournisseurs & conditions

Kartha orchestre des services tiers, chacun sous ses propres conditions. Tout déploiement doit s'y
conformer et afficher les attributions requises. La licence Apache-2.0 de Kartha **ne couvre pas** les
données, marques ou API de ces fournisseurs.

| Fournisseur | Usage dans Kartha | Conditions | Attribution requise |
| --- | --- | --- | --- |
| **OpenStreetMap** (via [OpenFreeMap](https://openfreemap.org)) | Fond de carte vectoriel | [ODbL](https://www.openstreetmap.org/copyright) | © OpenStreetMap contributors |
| **TomTom** | Itinéraire, trafic, recherche de lieux, fond de carte optionnel | [Developer Terms](https://developer.tomtom.com/terms-and-conditions) — clé par déploiement, **vérifier les clauses « service concurrent » et cache** | © TomTom |
| **Open-Meteo** | Pluie sur le parcours | [Terms](https://open-meteo.com/en/terms) (CC-BY, sans clé) | © Open-Meteo |
| **Ollama Cloud** | Analyse d'intention, briefing, réponses | [Terms](https://ollama.com/) — clé par déploiement | — |
| **Nominatim** (OSM) | Géocodage inverse | [Usage Policy](https://operations.osmfoundation.org/policies/nominatim/) (1 req/s, User-Agent) | © OpenStreetMap contributors |

Les clés API ne sont **jamais** committées : elles sont injectées au build via `--dart-define` ou
saisies dans l'app (voir Réglages → Clés API). Avant tout usage commercial ou diffusion large,
faites relire les conditions de chaque fournisseur — en particulier TomTom — par un conseil.

## Une exception assumée à l'ouverture

`arriveBefore` — « je dois être à Nice avant 14 h » — exige du trafic **prédit**, pas du live : il
faut savoir ce que sera la circulation pendant le trajet, pas ce qu'elle est maintenant. Valhalla sait
consommer ces profils, mais il n'existe plus de source ouverte pour les produire : le projet
[Open Traffic](https://github.com/opentraffic/otv2-platform), conçu exactement pour ça, est à
l'arrêt depuis 2017.

Kartha utilise donc **TomTom** pour cette seule fonctionnalité, via
[`packages/routing_tomtom`](packages/routing_tomtom). Les données ne sont pas redistribuables : chaque
déploiement doit apporter sa propre clé, et la fonctionnalité se désactive proprement sans elle. C'est
une entorse délibérée au principe « aucun verrou propriétaire », documentée ici plutôt que découverte
par un contributeur. Tout le reste de la navigation fonctionne sans aucune clé.

À terme, l'option ouverte est de construire nos propres profils de vitesse à partir des traces GPS des
utilisateurs — ce qu'ont fait les grands acteurs du secteur — et le `RoutingPort` est conçu pour que ce basculement soit un
changement de configuration.
