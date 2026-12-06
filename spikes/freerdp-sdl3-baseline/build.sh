#!/bin/zsh
set -euo pipefail

# Phase 0 spike builder:
# 1. Headless clean upstream FreeRDP 3.33.1 client tree (no Homebrew deps) + linkage/minos audit
# 2. Clean upstream FreeRDP 3.33.1 sdl-freerdp baseline binary (uses private SDL3_ttf + local SDL3)
#
# All sources and build trees live under .build/ (gitignored) and never touch server sources/patches.

repo="$(cd -- "$(dirname -- "$0")/../.." && pwd)"
arch="$(uname -m)"
case "$arch" in
  arm64|x86_64) ;;
  *) echo "Unsupported architecture: $arch" >&2; exit 2 ;;
esac

mode="all"
for arg in "$@"; do
  case "$arg" in
    --headless-only) mode="headless" ;;
    --sdl3-only) mode="sdl3" ;;
    --all) mode="all" ;;
    -h|--help)
      echo "Usage: $0 [--all | --headless-only | --sdl3-only]"
      exit 0
      ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done

version="3.33.1"
expected_commit="65bcca1913a28cbdd7eb913599f692bd2b707991"
jobs="${MACREMOTE_BUILD_JOBS:-6}"

build_root="$repo/.build"
prefix="$build_root/$arch/prefix"
spike_prefix="$build_root/$arch/spike-prefix"
freerdp_src="$build_root/sources/FreeRDP-$version-clean"
headless_build="$build_root/$arch/build/freerdp-client-headless-audit"
sdl3_build="$build_root/$arch/build/freerdp-client-sdl3-spike"

python3 "$repo/tools/bootstrap-deps.py"

mkdir -p "$build_root/sources"
if [[ ! -d "$freerdp_src/.git" ]]; then
  git clone --depth 1 --branch "$version" --recurse-submodules \
    https://github.com/FreeRDP/FreeRDP.git "$freerdp_src"
fi

actual_commit="$(git -C "$freerdp_src" rev-parse HEAD)"
if [[ "$actual_commit" != "$expected_commit" ]]; then
  echo "Unexpected FreeRDP commit in $freerdp_src: $actual_commit (expected $expected_commit)" >&2
  exit 2
fi
if [[ -n "$(git -C "$freerdp_src" status --porcelain)" ]]; then
  echo "Refusing to build from modified clean source tree: $freerdp_src" >&2
  exit 2
fi

export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
export PKG_CONFIG_PATH=""
export MACOSX_DEPLOYMENT_TARGET=14.0

common_cmake_args=(
  -DCMAKE_C_FLAGS="-I$prefix/include"
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0
  -DCMAKE_OSX_ARCHITECTURES="$arch"
  -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local"
  -DOPENSSL_ROOT_DIR="$prefix"
  -DOPENSSL_SSL_LIBRARY="$prefix/lib/libssl.3.dylib"
  -DOPENSSL_CRYPTO_LIBRARY="$prefix/lib/libcrypto.3.dylib"
  -DBUILD_SHARED_LIBS=ON
  -DWITH_SERVER=OFF
  -DWITH_SHADOW=OFF
  -DWITH_PROXY=OFF
  -DWITH_SAMPLE=OFF
  -DWITH_CLIENT=ON
  -DWITH_CLIENT_CHANNELS=ON
  -DWITH_CLIENT_COMMON=ON
  -DWITH_CLIENT_MAC=OFF
  -DWITH_X11=OFF
  -DCHANNEL_URBDRC=OFF
  -DWITH_APPLE_VIDEOTOOLBOX=ON
  -DWITH_FFMPEG=OFF
  -DWITH_SWSCALE=OFF
  -DWITH_CAIRO=OFF
  -DWITH_CUPS=OFF
  -DWITH_PCSC=OFF
  -DWITH_PKCS11=OFF
  -DWITH_KRB5=OFF
  -DWITH_OPUS=ON
  -DWITH_OPENSSL=ON
  -DWITH_RDPEUDP=ON
  -DWITH_UNICODE_BUILTIN=ON
  -DWITH_SIMD=ON
)

