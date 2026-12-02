# Upstream Revisions

This project reuses upstream `mario64mr` scripts and native bridge (checked out, unmodified, at `third_party/mario64mr`) and builds `sm64ex` at the pinned commit.

| Repository | URL | Revision | Notes |
|---|---|---|---|
| `mario64mr` | https://github.com/lucas-martinic/mario64mr | `8b99dceda24e0d3d53be3bdebee608d79d82fe24` (`v1.4`) | Fetched into `third_party/mario64mr` by `tools/fetch_upstream.sh` |
| `sm64ex` | https://github.com/sm64pc/sm64ex.git | `d7ca2c04364a6dd0dac58b47151e04e26887e6f0` | Pinned by `mario64mr/native/fullgame/patch_sm64ex.py` (`REVISION`) |
