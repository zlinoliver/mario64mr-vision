# Third-party notices

This repository contains **no Nintendo code or data**. The game is built on your own Mac from your own copy of
Super Mario 64 (US), using the community's public sources, which the build downloads at pinned revisions
(see [UPSTREAM.md](UPSTREAM.md)).

## Mario 64 MR

This port is built on [Mario 64 MR](https://github.com/lucas-martinic/mario64mr) by
[Lucas Martinic](https://lucasmartinic.com): its native game bridge (`native/`), its sm64ex patches and its
ROM/asset tooling (`install_mario64mr.py`) are fetched unmodified into `third_party/mario64mr` by
`tools/fetch_upstream.sh` and compiled into the app. `Core/SM64Bridge/include/sm64_bridge.h` declares that
bridge's C interface. Mario 64 MR is distributed under the following license:

```
MIT License

Copyright (c) 2026 Lucas Martinic

This license covers the files in this repository written for Mario 64 MR: install_mario64mr.py and the files under
native/ (the patches' context lines excepted). It does not cover the third-party sources the tool downloads (the
SM64 decompilation, sm64ex, libsm64), which keep their own terms, nor anything owned by Nintendo.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit
persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

## sm64ex, the SM64 decompilation and libsm64

- [sm64ex](https://github.com/sm64pc/sm64ex) (the PC port) and the [SM64 decompilation](https://github.com/n64decomp/sm64)
  are downloaded and built locally by the Mario 64 MR tooling; they keep their own terms.
- [libsm64](https://github.com/libsm64/libsm64), used by Mario 64 MR's native code, keeps its own license.
- The patch scripts in `tools/` (`patch_arbitrary_t.py`, `patch_visionos_options.py`) contain short context lines
  from sm64ex so that they can be applied; those lines remain under sm64ex's terms.

## Nintendo

Super Mario 64 and Mario are trademarks of Nintendo. This project is not affiliated with or endorsed by Nintendo.

## Parkour models

The `.glb` files in `assets/parkour` are free models from Sketchfab, used under the
[Creative Commons Attribution 4.0 International](https://creativecommons.org/licenses/by/4.0/) license and changed
for this project. Authors, sources and the changes made are listed in
[assets/parkour/CREDITS.md](assets/parkour/CREDITS.md). They are fan-made models; this project is not affiliated
with or endorsed by Nintendo.