if [[ "$mode" == "all" || "$mode" == "headless" ]]; then
  echo "==> Building clean headless FreeRDP $version client audit tree..."
  cmake -S "$freerdp_src" -B "$headless_build" -G Ninja \
    -DCMAKE_PREFIX_PATH="$prefix" \
    -DWITH_CLIENT_SDL=OFF \
    "${common_cmake_args[@]}"
  cmake --build "$headless_build" --parallel "$jobs" --target freerdp-client

  echo "==> Auditing headless client Mach-O artifacts..."
  dylibs=("${(@f)$(find "$headless_build" -name "*.dylib" ! -type l | sort)}")
  for dylib in "${dylibs[@]}"; do
    echo "  [audit] $dylib"
    if otool -L "$dylib" | grep -qE "(/opt/homebrew|/usr/local)"; then
      echo "ERROR: External Homebrew/usr-local dependency detected in $dylib" >&2
      otool -L "$dylib" >&2
      exit 2
    fi
    minos="$(xcrun vtool -show-build "$dylib" | awk '/minos / {print $2; exit}')"
    if [[ "$minos" != "14.0" ]]; then
      echo "ERROR: Unexpected minos ($minos) in $dylib; expected 14.0" >&2
      exit 2
    fi
  done
  echo "HEADLESS_CLIENT_DYLIBS=${#dylibs[@]}"
  echo "HEADLESS_CLIENT_AUDIT=PASS"
fi

if [[ "$mode" == "all" || "$mode" == "sdl3" ]]; then
  # FreeRDP 3.33.1 sdl_utils.cpp:295 references SDL 3.5 events behind SDL_VERSION_ATLEAST(3,4,22).
  # Prefer an installed SDL3 < 3.4.22 (e.g. 3.4.20) when available, or allow override via SDL3_DIR.
  sdl3_dir="${SDL3_DIR:-}"
  if [[ -z "$sdl3_dir" ]]; then
    for candidate in /opt/homebrew/Cellar/sdl3/3.4.20/lib/cmake/SDL3 /opt/homebrew/Cellar/sdl3/3.4.*/lib/cmake/SDL3(N); do
      ver="$(basename "$(dirname "$(dirname "$(dirname "$candidate")")")")"
      if [[ "$ver" != "3.4.22" && -f "$candidate/SDL3Config.cmake" ]]; then
        sdl3_dir="$candidate"
        break
      fi
    done
  fi
  if [[ -z "$sdl3_dir" ]]; then
    echo "ERROR: Could not find compatible SDL3 (< 3.4.22) CMake config. Set SDL3_DIR explicitly." >&2
    echo "Note: FreeRDP 3.33.1 client/SDL/SDL3/sdl_utils.cpp:295 fails to compile against SDL 3.4.22 headers." >&2
    exit 2
  fi

  sdl_ttf_src="$build_root/sources/SDL_ttf-3.2.2"
  sdl_ttf_build="$build_root/$arch/build/sdl3-ttf-spike"
  if [[ ! -f "$spike_prefix/lib/cmake/SDL3_ttf/SDL3_ttfConfig.cmake" ]]; then
    echo "==> Building private SDL3_ttf 3.2.2 into $spike_prefix..."
    if [[ ! -d "$sdl_ttf_src/.git" ]]; then
      git clone --depth 1 --branch release-3.2.2 https://github.com/libsdl-org/SDL_ttf.git "$sdl_ttf_src"
    fi
    cmake -S "$sdl_ttf_src" -B "$sdl_ttf_build" -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
      -DCMAKE_OSX_ARCHITECTURES="$arch" \
      -DCMAKE_INSTALL_PREFIX="$spike_prefix" \
      -DCMAKE_PREFIX_PATH="/opt/homebrew" \
      -DSDL3_DIR="$sdl3_dir" \
      -DSDLTTF_SAMPLES=OFF \
      -DSDLTTF_PLUTOSVG=OFF \
      -DSDLTTF_HARFBUZZ=OFF
    cmake --build "$sdl_ttf_build" --parallel "$jobs"
    cmake --install "$sdl_ttf_build"
  fi

  echo "==> Building clean upstream sdl-freerdp (SDL3_DIR=$sdl3_dir)..."
  cmake -S "$freerdp_src" -B "$sdl3_build" -G Ninja \
    -DCMAKE_CXX_FLAGS="-I$prefix/include" \
    -DCMAKE_PREFIX_PATH="$prefix;$spike_prefix" \
    -DSDL3_DIR="$sdl3_dir" \
    -DSDL3_ttf_DIR="$spike_prefix/lib/cmake/SDL3_ttf" \
    -DWITH_CLIENT_SDL=ON \
    -DWITH_CLIENT_SDL2=OFF \
    -DWITH_CLIENT_SDL3=ON \
    -DWITH_SDL_IMAGE_DIALOGS=OFF \
    "${common_cmake_args[@]}"
  cmake --build "$sdl3_build" --parallel "$jobs" --target sdl3-freerdp

  bin="$sdl3_build/client/SDL/SDL3/sdl-freerdp"
  "$bin" /version
  echo "SDL3_BASELINE_BIN=$bin"
fi
