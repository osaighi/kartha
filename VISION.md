# Kartha — Product Vision v2

> **Tagline** — The open source navigation copilot. *Tu parles. L'IA construit l'itinéraire.*
>
> **Devise du projet** — *Don't build another GPS. Build the navigation platform everyone else will build on.*

> **Note sur le nom.** *Kartha* est un terme coiné sur la racine « carte », sans collision trouvée sur
> `pub.dev`, npm, ni en tant que marque logicielle. L'emphase IA vit dans le positionnement plutôt que
> dans le nom : un produit dont l'IA est le cœur n'a pas besoin de le crier, et un nom « IA » vieillit
> vite. Une clearance complète reste à faire par un avocat avant tout dépôt.

## Vision

Le GPS n'a pratiquement pas évolué depuis 15 ans. Aujourd'hui, une application GPS calcule un
itinéraire, annonce quelques instructions et affiche les ralentissements. Demain, un GPS devrait
être un véritable copilote intelligent.

Notre objectif n'est pas de créer un énième GPS. Notre objectif est de créer le système
d'exploitation open source de la navigation assistée par IA.

## Mission

Construire la plateforme de navigation que les développeurs, les chercheurs, les entreprises et la
communauté pourront enrichir pendant des années. Le projet doit devenir le Linux de la navigation.

## Les principes

### IA native

L'IA n'est pas une fonctionnalité. L'IA est le cœur du produit. Toutes les décisions peuvent être
enrichies par un agent intelligent.

### Open Source

Toutes les briques sont interchangeables. Aucun verrou propriétaire. Une API publique. Une
architecture documentée.

### Privacy First

Les données appartiennent à l'utilisateur. Les traitements locaux sont privilégiés. Les modèles IA
locaux (Ollama, Mistral, Llama, Gemma…) sont supportés. Le cloud reste optionnel.

### Extensible

Tout est un plugin : cartographie, navigation, recherche, voix, IA, trafic, communauté.

## Le problème

Les GPS actuels répondent à une seule question : *quel est le chemin le plus rapide ?*

Mais un humain ne conduit pas uniquement pour aller vite. Il veut parfois :

- économiser du carburant
- éviter les routes stressantes
- découvrir des endroits
- recharger son véhicule
- faire une pause
- éviter la pluie
- profiter du paysage
- arriver avant la fermeture d'un magasin
- récupérer un colis sur la route

Le GPS ne comprend pas ces intentions. L'IA, oui.

## La vision IA

L'utilisateur ne programme plus un itinéraire. Il exprime une intention :

- « Ramène-moi à la maison en évitant les bouchons. »
- « Je veux un café avec parking. »
- « Fais-moi découvrir une belle route. »
- « J'ai seulement 20 % de batterie. »
- « Je dois récupérer un colis avant 18 h. »
- « Je préfère rouler de nuit. »
- « Évite les routes dangereuses. »
- « Je veux passer devant un supermarché. »

L'IA construit ensuite le meilleur trajet.

## Les agents IA

Le projet peut accueillir plusieurs agents spécialisés.

| Agent | Rôle |
| --- | --- |
| **Route Agent** | Optimise les trajets. Analyse le trafic. Compare plusieurs stratégies. |
| **Travel Agent** | Prépare un road trip. Trouve les hôtels. Calcule les pauses. Ajoute des visites. |
| **EV Agent** | Optimise la recharge. Choisit les bornes. Évite les files d'attente. Prédit la consommation. |
| **Safety Agent** | Analyse les zones accidentogènes, routes fermées, météo, visibilité, fatigue. |
| **City Agent** | Connaît la ville : restaurants, stations-service, parking, bornes, zones ZFE. |
| **Voice Agent** | Conversation naturelle. Mode mains libres. Contexte permanent. |

## Plugins

Le projet doit être entièrement extensible. Exemples : Tesla, Renault, BMW, Garmin, météo, camping,
randonnée, moto, poids lourd, taxi, Uber, vélo, covoiturage, livraison, tourisme, photographie,
geocaching.

## API

L'ensemble de la plateforme doit être pilotable par API :

- Navigation API
- Search API
- Maps API
- Traffic API
- Community API
- LLM API
- Voice API
- Plugin API
- Telemetry API

## Marketplace

Chaque plugin peut être publié : installation en un clic, versioning, notation, documentation.

## Communauté

Signalement d'accidents, routes fermées, travaux, danger, objets sur la route, météo, recharge
occupée, parking libre.

Chaque événement est vérifié. Les abus sont limités par un système de réputation.

## Données

Architecture multi-provider : OpenStreetMap, MapLibre, GraphHopper, Valhalla, HERE, TomTom, Google
(lorsque la licence le permet). Chaque fournisseur peut être remplacé.

## IA compatible

OpenAI, Anthropic, Gemini, Mistral, Ollama, Llama, Gemma, DeepSeek — tous via une interface commune.

## Voix

Voix natives Android, voix natives iOS, OpenAI, ElevenLabs, Azure, Google Cloud. Mode hors ligne
privilégié.

## CarPlay

Support natif : navigation, recherche, conversation IA, notifications adaptées à la conduite.

## Android Auto

Support natif. Même architecture que CarPlay. Aucune logique métier dupliquée.

## Vision long terme

L'application n'est plus un GPS. Elle devient un copilote. Demain, elle pourra :

- comprendre le calendrier
- proposer de partir plus tôt
- anticiper les embouteillages
- réserver une recharge
- réserver un parking
- réserver un restaurant
- prévenir un retard
- adapter automatiquement le trajet

L'utilisateur parle. L'IA agit.

## Différenciation

Nous ne voulons pas battre les GPS actuels sur leurs propres règles. Nous voulons inventer la génération
suivante. Le produit ne cherche pas seulement le meilleur itinéraire — il comprend le contexte, les
préférences et les objectifs de l'utilisateur.
