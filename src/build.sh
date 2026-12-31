#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .eco-deps bin

if [ "${1:-}" = app ]; then
    [ "$(uname -s)" = Darwin ] || { echo "Eco.app requires macOS" >&2; exit 1; }
    exec python3 -B src/macos_app.py
fi

dependency() {
    name=$1 url=$2 revision=$3
    dir=".eco-deps/$name"
    if [ ! -d "$dir/.git" ]; then
        git init -q "$dir"
    fi
    if ! git -C "$dir" cat-file -e "$revision^{commit}" 2>/dev/null; then
        git -C "$dir" fetch -q --depth 1 "$url" "$revision"
    fi
    git -C "$dir" checkout -q --detach "$revision"
}

# stb_image_write for the Linux and Windows desktop helper and stb_image for the viewer; build-windows.ps1 pins the same.
desktop_dependencies() {
    dependency stb https://github.com/nothings/stb.git 6b5799bae8a1fe3792691ef4b72ae26434c3e799
}

pointer_object() {
    "${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror -isystem .eco-deps/stb -c src/desktop_pointer.c \
        -o .eco-deps/desktop_pointer.o "$@"
}

# The Linux helper's library: stb encoders and the platform IPC, without io_uring.
desktop_library() {
    desktop_dependencies
    "${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror -isystem .eco-deps/stb -c src/desktop_image.c \
        -o .eco-deps/desktop_image.o
    pointer_object
    "${CC:-cc}" -std=c11 -Wall -Wextra -Werror -Wno-deprecated-declarations -O2 -c src/platform.c \
        -o .eco-deps/desktop_platform.o
    "${CC:-cc}" -std=c11 -Wall -Wextra -Werror -O2 -c src/platform_linux.c -o .eco-deps/desktop_linux.o
    media="libavcodec libavutil libswscale libportal libpipewire-0.3 libei-1.0 xkbcommon"
    "${CC:-cc}" -std=gnu11 -O2 -Wall -Wextra -Werror $(pkg-config --cflags $media) \
        -c src/desktop_portal.c -o .eco-deps/desktop_portal.o
    desktop_flags="-extra-linker-flags:-lutil -lm $(pkg-config --libs $media)"
    "${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror $(pkg-config --cflags $media) \
        -c src/desktop_encoder.c -o .eco-deps/desktop_encoder.o
    rm -f .eco-deps/libeco_desktop.a
    ar rcs .eco-deps/libeco_desktop.a .eco-deps/desktop_image.o .eco-deps/desktop_platform.o \
        .eco-deps/desktop_linux.o .eco-deps/desktop_encoder.o .eco-deps/desktop_portal.o \
        .eco-deps/desktop_pointer.o
}

if [ "${1:-}" = viewer ]; then
    shift
    desktop_dependencies
    suffix=so
    if [ "$(uname -s)" = Darwin ]; then suffix=dylib; fi
    exec "${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror -isystem .eco-deps/stb -shared -fPIC src/desktop_viewer.c \
        $(pkg-config --cflags --libs sdl3 sdl3-ttf libavcodec libavutil libswscale) -o "bin/eco-viewer.$suffix" "$@"
fi

if [ "${1:-}" = desktop-deps ]; then
    desktop_dependencies
    exit 0
fi

if [ "${1:-}" = desktop ]; then
    shift
    if [ "$(uname -s)" = Darwin ]; then
        desktop_dependencies
        pointer_object -mmacosx-version-min=14.0
        "${CC:-cc}" -mmacosx-version-min=14.0 -std=c11 -O2 -c src/platform.c -o .eco-deps/desktop-platform.o
        "${CC:-cc}" -mmacosx-version-min=14.0 -std=c11 -O2 -c src/platform_linux.c -o .eco-deps/desktop-linux.o
        exec swiftc -O -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
            -import-objc-header src/desktop_ipc.h src/desktop_macos.swift \
            .eco-deps/desktop-platform.o .eco-deps/desktop-linux.o .eco-deps/desktop_pointer.o \
            -o bin/eco-desktop "$@"
    fi
    desktop_library
    exec "${ODIN:-odin}" build src/desktop_helper -o:speed -out:bin/eco-desktop \
        "$desktop_flags" "$@"
