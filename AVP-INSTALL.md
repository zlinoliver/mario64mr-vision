# Installing Mario 64 MR Vision on Apple Vision Pro

Mario 64 MR Vision is a native visionOS port of [Mario 64 MR](https://github.com/lucas-martinic/mario64mr) by Lucas Martinic: Super Mario 64 plays in a window in your room, and you can reach in, pull Mario out and set him down on your real floor or table.

## Requirements

- An Apple-silicon Mac with Xcode 26 or later, including the visionOS platform
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), plus `git`, `make` and `python3`
- Apple Vision Pro on visionOS 26 or later, in Developer Mode and paired with your Mac
- An Apple Developer account (a free account works; the app then needs re-installing every 7 days)
- A game controller paired with the headset: PlayStation VR2 Sense, DualSense, DualShock 4, Xbox or Switch Pro (a single Joy-Con isn't supported)
- Your own copy of Super Mario 64 (USA) for the Nintendo 64, and its ROM file (see Game files)
- About 4 GB of free disk space and an internet connection: the build downloads Mario 64 MR and sm64ex at pinned revisions

## Game files

You need to supply your own game files, legally obtained from a copy you own. This repository contains none, and no prebuilt app is offered.

- Super Mario 64 (USA) as a `.z64`, `.n64` or `.v64` file
- Keep it anywhere on your Mac; you pass its path to `build.sh` with `--rom`
- Its SHA-1 must be `9bef1128717f958171a4afac3ed78ee2bb4e86ce` (`shasum "/path/to/your.z64"`)

Everything the build makes from your ROM stays in `build/`, which git ignores. Don't commit or share it.

## Build

Start from a checkout of this repository. (The AVP Ports Index gives players a command that clones this repo at the exact commit it scanned, with submodules, so these steps should work from any existing checkout.)

1. Find your Team ID in Xcode › Settings › Accounts, and pick a reverse-DNS bundle prefix you own (the app becomes `<prefix>.vision`).
2. Find the headset's UDID with `xcrun devicectl list devices`.
3. Build and install in one step:

   ```sh
   ./build.sh --rom "/path/to/Super Mario 64 (USA).z64" \
              --team <YOUR_TEAM_ID> \
              --bundle-prefix com.yourname.mario64mr \
              --install <DEVICE_UDID>
   ```

The first run takes several minutes: it extracts assets from your ROM and compiles the game for visionOS, the visionOS Simulator and macOS. Later app-only rebuilds: `./build.sh --skip-game`. Leave out `--install` to build without installing.

## Install on Apple Vision Pro

1. With `--install`, `build.sh` puts the app on the headset. The headset must be awake and paired (Xcode › Window › Devices and Simulators).
2. On first launch, trust your developer certificate in Settings › General › VPN & Device Management if the headset asks.
3. Allow hand tracking and world sensing when asked, and look around the room so Mario has a floor to stand on.

## Controls and known issues

- **Start:** press **Enter Immersive Space** in the launcher window. A cartridge appears on your table; pinch both ends and pull your hands apart to open the game window.
- **Play:** left stick moves, A/B/Z/R/Start as on the N64, right stick is the C buttons. **Swap A/B** in the launcher swaps them.
- **Take Mario out:** pinch him, pull your hand out of the window and let go above a floor or table. **Y / Triangle** sends him back in.
- **Game levels and Build:** five floor courses and a course builder in the launcher window; each level needs up to 2.0 x 1.5 m of free floor.
- Tabletop mode can show the pedestal where ground or water near the camera is missing.
- Updating the room mesh can cause an occasional dropped frame while Mario is in the room.
- Controllers other than PlayStation VR2 Sense haven't been tried on a headset yet.
- A course you build isn't kept after you leave the immersive space.

More in the [README](README.md#known-issues).
