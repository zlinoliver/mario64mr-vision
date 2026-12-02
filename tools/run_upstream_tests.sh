#!/bin/bash
# Builds a headless macOS libsm64game.dylib in build/upstream_tests/ using our FULL patch stack
# (upstream patch_sm64ex.prepare + this repo's tools/patch_arbitrary_t.py), then compiles and runs
# upstream room_carry_test.c and hands_test.c without writing anything into the upstream checkout.
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEFAULT_UPSTREAM="$REPO_ROOT/third_party/mario64mr"
[ -d "$DEFAULT_UPSTREAM" ] || DEFAULT_UPSTREAM="$REPO_ROOT/../mario64mr"
UPSTREAM_DIR="${1:-$DEFAULT_UPSTREAM}"
UPSTREAM_DIR=$(cd "$UPSTREAM_DIR" && pwd)
WORK_SRC="$REPO_ROOT/build/work/sm64ex"
BASE_ZIP="$REPO_ROOT/build/base.zip"
SCRATCH="$REPO_ROOT/build/upstream_tests"

if [ ! -d "$WORK_SRC" ]; then
    echo "ERROR: $WORK_SRC not found; run tools/build_game.py first." >&2
    exit 1
fi
if [ ! -f "$BASE_ZIP" ]; then
    echo "ERROR: $BASE_ZIP not found; run tools/build_game.py first." >&2
    exit 1
fi

mkdir -p "$SCRATCH"
if [ ! -d "$SCRATCH/sm64ex" ]; then
    cp -cR "$WORK_SRC" "$SCRATCH/sm64ex"
fi

cd "$SCRATCH/sm64ex"
git checkout HEAD -- .
python3 -c "
import sys
from pathlib import Path
sys.path.insert(0, '$UPSTREAM_DIR/native/fullgame')
sys.path.insert(0, '$REPO_ROOT/tools')
import patch_sm64ex as p
import patch_arbitrary_t
p.prepare(Path('.'), Path('baserom.us.z64').read_bytes(), sixty=True, external_data=True)
patch_arbitrary_t.apply(Path('.'))
"
for f in assets/demos/*.bin; do
    printf '\0\0\0\0' > "$f"
done

FLAGS="-Wno-error=implicit-function-declaration -Wno-error=int-conversion -Wno-error=incompatible-pointer-types"
echo "== Building headless libsm64game.dylib (patch_sm64ex + patch_arbitrary_t) =="
make -j"$(sysctl -n hw.ncpu)" HOST_OS=Linux OSX_BUILD=0 BUILD_DIR=build/headless CC=cc CXX=c++ LD=cc \
    "CPP=cc -E -P -x c" \
    RENDER_API=UNITY WINDOW_API=UNITY AUDIO_API=UNITY CONTROLLER_API=UNITY \
    NOEXTRACT=1 EXTERNAL_DATA=1 EXT_OPTIONS_MENU=1 TEXTURE_FIX=0 BETTERCAMERA=0 NODRAWINGDISTANCE=0 \
    "LDFLAGS=-shared -lm" "OPT_FLAGS=-O2 -fPIC -fno-common $FLAGS" \
    "CC_CHECK=cc -fsyntax-only -fPIC -Isrc -Iinclude -I. -Ibuild/headless -Ibuild/headless/include -DVERSION_US -D_LANGUAGE_C -DNON_MATCHING -DAVOID_UB -DF3DEX_GBI_2E -DRAPI_UNITY -DWAPI_UNITY -DAAPI_UNITY $FLAGS" \
    > "$SCRATCH/make.log" 2>&1 || { grep -B2 -A6 "error:" "$SCRATCH/make.log" | head -40; exit 1; }

cp build/headless/sm64.us.f3dex2e "$SCRATCH/libsm64game.dylib"
install_name_tool -id @rpath/libsm64game.dylib "$SCRATCH/libsm64game.dylib"

mkdir -p "$SCRATCH/save/res"
ln -sf "$BASE_ZIP" "$SCRATCH/save/res/base.zip"

run_test() {
    local test_src="$1"
    local name
    name=$(basename "$test_src" .c)
    echo ""
    echo "================ Running $name ================"
    cc -O1 -g -w -I "$SCRATCH/sm64ex/include" -I "$SCRATCH/sm64ex/build/headless" \
        -I "$SCRATCH/sm64ex/build/headless/include" -I "$SCRATCH/sm64ex/src" -I "$SCRATCH/sm64ex" \
        -I "$REPO_ROOT/Core/SM64Bridge/include" \
        -DVERSION_US -D_LANGUAGE_C -DNON_MATCHING -DAVOID_UB -DF3DEX_GBI_2E \
        -DEXT_OPTIONS_MENU -DEXTERNAL_DATA -fno-strict-aliasing -fwrapv \
        "$test_src" -L"$SCRATCH" -lsm64game -Wl,-rpath,"$SCRATCH" -lm -o "$SCRATCH/$name"
    (cd "$SCRATCH/save" && "$SCRATCH/$name" "$SCRATCH/save" 2>&1 | grep -v "texture format")
}

run_test "$UPSTREAM_DIR/native/fullgame/tests/room_carry_test.c"
run_test "$UPSTREAM_DIR/native/fullgame/tests/hands_test.c"
echo ""
echo "== All upstream headless tests PASSED =="
