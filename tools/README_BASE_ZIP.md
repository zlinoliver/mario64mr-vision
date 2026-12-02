# Generating `base.zip` for Apple Vision Pro

This repository does **not** include any ROM or copyrighted game assets. You must supply your own legally obtained **Super Mario 64 (US, `.z64` / `.n64`)** ROM to generate `base.zip` on your Mac.

## 1. Generate `base.zip` on Mac

`./build.sh` does this for you. To run just this step, from the repository root:

```bash
tools/fetch_upstream.sh
python3 tools/build_game.py --rom "/path/to/Super Mario 64 (USA).n64" --platform all
```

- Output resource archive: `build/base.zip`
- Output static library framework: `build/SM64Game.xcframework`

(To rebuild only `SM64Game.xcframework` without re-packing `base.zip`, pass `--skip-pack`.)

## 2. Transfer `base.zip` to Apple Vision Pro

When building with `./build.sh --embed-data 0` (or `MARIO_EMBED_DATA = 0` in `Config/Local.xcconfig`):

1. Transfer `build/base.zip` to your Apple Vision Pro via **AirDrop** or **iCloud Drive / Files**.
2. Open **Mario 64 MR Vision** on Apple Vision Pro.
3. Tap **Import Game Data (base.zip)** and choose `base.zip` from the Files picker — or open `base.zip` directly from the Files app / AirDrop and select **Mario 64 MR Vision**.
4. The app validates the archive and copies it into its Application Support container (`res/base.zip`). You can update it at any time via **Re-import Data**.

## Bundled data (`MARIO_EMBED_DATA=1`, the `build.sh` default)

`build/base.zip` is copied into the app during the build, so no import step is needed. Bundled data takes priority over imported data when both are present.
