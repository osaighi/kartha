# Tester Kartha dans la voiture

## Installer

L'APK est signé, donc installable directement. Prends celui qui correspond à ton téléphone —
`arm64-v8a` pour tout appareil des huit dernières années.

```bash
adb install -r build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
```

Sans câble : copie le fichier sur le téléphone et ouvre-le, en autorisant l'installation de sources
inconnues pour le gestionnaire de fichiers.

Au premier lancement, accorde **la position** et **le micro**. Sans position, l'app ne sait pas d'où
tu pars ; sans micro, la commande vocale est muette mais le clavier fonctionne.

## Android Auto : le sideload ne marche pas, et ce n'est pas contournable

**Correction d'une erreur de la première version de ce document.** Elle disait d'activer « Sources
inconnues » dans les paramètres développeur d'Android Auto. C'est faux pour cette application, et la
[documentation officielle](https://developer.android.com/training/cars/testing) est sans ambiguïté :

> This setting applies to media, messaging notifications, and parked apps but **doesn't apply to apps
> built using the Android for Cars App Library**.

Kartha utilise cette bibliothèque. Un APK installé à la main **n'apparaîtra jamais** sur l'écran de la
voiture — ni la carte, ni même les templates. Aucun réglage ne change ça.

### La voie réelle : Internal App Sharing

Ce n'est pas la validation Play complète, et il n'y a **aucune revue**.

1. Crée un compte [Google Play Console](https://play.google.com/console) — 25 $ une seule fois
2. Va dans **Internal app sharing**, téléverse `kartha.apk`
3. Copie le lien généré, ouvre-le **sur le téléphone**, installe
4. L'app est alors une « source de confiance » et Android Auto l'accepte

Le canal de test interne fonctionne aussi, avec une revue légère.

### Garde l'app ouverte sur le téléphone

L'écran voiture et l'écran téléphone partagent le **même moteur Flutter** : c'est ce qui garantit
qu'ils affichent le même trajet plutôt que deux calculs qui divergent. La conséquence pratique est
qu'il faut lancer l'app sur le téléphone — au moins une fois, et la laisser vivre — pour que le
tableau de bord montre autre chose que son message d'attente.

Concrètement : branche le téléphone, ouvre Kartha, **puis** regarde l'écran de la voiture. Si tu
démarres depuis le seul écran voiture, tu verras « Dites votre destination sur le téléphone » et rien
d'autre, ce qui est exact mais peu utile.

### Sans compte Play : le Desktop Head Unit

Le [DHU](https://developer.android.com/training/cars/testing/dhu) simule un autoradio sur ton
ordinateur, via USB depuis le téléphone. L'interface se teste entièrement, la voiture pas.

## Configuration

Les clés sont compilées dans l'APK via `--dart-define`, donc rien de secret n'est dans le dépôt :

```bash
flutter build apk --release --split-per-abi \
  --dart-define=TOMTOM_KEY=… \
  --dart-define=OLLAMA_KEY=… \
  --dart-define=VALHALLA_URL=https://…   # optionnel
```

**Les deux fournisseurs ne se remplacent pas, ils se complètent.**

TomTom passe en premier et répond à tous les itinéraires ordinaires. Il est le seul à avoir le
trafic, donc lui seul permet `arriveBefore`, la détection d'incident et l'alerte accident. Un seul
moteur pour tous les trajets garde aussi les distances et les ETA cohérents d'un recalcul à l'autre.

Valhalla ne sert qu'en repli — et en pratique, uniquement au **contournement local**, parce qu'il est
le seul des deux à savoir exclure une zone. La sélection se fait sur les capacités déclarées, pas sur
des conditions en dur : une requête avec exclusion retombe automatiquement sur lui.

Le build de test pointe sur `valhalla1.openstreetmap.de`, le serveur de démonstration de FOSSGIS.
**C'est une ressource communautaire portée par des bénévoles, avec une politique d'usage
raisonnable.** Un testeur seul y a sa place ; une application distribuée, non. Le jour où l'APK
change de mains, il faut basculer sur [Stadia Maps](https://stadiamaps.com/pricing/) — 20 $/mois,
50 000 requêtes de routage, usage commercial autorisé — ou sur ton propre serveur. C'est un
changement de `--dart-define`, pas de code.

Sans `VALHALLA_URL`, tout fonctionne sauf le contournement, qui disparaît simplement de l'annonce
plutôt que d'être proposé sans pouvoir être honoré.

Sans clé, l'app se lance quand même et **dit ce qui lui manque** au lieu d'échouer en silence.

## Si ça ne marche pas

- **« Aucun fournisseur d'itinéraire »** — l'APK a été compilé sans `TOMTOM_KEY`.
- **La carte reste grise** — le style de démonstration MapLibre exige du réseau. Vérifie la connexion.
- **Rien ne se passe au micro** — la reconnaissance vocale hors-ligne n'est pas installée sur tous les
  téléphones. Teste au clavier pour isoler.
- **Kartha absent dans la voiture** — les cinq étapes ci-dessus, en entier. L'oubli classique est de
  ne pas débrancher/rebrancher après avoir coché « Sources inconnues ».

## Retour utile

Ce qui m'intéresse le plus après un vrai trajet : est-ce que l'annonce arrive **au bon moment** et
est-ce qu'elle est **assez courte** pour être comprise du premier coup en roulant. Le reste se
corrige facilement ; ces deux-là ne se jugent qu'au volant.
