#!/bin/sh
# Produce Windows x64 PEs using the LLVM-MinGW UCRT toolchain and Odin: bin/eco.exe, or
# bin/eco-desktop.exe with `desktop`, bin/eco-viewer.dll with `viewer`, bin/eco-tray.exe and
# bin/eco-launcher.exe with `tray`.
set -eu
case "$#:${2:-}" in
1: | 2:desktop | 2:viewer | 2:tray) ;;
*)
    printf 'usage: %s /absolute/path/to/llvm-mingw/bin [desktop|viewer|tray]\n' "$0" >&2
    exit 2
    ;;
esac
toolchain=$(cd "$1" && pwd)
mode=${2:-}
cd "$(dirname "$0")/.."
./src/build.sh deps
target=.eco-deps/windows_amd64
mkdir -p "$target" bin
compiler="$toolchain/x86_64-w64-mingw32-clang"
if [ "$mode" = desktop ] || [ "$mode" = viewer ]; then
    : "${FFMPEG_ROOT:?set FFMPEG_ROOT to the Windows FFmpeg SDK (include and lib)}"
    ./src/build.sh desktop-deps
    # FFmpeg is a separate download: see desktop_media.h.
    ffmpeg="-L$FFMPEG_ROOT/lib -lavcodec -lavutil -lswscale -ldelayimp"
    for dll in "$FFMPEG_ROOT"/bin/avcodec-*.dll "$FFMPEG_ROOT"/bin/avutil-*.dll "$FFMPEG_ROOT"/bin/swscale-*.dll; do
        ffmpeg="$ffmpeg -Wl,--delayload,$(basename "$dll")"
    done
fi
if [ "$mode" = viewer ]; then
    : "${SDL3_ROOT:?set SDL3_ROOT to the Windows SDL3 and SDL3_ttf SDK (include and lib)}"
    # shellcheck disable=SC2086
    exec "$compiler" -std=c11 -O2 -Wall -Wextra -Werror -shared -isystem .eco-deps/stb -isystem "$FFMPEG_ROOT/include" \
        -isystem "$SDL3_ROOT/include" src/desktop_viewer.c -o bin/eco-viewer.dll -L"$SDL3_ROOT/lib" -lSDL3_ttf -lSDL3 $ffmpeg
fi
for source in src/platform_windows_io.c src/platform_windows_fs.c \
              src/platform_windows_process.c; do
    "$compiler" -O2 -Wall -Wextra -Werror -Wno-unused-parameter -c "$source" \
        -o "$target/$(basename "$source" .c).obj"
done
"$toolchain/llvm-ar" rcs "$target/eco_platform.lib" \
    "$target/platform_windows_io.obj" "$target/platform_windows_fs.obj" \
    "$target/platform_windows_process.obj"
cp "$target/eco_platform.lib" .eco-deps/eco_platform.lib
program=eco
if [ "$mode" = desktop ]; then
    for source in desktop_encoder desktop_dxgi; do
        "$compiler" -O2 -std=c11 -Wall -Wextra -Werror -isystem "$FFMPEG_ROOT/include" \
            -c "src/$source.c" -o "$target/$source.obj"
    done
    for source in desktop_image desktop_pointer; do
        "$compiler" -O2 -Wall -Wextra -Werror -isystem .eco-deps/stb -c "src/$source.c" -o "$target/$source.obj"
    done
    "$toolchain/llvm-ar" rcs .eco-deps/eco_desktop.lib "$target/desktop_image.obj" "$target/desktop_pointer.obj" \
        "$target/desktop_encoder.obj" "$target/desktop_dxgi.obj" \
        "$target/platform_windows_io.obj" "$target/platform_windows_fs.obj" "$target/platform_windows_process.obj"
    program=eco-desktop
    "${ODIN:-odin}" build src/desktop_helper -target:windows_amd64 -build-mode:obj -out:"$target/$program.obj" \
        -o:speed
elif [ "$mode" = tray ]; then
    : "${SDL3_ROOT:?set SDL3_ROOT to the Windows SDL3 and SDL3_ttf SDK (lib)}"
    program=eco-tray
    "${ODIN:-odin}" build src/tray -target:windows_amd64 -build-mode:obj -out:"$target/$program.obj" \
        "-collection:deps=$PWD/.eco-deps" -o:speed
else
    version="${ECO_VERSION:-$(git describe --tags --always --dirty 2>/dev/null || echo dev)}"
    "${ODIN:-odin}" build src "-define:ECO_VERSION=$version" -target:windows_amd64 -build-mode:obj -out:"$target/$program.obj" \
        "-collection:deps=$PWD/.eco-deps" -o:speed
fi
# Arguments must arrive as UTF-16 and reach os.args as UTF-8: an Odin whose Windows entry point is
# `main` gets them in the ANSI code page, which mangles every non-ASCII path.
if ! "$toolchain/llvm-nm" "$target/$program.obj" | grep -q ' T wmain$'; then
    printf '%s: this Odin has no wmain entry point; use Odin dev-2026-11 or newer\n' "$0" >&2
    exit 1
fi

# Odin emits these MSVC runtime references. MinGW has the equivalent x64 stack probe.
cat > "$target/cross_crt.c" <<'SRC'
int _fltused = 0x9875;
#pragma comment(linker, "/alternatename:__chkstk=___chkstk_ms")
SRC
"$compiler" -fms-extensions -c "$target/cross_crt.c" -o "$target/cross_crt.obj"
libraries="-lws2_32 -ldnsapi -ladvapi32 -lbcrypt -liphlpapi -luserenv -lole32 -lntdll"
if [ "$mode" = desktop ]; then
    # The helper runs in the user's session without a console window; MinGW's GUI startup still
    # calls wmain.
    "$compiler" -municode -Wl,--subsystem,windows -o bin/eco-desktop.exe "$target/eco-desktop.obj" \
        "$target/cross_crt.obj" .eco-deps/eco_desktop.lib -luser32 -lgdi32 -lshcore -ldxgi -ldxguid -ld3d11 \
        $ffmpeg $libraries
elif [ "$mode" = tray ]; then
    "$compiler" -municode -Wl,--subsystem,windows -o bin/eco-tray.exe "$target/eco-tray.obj" \
        "$target/cross_crt.obj" "$target/eco_platform.lib" -L"$SDL3_ROOT/lib" -lSDL3_ttf -lSDL3 \
        -luser32 -ldwmapi -lshell32 $libraries
    "$toolchain/x86_64-w64-mingw32-windres" -I src src/windows_launcher.rc "$target/launcher.res.o"
    "$compiler" -O2 -Wall -Wextra -Werror -municode -Wl,--subsystem,windows -o bin/eco-launcher.exe \
        src/windows_launcher.c "$target/launcher.res.o" -luser32
else
    mkdir -p bin/eco-agents
    cp src/agents/*.py bin/eco-agents/
    "$compiler" -municode -Wl,--subsystem,console -o bin/eco.exe "$target/eco.obj" \
        "$target/cross_crt.obj" "$target/eco_platform.lib" -luser32 $libraries
fi
