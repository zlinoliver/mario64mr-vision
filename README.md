# Mario 64 MR Vision

> **A native Apple Vision Pro port of [Mario 64 MR](https://github.com/lucas-martinic/mario64mr) by
> [Lucas Martinic](https://lucasmartinic.com)** ([X @lucas_martinic](https://x.com/lucas_martinic)).
> The game runs on his native code, title screen, room-carry and diorama work. This repository adds the
> visionOS host: Metal rendering, Compositor Services, ARKit hands and room, and controller input.
> All credit for the original idea and design goes to him.

<p align="center"><img src="media/demo.gif" width="600" alt="Reaching into the game window on Apple Vision Pro, picking Mario up and setting him down on a real floor, where he runs around"></p>

Super Mario 64 floats in a window in your room. Play the whole game with a controller, reach in with your hand, pick
Mario up and put him down on your real floor or table. There he runs around on your furniture, and you can build
parkour courses for him or play five ready-made levels on your floor.

**The app contains none of Nintendo's game: no data and no code.** You build it on your own Mac from your own
copy of Super Mario 64 (US), and install it on your own headset. No prebuilt app is distributed: the game logic
is compiled into the app, so a prebuilt app would contain code built from the decompilation.

## Features

- **The cartridge**: the game starts as a cartridge standing on your table (its label made from your own
  game data). Pinch both ends and pull your hands apart: it stretches open into the game window.
- **The window**: shows the game as a flat picture by default (easy on the eyes); turn on **3D Window** in the
  launcher to look into it as a portal. Pinch near its edge to move it, pinch both sides to resize and turn it.
- **The title screen**: the original Goddard code. Reach into the window and pinch Mario's face to stretch it.
- **The whole game**, at the PC port's 60 fps, interpolated to the headset's 90/100/120 Hz.
- **Mario out in your room**: pinch him (or pinch where you see him through the window), pull him out and let go
  above your floor or table. He runs on your real furniture using the room mesh ARKit scans, the stick follows
  your view direction, and he walks back into the window when he reaches it. Press **Y / Triangle** to send
  him straight back into the game.
- **Room parkour**: build a course in your room from a floating tray (blocks, ramps, bridges, pipes, bounce pads,
  coins, start and finish), or pick one of **five ready-made game levels**. A level finds free floor near you by
  itself (avoiding walls and furniture) and Mario starts on its flag. Pipes carry Mario to the next pipe, bricks
  hang in the air and break when he hits them from below, punches them or ground-pounds them, and a timer keeps
  your best time for each level. The sounds are the game's own.
- **Tabletop mode**: the whole level shrunk onto a pedestal on your table (from the launcher window; levels only).
- **Options** in the game's pause menu (R on the pause screen): texture filtering, foveation, sound, HUD.

## You need

- An **Apple Vision Pro** on visionOS 26 or later (developed and tested on an M5 Vision Pro, visionOS 27),
  with Developer Mode on.
- A **Mac** (Apple silicon) with **Xcode 26** or later, including the visionOS platform, plus
  [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), `git`, `make` and `python3`.
- An **Apple Developer account**. A paid account is recommended. Free accounts can sign it too, but the app expires
  after 7 days.
- A **game controller** paired with the headset: PlayStation VR2 Sense, DualSense, DualShock 4, Xbox or Switch Pro
  (a single Joy-Con is not supported).
- Your own **Super Mario 64 (USA)** ROM: `.z64`, `.n64` or `.v64`, with SHA-1
  `9bef1128717f958171a4afac3ed78ee2bb4e86ce`.
- About 4 GB of free disk space and an internet connection: the build downloads Mario 64 MR and sm64ex at pinned
  revisions.

## Build and install

```bash
git clone https://github.com/zlinoliver/mario64mr-vision.git
cd mario64mr-vision
./build.sh --rom "/path/to/Super Mario 64 (USA).z64" \
           --team <YOUR_TEAM_ID> \
           --bundle-prefix com.yourname.mario64mr \
           --install <DEVICE_UDID>
```

- `--team`: your Apple Developer Team ID (Xcode > Settings > Accounts).
- `--bundle-prefix`: any reverse-DNS prefix you own. The app becomes `<prefix>.vision`.
- `--install`: optional. The headset must be paired with your Mac (Xcode > Window > Devices and Simulators).
  Find its UDID with `xcrun devicectl list devices`.
- The first run takes several minutes: it extracts assets from your ROM and compiles the game three times
  (visionOS, visionOS Simulator, macOS). Later app-only rebuilds: `./build.sh --skip-game`.
- By default the game assets (`build/base.zip`) are bundled into the app. With `--embed-data 0` they are not,
  and you import `build/base.zip` on the headset instead, via AirDrop or the Files app, from the app's launcher
  window. See [tools/README_BASE_ZIP.md](tools/README_BASE_ZIP.md).

Everything ROM-derived stays in `build/` (gitignored). Never commit or share it.

A step-by-step install guide is also in [AVP-INSTALL.md](AVP-INSTALL.md). This port is listed in the
[AVP Ports Index](https://github.com/edgytoast/avp-ports-index).

The parkour pieces use the models in `assets/parkour` when they are there (see [its README](assets/parkour/README.md)
for replacing them); `tools/prepare_parkour_models.py` (needs Blender) rebuilt them from the original downloads
and is not needed for a normal build.

## Playing

| | |
|---|---|
| Start | Launch the app, then **Enter Immersive Space** in the launcher window: a cartridge appears on your table |
| Open the game | Pinch both ends of the cartridge and pull your hands apart (let go when it is wider than ~30 cm) |
| Move / resize the window | Pinch near its edge with one hand to drag, or both sides at once to resize and turn |
| Play | The controller: left stick moves, A/B/Z/R/Start as on the N64, right stick is the C buttons. On a Nintendo controller the buttons follow their labels; **Swap A/B** in the launcher swaps them |
| Title screen | Reach into the window and pinch Mario's face; pinch also presses A on the title and file-select screens |
| Take Mario out | Pinch Mario, or pinch where you see him through the window, pull your hand out of the window and let go above a floor or table |
| Pick him up again | Pinch him in the room |
| Back into the game | **Y / Triangle**, walk him into the window, or carry him back in and let go |
| Game levels | Once you can control Mario in the game, pick one under **Game levels** in the launcher window: it appears on free floor and Mario is put on its start. Before running, pinch any piece to move or turn the whole level (red outline: not enough free floor). **Restart** puts Mario back on the start and the coins and bricks back in place |
| Build a course | **Build** shows the tray: pinch a piece to take it, let go to put it down (it settles on what is below, or hangs in the air higher up), drop it on the tray to remove it. **Done** to play, **Clear** to remove everything |
| Course rules | Leave the start flag to start the timer, collect every coin, reach the castle. Stand on a pipe to travel to the next one (it takes at least two) |
| Tabletop mode | **Tabletop Mode** in the launcher window (inside a level) |
| Leave | Press the Digital Crown, or **Exit Immersive Space** |

The five game levels and the free floor they need:

| Level | Floor |
|---|---|
| 1. First Steps | 1.8 x 0.7 m |
| 2. Brick Row | 1.7 x 0.9 m |
| 3. Pipe Islands | 1.7 x 1.3 m |
| 4. Sky Bridges | 2.0 x 1.2 m |
| 5. Castle Dash | 2.0 x 1.5 m |

While a level is loaded Mario has a fixed size (about 14 cm), so its jumps are always the same.

To skip the cartridge and open the window directly, launch with `--skip-cartridge` or put a line `skip-cartridge` in
`Documents/mario-env.txt`.

The headset needs permission for hand tracking and world sensing the first time you use them. Scan your room
by looking around, so that Mario has a floor to stand on.

## Known issues

- Tabletop mode: some ground and water near the camera can be missing, showing the pedestal underneath.
- If no table is found within a few seconds, the cartridge floats in front of you instead.
- Title screen: the white glove cursor can sit slightly off your finger. Grabbing follows your fingertip.
- Updating the room mesh costs some milliseconds on the game thread. While Mario is in the room it is refreshed
  every few seconds, which can cause an occasional dropped frame.
- Anti-aliasing (MSAA) is not implemented yet, so the option is hidden in the menu.
- Not tried on a headset yet: the **Restart** button, controllers other than PlayStation VR2 Sense, and loading a
  save after collecting a star (the game saves as the original does).
- A course you build yourself is not kept after you leave the immersive space.

## How it works

The game is sm64ex with Mario 64 MR's patches, compiled as a static library for visionOS. A 30 Hz game thread
ticks it and captures each frame's draw batches. These are interpolated to the display rate and rendered with
Metal into a Compositor Services layer: the game is drawn in a stencil-masked window in your room, flat on it or
as a world behind it, with reverse-Z depth written for the compositor. ARKit provides the head pose, hand skeletons, the scene mesh and
planes. The room mesh is fed to the game as collision so that Mario can run on your furniture.
See [UPSTREAM.md](UPSTREAM.md) for the pinned upstream revisions.

## Credits and license

- Vision Pro port by **zlinoliver** ([X @zlinoliver](https://x.com/zlinoliver)).
- [Mario 64 MR](https://github.com/lucas-martinic/mario64mr) by **Lucas Martinic** ([X @lucas_martinic](https://x.com/lucas_martinic)), which this port is built on.
- [sm64ex](https://github.com/sm64pc/sm64ex), the [SM64 decompilation](https://github.com/n64decomp/sm64) and
  [libsm64](https://github.com/libsm64/libsm64).
- Parkour models from Sketchfab under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), changed for this
  project (rescaled, recentred, simplified and recoloured; details in [assets/parkour/CREDITS.md](assets/parkour/CREDITS.md)).
  These are fan-made models:
  - "Mario Brick Block" by Artise1: https://sketchfab.com/3d-models/mario-brick-block-a104c8ee588d4670ba5cd621bddb94c8
  - "rope bridge" by amyvanzi98: https://sketchfab.com/3d-models/rope-bridge-a9d56576339a4f31bfb429bb5d40690d
  - "super Mario warp pipe" by swscog8: https://sketchfab.com/3d-models/super-mario-warp-pipe-463aa0650b0b4ced9401f14ada0f22c6
  - "Super Mario Bros Coin" by BranHelsing: https://sketchfab.com/3d-models/super-mario-bros-coin-aa97e093847a439f9feb064134813806
  - "Flagpole (Super Mario Bros)" by Anthony Yanez (Yanez Designs): https://sketchfab.com/3d-models/flagpole-super-mario-bros-3cd01b9f9ced4e509e3180378b666e22
  - "Castle Small (Super Mario Bros)" by Anthony Yanez (Yanez Designs): https://sketchfab.com/3d-models/castle-small-super-mario-bros-f4efbf6382dd403f92babbcfa85421a7

This repository's own code is under the [MIT License](LICENSE); the models in `assets/parkour` keep their CC BY 4.0 license. Third-party licenses:
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Super Mario 64 and Mario are trademarks of Nintendo. This is an unofficial fan project, not affiliated with or
endorsed by Nintendo or Apple.
