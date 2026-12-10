# Focal iPhone-app (natív, .ipa)

A Safari-oldal natív utódja. A PC-oldalon **semmit nem kell átállítani**: ugyanazt a relay-protokollt
beszéli, mint a `web/index.html`, így a PC-s előnézet, a HUD, az akku-kijelzés és a virtuális kamera
ugyanúgy működik.

## Mit tud többet a Safari-oldalnál
- **Hardveres H.264** (VideoToolbox) — nincs canvas-másolás, nincs böngésző-adó: hűvösebb telefon.
- **Zökkenőmentes optikai zoom**: a hátsó kamerán a virtuális többkamerás eszköz 0.5× / 1× / tele
  között optikailag vált (a Safari ezt nem tudta).
- **Zseblámpa**, koppintásos fókusz/expozíció, **hosszú nyomásra AE/AF-zár**, expozíció-csúszka.
- 720p/1080p, 30/60 fps (amit a kamera tényleg tud).
- **Képernyő ki** gomb: fekete kép + minimális háttérfény, a stream közben megy.
- Hőfigyelés: ha a telefon túlmelegszik, magától 720p30-ra vált.
- Liquid Glass felület iOS 26-on (régebbin homályos anyag).

## Párosítás
Az appban **Scan QR code** → a PC-n futó Focal ablakában lévő QR-kód. A link (benne a relay-kulccsal)
megmarad, legközelebb magától csatlakozik.

## Fordítás
Windowson nem fordítható (Mac + Xcode kell). A `.github/workflows/ios.yml` a GitHub egyik macOS-gépén
generálja a projektet (`ios/project.yml`, XcodeGen) és aláíratlan `Focal.ipa`-t épít; a LiveContainer
telepítéskor aláírja. Az app-ikon: `python ios/tools/make_ios_icon.py` (a PC-s ikon rajzából).
