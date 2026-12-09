# rSonos

Relais AirPlay pour enceintes Sonos : application **macOS** (SwiftUI, macOS 26+, sans dépendance externe) qui vit
dans la barre des menus. Chaque groupe Sonos du réseau apparaît dans le menu AirPlay des appareils Apple sous le nom
« *Groupe* (rSonos) » ; ce qu'on y lit sort sur le groupe correspondant.

- Bundle : `com.epalzeolithe.rSonos` — projet `rSonos.xcodeproj`, schéma `rSonos`.
- Interface en français, numéro de build affiché dans le panneau, les réglages et la page web.
- Page de contrôle sur le réseau local : `http://<nom-du-mac>.local:7580` (sans mot de passe, désactivable).

## À savoir avant de s'en servir

Les Era 100 et One SL gèrent **nativement AirPlay 2** et apparaissent déjà dans le menu AirPlay. Pour la seule
qualité et la synchronisation, aucun relais ne fait mieux que cette liaison directe. rSonos sert quand on veut
passer par le Mac : AirPlay 1, contrôle centralisé et page web, volume plafonné, réglage de la latence.

## Les modes, par groupe

| Mode | Entrée | Sortie vers Sonos | Qualité | Latence ajoutée (mesurée) |
|---|---|---|---|---|
| **AirPlay 1** (par défaut) | RAOP, ALAC | flux HTTP **WAV** | 16 bits / 44,1 kHz sans perte | ≈ 0,5 s |
| **AirPlay 2** | AirPlay 2 « buffered » (AAC) | AirPlay 2 direct | AAC de l'appareil, sans réencodage destructif | réglage 2 s |
| **Hybride** | RAOP, ALAC | AirPlay 2 direct | sans perte | réglage 2 s |

La latence « mesurée » du mode AirPlay 1 est l'écart entre l'envoi du son et la position annoncée par l'enceinte :
ce n'est pas une mesure acoustique. En AirPlay 2 et Hybride, la connexion à l'enceinte prend en plus 1,6 à 5 s au
début de la première lecture. La session reste ensuite ouverte 5 minutes (l'enceinte affiche
AirPlay en pause) : les lectures suivantes démarrent sans cette attente.

Pourquoi un flux WAV et pas du MP3 : sur Era 100 / One SL (logiciel 98.1), un flux MP3 « radio »
(`x-rincon-mp3radio`) est joué environ 5 s après réception, un flux FLAC environ 7 s, un flux WAV `http://`
moins de 0,5 s.

### Pause, titre, pochette, volume

- Le volume de l'appareil (-30…0 dB) pilote le volume du groupe Sonos (0 à « Volume maximal »).
- AirPlay 1 : l'app Sonos reçoit titre, artiste et pochette au démarrage du flux. À un changement de piste manuel,
  le flux est relancé pour les actualiser (option) ; à un enchaînement automatique, l'app Sonos garde l'ancien titre.
- AirPlay 2 et Hybride : titre, artiste et pochette sont mis à jour sans coupure.
- Une pause de plus de 1,2 s arrête l'enceinte en AirPlay 1. Une pause demandée sur l'enceinte est renvoyée à
  l'appareil (télécommande DACP).

## Compilation

Le projet Xcode est généré par [XcodeGen](https://github.com/yonaskolb/XcodeGen) depuis `project.yml` :

```sh
xcodegen generate
xcodebuild -project rSonos.xcodeproj -scheme rSonos -configuration Release -derivedDataPath build build
open build/Build/Products/Release/rSonos.app
```

Le numéro de build augmente quand les sources changent (`Scripts/build-number.sh`, état local dans `.build-number`).
L'icône est générée par `swift Scripts/make-icon.swift`.

Au premier lancement, macOS demande l'accès au **réseau local** : il faut l'accepter.

Ports : RTSP 7500+n et flux 7600+n (un couple par groupe), page web 7580, horloge PTP UDP 319/320.

## Essais sans iPhone

Les deux outils jouent une tonalité **sur les vraies enceintes** : vérifier qu'elles sont libres.

```sh
# AirPlay 1 (modes AirPlay 1 et Hybride) ; --pause, --skip
python3 Scripts/test_raop.py 7500 --seconds 8 --db -28

# AirPlay 2
swiftc -O -o /tmp/test_airplay2 rSonos/AirPlay2/SRP.swift rSonos/AirPlay2/HAPPairing.swift Scripts/test_airplay2.swift
DUREE=8 /tmp/test_airplay2 127.0.0.1 7500 --aac --skip
```

Le mode d'un groupe peut être imposé au lancement :
`rSonos.app/Contents/MacOS/rSonos -mode.<UUID du coordinateur> airplay1|airplay2|hybrid`.

## Limites

- Pas de FairPlay réel, pas de PTP côté réception : pas de synchronisation fine avec d'autres enceintes AirPlay.
- Le Sonos se base sur l'horloge du Mac : en AirPlay 1, la dérive avec celle de l'appareil est rattrapée dans les silences.
- Protocoles AirPlay non documentés par Apple : une mise à jour d'iOS ou des enceintes peut les casser.

## Origine

Les briques de protocole viennent du projet SonosRelay. Les réponses FairPlay `/fp-setup` sont reprises de
[shairport-sync](https://github.com/mikebrady/shairport-sync) (licence MIT, © James Laird 2013,
Mike Brady 2014–2026).