fi

dependency blake3 https://github.com/mirai-engine/odin-blake3.git d937acf940a85fa26b2ec207df51b9bda04f6c20

if [ "${1:-}" = deps ]; then exit 0; fi

"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -Wno-deprecated-declarations -O2 -c src/platform.c -o .eco-deps/platform.o
linux_flags=
link_flags=
login_object=
if [ "$(uname -s)" = Darwin ]; then
    "${CC:-cc}" -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra -Werror -O2 -c src/mac_login.m -o .eco-deps/mac_login.o
    login_object=.eco-deps/mac_login.o
    link_flags="-extra-linker-flags:-framework Foundation -framework ServiceManagement"
fi
if [ "$(uname -s)" = Linux ]; then
    link_flags="-extra-linker-flags:-lutil"
    if command -v pkg-config >/dev/null && pkg-config --exists liburing; then
        linux_flags="-DECO_HAVE_LIBURING=1"
        link_flags="-extra-linker-flags:-lutil -luring"
    fi
fi
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -O2 $linux_flags -c src/platform_linux.c -o .eco-deps/platform_linux.o
rm -f .eco-deps/libeco_platform.a
ar rcs .eco-deps/libeco_platform.a .eco-deps/platform.o .eco-deps/platform_linux.o $login_object

lock_flags="-collection:deps=$PWD/.eco-deps"
tray_build() {
    mode=$1
    shift
    libs="$(pkg-config --libs sdl3 sdl3-ttf)"
    if [ "$(uname -s)" = Linux ]; then
        packages="gio-2.0 dbusmenu-glib-0.4"
        "${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror -Wno-unused-parameter \
            $(pkg-config --cflags $packages) -c src/tray/sni.c -o .eco-deps/sni.o
        ar rcs .eco-deps/libeco_sni.a .eco-deps/sni.o
        libs="$libs $(pkg-config --libs $packages)"
    else
        "${CC:-cc}" -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra -Werror -O2 -c src/tray/mac.m -o .eco-deps/tray_mac.o
        rm -f .eco-deps/libeco_mac.a
        ar rcs .eco-deps/libeco_mac.a .eco-deps/tray_mac.o
        libs="$libs -framework AppKit"
    fi
    "${ODIN:-odin}" "$mode" src/tray "$lock_flags" \
        "-extra-linker-flags:${link_flags#-extra-linker-flags:} $libs" "$@"
}

if [ "${1:-}" = tray ]; then
    shift
    tray_build build -o:speed -out:bin/eco-tray "$@"
    exit 0
fi

if [ "${1:-}" = test ]; then
    shift
    if [ "$#" -eq 0 ]; then
        tray_build test -out:bin/eco-tray-tests
        "${ODIN:-odin}" test src/desktop_wire
        "${ODIN:-odin}" test src/transport -o:minimal
        if [ "$(uname -s)" = Linux ] && command -v pkg-config >/dev/null &&
           pkg-config --exists x11 xext xtst xrandr xfixes xi; then
            desktop_library
            "${ODIN:-odin}" test src/desktop_helper "$desktop_flags"
        fi
    fi
    exec "${ODIN:-odin}" test src "$lock_flags" ${link_flags:+"$link_flags"} "$@"
fi
mkdir -p bin/eco-agents
cp src/agents/*.py bin/eco-agents/
version="${ECO_VERSION:-$(git describe --tags --always --dirty 2>/dev/null || echo dev)}"
exec "${ODIN:-odin}" build src "-define:ECO_VERSION=$version" "$lock_flags" ${link_flags:+"$link_flags"} -o:speed -out:bin/eco "$@"
