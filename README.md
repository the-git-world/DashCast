# DashCast

A live map on the round **Tripper Dash** of the Royal Enfield Himalayan 450, sent from an iPhone. Free and open source (AGPL-3.0).

![The map DashCast sends to the dash](docs/dash.png)

> **Not a Royal Enfield product.** DashCast is a hobby project, not made, approved or supported by Royal Enfield. It has been used on
> **one** Himalayan 450. On another bike or dash software it may not work. The picture can freeze, be late or be wrong. Follow the road
> and its signs, set your route before you ride, and never use the phone while riding. You use it at your own risk.

## What it does

- **Map on the dash:** turns with the bike, zooms with speed, shows the route, next turn, distance, arrival time and speed.
- **Navigation:** search, hold the map, or paste a Google or Apple Maps link. Spoken turns in English, Hindi or Tamil, and a new route when you leave the old one.
- **Offline maps and routes:** download 5 to 100 km around a place. Each map deletes itself after a month. Offline routes know one-way streets, but not banned turns or traffic.
- **Wallpaper:** your own picture when you are not navigating, with a clock if you like.
- **Music:** Apple Music's song in the dash's music bar. Press the middle of the bike's joystick, then left and right change the song, and up and down the volume.
- **Rides and places:** home, work, fuel, favourites, saved routes, recorded rides, GPX files.
- **On the way:** weather, speed limits and speed cameras, where OpenStreetMap has them. Speed camera warnings are not legal everywhere: check your local law, and turn them off in Settings if needed.
- **Find my bike:** remembers where you parked.

## What you need

- A Mac with a recent Xcode (made with one that supports iOS 17 and later) and a cable
- An iPhone with iOS 17 or later
- An Apple Account. A free one works, but the app then stops opening after **7 days** until you install it again. Your settings stay.

There is no ready-made app to download: you build it yourself.

## Install

1. Download this project (**Code › Download ZIP**) and open `DashCast.xcodeproj` in Xcode.
2. In **Xcode › Settings › Accounts**, add your Apple Account.
3. Select the project, then **Signing & Capabilities**. Do this for both targets, **DashCast** and **DashCastWidgets**:
   - choose your **Team**
   - change `com.example.dashcast` to a name of your own, such as `com.yourname.dashcast`. The widget's must be the same name plus `.widgets`.
4. Connect and unlock the iPhone, choose it at the top of Xcode, and press **Run**. If iOS asks, turn on **Developer Mode** (Settings › Privacy & Security).
5. The first time, on the iPhone: **Settings › General › VPN & Device Management** › your Apple Account › **Trust**.

## Connect to the bike

1. Turn on the bike. In the iPhone's **Settings › Wi-Fi**, join the bike's network (`RE_…`) and leave **Auto-Join** on.
2. In DashCast, tap the gear and type that exact Wi-Fi name.
3. Go back, tap **Connect to bike**, and tap **Allow** when iOS asks about the local network.

After that, with DashCast open, it connects by itself when the iPhone joins the bike's Wi-Fi. Try it standing still first. Keep mobile data
on: the bike's Wi-Fi has no internet.

If it does not work, look at **Connection log** at the bottom of Settings. `Logged in ✓` means the login worked, and
`The dash says it is showing the picture ✓` means the video arrives. Hide your Wi-Fi name if you share the log.

## Test without a bike

`Tools/FakeDash` is a pretend dash for the Mac. It does the dash's side of the login, lists the commands it gets, presses the joystick
buttons, and records the video. With a simulator running and DashCast installed on it from Xcode:

```bash
swiftc Tools/FakeDash/main.swift -o /tmp/fakedash && /tmp/fakedash RE_TEST_123456 /tmp/out.h264 30 &
SIMCTL_CHILD_DASHCAST_TEST_DASH=127.0.0.1:12000:15000 SIMCTL_CHILD_DASHCAST_TEST_SSID=RE_TEST_123456 \
  xcrun simctl launch booted com.example.dashcast
```

Use your own app name if you changed it. `ffmpeg -i /tmp/out.h264 -frames:v 1 frame.png` shows what the dash would get.

## Good to know

- **Free map services.** The maps, weather, speed limits and world map file come from OpenStreetMap, Open-Meteo, the Overpass API and
  Protomaps. They are free, shared servers with their own rules. Please do not offer this app to many people while it uses them; set up your own servers first.
- **Unofficial iOS features.** The volume buttons and the "Open Wi-Fi settings" button use things Apple does not document. They can stop working, and the App Store may refuse them.
- **Joystick over the map.** The dash only passes those presses on while it draws a large round pin. That is off by default; Settings has the switch.
- **Spotify** is not included, because its SDK is closed source. The code can use it if you add `SpotifyiOS.xcframework` and the Spotify icon (`SpotifyIcon`) yourself, for your own use. Read `NOTICE` first.

## Where things are

| Folder | What is in it |
|---|---|
| `Sources/DashCast/Protocol` | The dash's packets, commands and login |
| `Sources/DashCast/Link` | The connection, step by step |
| `Sources/DashCast/Video` | Picture to H.264 to RTP |
| `Sources/DashCast/Map` | The ride, the dash's picture, offline maps, routes and search |
| `Sources/DashCast` | The phone's screens, music, places, rides, weather, Siri |
| `Sources/Widgets`, `Sources/Shared` | The widget and the Lock Screen card |

## Licence and thanks

[GNU AGPL-3.0](LICENSE). If you share a changed version, you must share its source code under the same licence.

The connection to the dash is ported from [REau](https://github.com/murkiriel/reau) (AGPL-3.0), which credits better-dash (Apache-2.0).
DashCast would not exist without them. Details are in [NOTICE](NOTICE). Maps © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright).
Weather by [Open-Meteo](https://open-meteo.com/).

"Royal Enfield" and "Tripper" are trademarks of their owners and are used here only to say what DashCast works with.
