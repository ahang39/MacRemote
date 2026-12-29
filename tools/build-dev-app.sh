#!/bin/zsh
set -euo pipefail
repo="$(cd -- "$(dirname -- "$0")/.." && pwd)"
build_root="$repo/.build"
output="$build_root/output"
sign_identity="${MACREMOTE_SIGN_IDENTITY:--}"
target_arch="${MACREMOTE_TARGET_ARCH:-$(uname -m)}"
case "$target_arch" in
  arm64|x86_64) ;;
  *) echo "Unsupported architecture: $target_arch" >&2; exit 2 ;;
esac
if [[ "$(uname -m)" != "$target_arch" ]]; then
  echo "Build natively on a $target_arch Mac to match third-party dependencies." >&2
  exit 2
fi
version="3.35.1"
expected_commit="99feb58123c83346e5135378928383dd556ade0b"

mkdir -p "$output"
work="$(mktemp -d "$build_root/.app-build-XXXXXXXX")"
native_build="$work/native-build"
client_core_build="$work/client-core-build"
trap '/bin/rm -rf -- "$work"' EXIT

python3 "$repo/tools/bootstrap-deps.py"
dependency_prefix="$build_root/$target_arch/prefix"
export PKG_CONFIG_LIBDIR="$dependency_prefix/lib/pkgconfig"
export PKG_CONFIG_PATH=""
export MACOSX_DEPLOYMENT_TARGET=14.0

patches=(
  freerdp-3.35.1-karabiner-modifier-flags.patch
  freerdp-3.35.1-macremote-event-filter.patch
  freerdp-3.35.1-disconnect-key-reset.patch
  freerdp-3.35.1-macremote-clipboard-hooks.patch
  freerdp-3.35.1-gfx-capability-diagnostics.patch
  freerdp-3.35.1-shadow-input-priority.patch
  freerdp-3.35.1-mac-cursor-feedback.patch
  freerdp-3.35.1-shadow-output-geometry.patch
  freerdp-3.35.1-idle-capture-on-demand.patch
  freerdp-3.35.1-scaled-dirty-tiles.patch
  freerdp-3.35.1-mac-capture-generation.patch
  freerdp-3.35.1-mstsc-color-depth.patch
  freerdp-3.35.1-h264-streaming.patch
  freerdp-3.35.1-logon-failure-notification.patch
  freerdp-3.35.1-audio-queue-limit.patch
  freerdp-3.35.1-ack-pacing.patch
  freerdp-3.35.1-first-frame-geometry.patch
)
patch_fingerprint="$(
  for name in "$patches[@]"; do
    printf '%s\n' "$name"
    cat "$repo/patches/$name"
  done | shasum -a 256 | awk '{print $1}'
)"
# Patch fingerprints isolate cached FreeRDP source/build trees from concurrent changes.
patch_key="$(printf '%.12s' "$patch_fingerprint")"
freerdp_source="${FREERDP_SOURCE_ROOT:-$build_root/sources/FreeRDP-$version-$patch_key}"
freerdp_build="${FREERDP_BUILD_ROOT:-$build_root/$target_arch/build/freerdp-$patch_key}"
if [[ ! -d "$freerdp_source/.git" ]]; then
  if [[ -n "${FREERDP_SOURCE_ROOT:-}" || -n "${FREERDP_BUILD_ROOT:-}" ]]; then
    echo "Supplied FreeRDP source/build is missing." >&2
    exit 2
  fi
  mkdir -p "$build_root/sources"
  local_seed=""
  for existing in "$build_root"/sources/FreeRDP-"$version"-*(N); do
    if [[ -d "$existing/.git" ]] && \
       [[ "$(git -C "$existing" rev-parse HEAD 2>/dev/null || true)" == "$expected_commit" ]]; then
      local_seed="$existing"
      break
    fi
  done
  if [[ -n "$local_seed" ]]; then
    git clone -q "$local_seed" "$freerdp_source"
  else
    git clone --depth 1 --branch "$version" --recurse-submodules \
      https://github.com/FreeRDP/FreeRDP.git "$freerdp_source"
  fi
fi

actual_commit="$(git -C "$freerdp_source" rev-parse HEAD 2>/dev/null || true)"
if [[ "$actual_commit" != "$expected_commit" ]]; then
  echo "FreeRDP source is not the pinned commit $expected_commit: $freerdp_source" >&2
  exit 2
fi

source_digest() {
  {
    git -C "$freerdp_source" diff --binary HEAD
    git -C "$freerdp_source" ls-files --others --exclude-standard |
      while IFS= read -r file; do
        printf '%s\n' "$file"
        shasum -a 256 "$freerdp_source/$file"
      done
  } | shasum -a 256 | awk '{print $1}'
}

mkdir -p "$freerdp_build"
patch_stamp="$freerdp_build/.macremote-patchset"
if [[ -f "$patch_stamp" ]]; then
  expected_state="$expected_commit $freerdp_source $patch_fingerprint $(source_digest)"
  if [[ "$(cat "$patch_stamp")" != "$expected_state" ]]; then
    echo "FreeRDP patchset or cached source changed; use a clean source/build pair." >&2
    exit 2
  fi
else
  patch_index="$work/freerdp-patch-index"
  combined_patch="$work/freerdp-integrated.patch"
  GIT_INDEX_FILE="$patch_index" git -C "$freerdp_source" read-tree HEAD
  for name in "$patches[@]"; do
    patch="$repo/patches/$name"
    if ! GIT_INDEX_FILE="$patch_index" git -C "$freerdp_source" apply --cached --check "$patch"; then
      echo "Pinned FreeRDP patch failed: $name" >&2
      exit 2
    fi
    GIT_INDEX_FILE="$patch_index" git -C "$freerdp_source" apply --cached "$patch"
  done
  GIT_INDEX_FILE="$patch_index" git -C "$freerdp_source" diff --cached --binary HEAD > "$combined_patch"
  if [[ -z "$(git -C "$freerdp_source" status --porcelain)" ]]; then
    git -C "$freerdp_source" apply --check "$combined_patch"
    git -C "$freerdp_source" apply "$combined_patch"
  elif GIT_INDEX_FILE="$patch_index" git -C "$freerdp_source" diff --quiet &&
       [[ -z "$(GIT_INDEX_FILE="$patch_index" git -C "$freerdp_source" ls-files --others --exclude-standard)" ]]; then
    echo "Verified existing FreeRDP source matches the complete pinned patchset."
  else
    echo "FreeRDP checkout has unrecognized edits: $freerdp_source" >&2
    exit 2
  fi
  printf '%s %s %s %s\n' "$expected_commit" "$freerdp_source"     "$patch_fingerprint" "$(source_digest)" > "$patch_stamp"
fi

cmake -S "$freerdp_source" -B "$freerdp_build" -G Ninja \
    -DCMAKE_C_FLAGS="-I$dependency_prefix/include" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DCMAKE_PREFIX_PATH="$dependency_prefix" \
    -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
    -DOPENSSL_ROOT_DIR="$dependency_prefix" \
    -DOPENSSL_SSL_LIBRARY="$dependency_prefix/lib/libssl.3.dylib" \
    -DOPENSSL_CRYPTO_LIBRARY="$dependency_prefix/lib/libcrypto.3.dylib" \
    -DBUILD_SHARED_LIBS=ON -DWITH_SERVER=ON -DWITH_SHADOW=ON \
    -DWITH_CLIENT=OFF -DWITH_CLIENT_CHANNELS=OFF -DWITH_CLIENT_SDL=OFF \
    -DCHANNEL_URBDRC=OFF -DWITH_SAMPLE=OFF -DWITH_X11=OFF \
    -DWITH_APPLE_VIDEOTOOLBOX=ON -DWITH_FFMPEG=OFF \
    -DWITH_SWSCALE=OFF -DWITH_OPUS=ON -DWITH_OPENSSL=ON \
    -DWITH_RDPEUDP_SERVER=OFF -DCHANNEL_CLIPRDR_SERVER=ON

cmake --build "$freerdp_build" --parallel "${MACREMOTE_BUILD_JOBS:-4}" \
  --target freerdp-shadow freerdp-shadow-subsystem-impl cliprdr-server
cmake -S "$repo" -B "$native_build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DFREERDP_SOURCE_ROOT="$freerdp_source" \
  -DFREERDP_BUILD_ROOT="$freerdp_build"
cmake --build "$native_build" --parallel "${MACREMOTE_BUILD_JOBS:-4}"
ctest --test-dir "$native_build" --output-on-failure

# Build clean upstream FreeRDP 3.35.1 client tree (completely isolated from server patches).
freerdp_client_source="${FREERDP_CLIENT_SOURCE_ROOT:-$build_root/sources/FreeRDP-$version-clean}"
freerdp_client_build="${FREERDP_CLIENT_BUILD_ROOT:-$build_root/$target_arch/build/freerdp-client-$version-clean}"
if [[ ! -d "$freerdp_client_source/.git" ]]; then
  mkdir -p "$build_root/sources"
  git clone -q "$freerdp_source" "$freerdp_client_source"
  git -C "$freerdp_client_source" checkout -q --force "$expected_commit"
fi
client_commit="$(git -C "$freerdp_client_source" rev-parse HEAD 2>/dev/null || true)"
if [[ "$client_commit" != "$expected_commit" ]]; then
  echo "Client FreeRDP source is not pinned commit $expected_commit: $freerdp_client_source" >&2
  exit 2
fi
if [[ -n "$(git -C "$freerdp_client_source" status --porcelain)" ]]; then
  echo "Client FreeRDP source must remain clean upstream: $freerdp_client_source" >&2
  exit 2
fi

cmake -S "$freerdp_client_source" -B "$freerdp_client_build" -G Ninja \
  -DCMAKE_C_FLAGS="-I$dependency_prefix/include" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DCMAKE_OSX_ARCHITECTURES="$target_arch" \
  -DCMAKE_PREFIX_PATH="$dependency_prefix" \
  -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
  -DOPENSSL_ROOT_DIR="$dependency_prefix" \
  -DOPENSSL_SSL_LIBRARY="$dependency_prefix/lib/libssl.3.dylib" \
  -DOPENSSL_CRYPTO_LIBRARY="$dependency_prefix/lib/libcrypto.3.dylib" \
  -DBUILD_SHARED_LIBS=ON -DWITH_SERVER=OFF -DWITH_SHADOW=OFF -DWITH_PROXY=OFF \
  -DWITH_CLIENT=ON -DWITH_CLIENT_CHANNELS=ON -DWITH_CLIENT_COMMON=ON \
  -DWITH_CLIENT_MAC=OFF -DWITH_CLIENT_SDL=OFF -DWITH_SAMPLE=OFF -DWITH_X11=OFF \
  -DCHANNEL_URBDRC=OFF -DWITH_APPLE_VIDEOTOOLBOX=ON -DWITH_FFMPEG=OFF \
  -DWITH_SWSCALE=OFF -DWITH_CAIRO=OFF -DWITH_CUPS=OFF -DWITH_PCSC=OFF \
  -DWITH_PKCS11=OFF -DWITH_KRB5=OFF -DWITH_OPUS=ON -DWITH_OPENSSL=ON \
  -DWITH_RDPEUDP=ON -DWITH_VERBOSE_WINPR_ASSERT=OFF \
  -DWITH_UNICODE_BUILTIN=ON -DWITH_SIMD=ON

cmake --build "$freerdp_client_build" --parallel "${MACREMOTE_BUILD_JOBS:-4}" \
  --target freerdp-client

cmake -S "$repo/src/client" -B "$client_core_build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DCMAKE_OSX_ARCHITECTURES="$target_arch" \
  -DFREERDP_CLIENT_SOURCE_ROOT="$freerdp_client_source" \
  -DFREERDP_CLIENT_BUILD_ROOT="$freerdp_client_build"
cmake --build "$client_core_build" --parallel "${MACREMOTE_BUILD_JOBS:-4}"
ctest --test-dir "$client_core_build" --output-on-failure

# Validate app preference persistence without altering the user's defaults.
xcrun swiftc -O -parse-as-library -swift-version 5 \
  "$repo/apps/macos/ListenPortSettings.swift" \
  "$repo/tests/test_port_settings.swift" -o "$work/test-port-settings"
"$work/test-port-settings"

xcrun swiftc -O -parse-as-library -swift-version 5 \
  "$repo/apps/macos/Localization.swift" \
  "$repo/apps/macos/BandwidthModeSettings.swift" \
  "$repo/tests/test_bandwidth_mode_settings.swift" -o "$work/test-bandwidth-mode-settings"
"$work/test-bandwidth-mode-settings"

xcrun swiftc -O -parse-as-library -swift-version 5 \
  "$repo/apps/macos/Localization.swift" \
  "$repo/apps/macos/DisplayModels.swift" \
  "$repo/apps/macos/DisplayModeService.swift" \
  "$repo/apps/macos/DisplayModeOperations.swift" \
  "$repo/apps/macos/DisplayConfigurationStore.swift" \
  "$repo/apps/macos/ClientDevicePreferences.swift" \
  "$repo/apps/macos/BandwidthModeSettings.swift" \
  "$repo/apps/macos/DisplayOutputSettings.swift" \
  "$repo/tests/test_display_output_settings.swift" \
  -o "$work/test-display-output-settings"
"$work/test-display-output-settings"

xcrun swiftc -O -parse-as-library -swift-version 5 \
  "$repo/apps/macos/Localization.swift" \
  "$repo/apps/macos/ServerController.swift" \
  "$repo/apps/macos/BandwidthModeSettings.swift" \
  "$repo/apps/macos/ListenPortSettings.swift" \
  "$repo/apps/macos/ServerRestartPolicy.swift" \
  "$repo/tests/test_server_restart_policy.swift" \
  -o "$work/test-server-restart-policy"
"$work/test-server-restart-policy"

xcrun swiftc -O -parse-as-library -swift-version 5 \
  "$repo/apps/macos/Localization.swift" \
  "$repo/apps/macos/BandwidthModeSettings.swift" \
  "$repo/apps/macos/ClientProfileStore.swift" \
  "$repo/tests/test_client_profile_store.swift" \
  -o "$work/test-client-profile-store"
"$work/test-client-profile-store"

xcrun swiftc -O -parse-as-library -swift-version 5 \
  "$repo/apps/macos/Localization.swift" \
  "$repo/apps/macos/DesignSystem.swift" \
  "$repo/apps/macos/BandwidthModeSettings.swift" \
  "$repo/apps/macos/ClientProfileStore.swift" \
  "$repo/apps/macos/DefaultHandlerService.swift" \
  "$repo/apps/macos/ClientApp/RDPLaunchRouter.swift" \
  "$repo/apps/macos/ClientApp/GameInputController.swift" \
  "$repo/apps/macos/ClientApp/FramePresentationStats.swift" \
  "$repo/tests/test_client_launch_and_game.swift" \
  -o "$work/test-client-launch-and-game"
"$work/test-client-launch-and-game" "$repo/apps/macos/ClientApp/Info.plist"

native="$native_build/macremote"
[[ -x "$native" ]] || { echo "MacRemote native server missing" >&2; exit 2; }

# Ad-hoc signing is supported; select an identity with MACREMOTE_SIGN_IDENTITY.
if [[ "$sign_identity" != "-" ]] && ! security find-identity -v -p codesigning | \
     grep -Fq "\"$sign_identity\""; then
  echo "Signing identity not found: $sign_identity" >&2
  exit 2
fi

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
dest="$output/MacRemote-$stamp.app"
[[ ! -e "$dest" ]] || { echo "Refusing to overwrite: $dest" >&2; exit 2; }

bundle="$work/MacRemote.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$repo/apps/macos/Info.plist" "$bundle/Contents/Info.plist"
cp "$native" "$bundle/Contents/MacOS/macremote-server"
cp -R "$repo/apps/macos/Resources/"*.lproj "$bundle/Contents/Resources/"

# Include the corresponding project and third-party license texts in the App.
licenses="$bundle/Contents/Resources/Licenses"
mkdir -p "$licenses"
cp "$repo/LICENSE" "$licenses/MacRemote-PolyForm-Noncommercial-1.0.0.txt"
cp "$repo/THIRD_PARTY_NOTICES.md" "$licenses/THIRD_PARTY_NOTICES.md"
cp "$repo/licenses/third-party/"*.txt "$licenses/"
sparkle="$work/sparkle"
"$repo/tools/fetch-sparkle.sh" "$sparkle"
cp "$sparkle/LICENSE" "$licenses/Sparkle-LICENSE.txt"
/usr/libexec/PlistBuddy -c "Add :SUFeedURL string https://github.com/ahang39/MacRemote/releases/latest/download/appcast-$target_arch.xml" "$bundle/Contents/Info.plist"
sdk="$(xcrun --show-sdk-path)"
xcrun swiftc -O -swift-version 5 \
  -target ${target_arch}-apple-macos14.0 -sdk "$sdk" \
  "$repo/tools/generate-icon.swift" -o "$work/generate-icon"
"$work/generate-icon" "$work/MacRemote.iconset"
iconutil --convert icns --output \
  "$bundle/Contents/Resources/MacRemote.icns" "$work/MacRemote.iconset"
xcrun swiftc -O -parse-as-library -swift-version 5 \
  -target ${target_arch}-apple-macos14.0 -sdk "$sdk" \
  "$repo/apps/macos/Localization.swift" \
  "$repo/apps/macos/DisplayModels.swift" \
  "$repo/apps/macos/DisplayModeService.swift" \
  "$repo/apps/macos/DisplayOverrideTool.swift" \
  -o "$bundle/Contents/MacOS/macremote-display-overrides"
xcrun swiftc -O -parse-as-library -swift-version 5 \
  -target ${target_arch}-apple-macos14.0 -sdk "$sdk" \
  "$repo/apps/macos/DisplayActivationTool.swift" \
  -o "$bundle/Contents/MacOS/macremote-display-activate"

# Assemble nested standalone client app (Contents/Helpers/MacRemoteClient.app).
client_bundle="$bundle/Contents/Helpers/MacRemoteClient.app"
mkdir -p "$client_bundle/Contents/MacOS" "$client_bundle/Contents/Resources/Licenses"
cp "$repo/apps/macos/ClientApp/Info.plist" "$client_bundle/Contents/Info.plist"
cp "$bundle/Contents/Resources/MacRemote.icns" "$client_bundle/Contents/Resources/MacRemote.icns"
cp "$licenses/"* "$client_bundle/Contents/Resources/Licenses/"
cp -R "$repo/apps/macos/Resources/"*.lproj "$client_bundle/Contents/Resources/"

xcrun swiftc -O -parse-as-library -swift-version 5 \
  -target ${target_arch}-apple-macos14.0 -sdk "$sdk" \
  -import-objc-header "$repo/apps/macos/ClientApp/ClientBridge.h" \
  -I "$repo/src/client" \
  "$repo/apps/macos/Localization.swift" \
  "$repo/apps/macos/DesignSystem.swift" \
  "$repo/apps/macos/TextEditingMenu.swift" \
  "$repo/apps/macos/BandwidthModeSettings.swift" \
  "$repo/apps/macos/ClientProfileStore.swift" \
  "$repo/apps/macos/DefaultHandlerService.swift" \
  "$repo/apps/macos/ClientApp/RDPLaunchRouter.swift" \
  "$repo/apps/macos/ClientApp/GameInputController.swift" \
  "$repo/apps/macos/ClientApp/FramePresentationStats.swift" \
  "$repo/apps/macos/ClientApp/MetalSessionView.swift" \
  "$repo/apps/macos/ClientApp/SessionWindowController.swift" \
  "$repo/apps/macos/ClientApp/ClientAppMain.swift" \
  "$client_core_build/libmacremote-client-core.a" \
  "$freerdp_client_build/client/common/libfreerdp-client3.dylib" \
  "$freerdp_client_build/libfreerdp/libfreerdp3.dylib" \
  "$freerdp_client_build/winpr/libwinpr/libwinpr3.dylib" \
  -framework AppKit -framework ApplicationServices -framework Metal -framework MetalKit -framework Security -framework CoreGraphics \
  -o "$client_bundle/Contents/MacOS/MacRemoteClient"

# Recursively bundle and audit nested client app against clean client FreeRDP tree.
python3 "$repo/tools/bundle-runtime.py" "$client_bundle" --role client \
  --freerdp-build "$freerdp_client_build" --dependency-prefix "$dependency_prefix"

# Recursively bundle and audit outer server app against patched server FreeRDP tree.
python3 "$repo/tools/bundle-runtime.py" "$bundle" --role server \
  --freerdp-build "$freerdp_build" --dependency-prefix "$dependency_prefix"

# Keep Sparkle's versioned framework structure and helpers intact.
ditto "$sparkle/Sparkle.framework" "$bundle/Contents/Frameworks/Sparkle.framework"
xcrun swiftc -O -parse-as-library -swift-version 5 \
  -target ${target_arch}-apple-macos14.0 -sdk "$sdk" \
  "$repo/apps/macos/Localization.swift" \
  "$repo/apps/macos/DesignSystem.swift" \
  "$repo/apps/macos/TextEditingMenu.swift" \
  -F "$sparkle" -framework Sparkle -Xlinker -headerpad_max_install_names \
  "$repo/apps/macos/UpdateController.swift" \
  "$repo/apps/macos/MacRemoteApp.swift" \
  "$repo/apps/macos/MacRemoteDelegate.swift" \
  "$repo/apps/macos/MacRemoteMenu.swift" \
  "$repo/apps/macos/ClientProfileStore.swift" \
  "$repo/apps/macos/DefaultHandlerService.swift" \
  "$repo/apps/macos/ServerController.swift" \
  "$repo/apps/macos/BandwidthModeSettings.swift" \
  "$repo/apps/macos/ListenPortSettings.swift" \
  "$repo/apps/macos/DisplayModels.swift" \
  "$repo/apps/macos/DisplayModeService.swift" \
  "$repo/apps/macos/DisplayModeOperations.swift" \
  "$repo/apps/macos/DisplayConfigurationStore.swift" \
  "$repo/apps/macos/ClientDevicePreferences.swift" \
  "$repo/apps/macos/DisplayOutputSettings.swift" \
  "$repo/apps/macos/EditableResolutionComboBox.swift" \
  "$repo/apps/macos/ServerRestartPolicy.swift" \
  -o "$bundle/Contents/MacOS/MacRemote"
install_name_tool -change '@rpath/Sparkle.framework/Versions/B/Sparkle' '@executable_path/../Frameworks/Sparkle.framework/Versions/B/Sparkle' "$bundle/Contents/MacOS/MacRemote"
# Audit the final main executable after linking Sparkle.
python3 - "$repo/tools" "$bundle" <<'PY_AUDIT'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import importlib
runtime = importlib.import_module("bundle-runtime")
bundle = Path(sys.argv[2]).resolve()
main = bundle / "Contents/MacOS/MacRemote"
runtime.relocate(main, {})
runtime.audit(main, bundle / "Contents/Frameworks", main.parent)
assert runtime.minimum_macos(main) <= (14, 0)
PY_AUDIT
"$repo/tools/sign-sparkle.sh" "$bundle/Contents/Frameworks/Sparkle.framework" --sign "$sign_identity"

# Sign strictly inside-out: nested MacRemoteClient.app first, then outer MacRemote.app.
for dylib in "$client_bundle"/Contents/Frameworks/*.dylib "$client_bundle"/Contents/Frameworks/ossl-modules/*.dylib; do
  codesign --force --options runtime --sign "$sign_identity" "$dylib" >/dev/null
done
codesign --force --options runtime \
  --entitlements "$repo/apps/macos/server-dev.entitlements" \
  --sign "$sign_identity" "$client_bundle/Contents/MacOS/MacRemoteClient"
codesign --force --options runtime \
  --entitlements "$repo/apps/macos/server-dev.entitlements" \
  --sign "$sign_identity" "$client_bundle"
codesign --verify --deep --strict --verbose=2 "$client_bundle"
plutil -lint "$client_bundle/Contents/Info.plist"
# Exercise the signed, relocated client runtime, not the build-tree libraries.
"$client_bundle/Contents/MacOS/MacRemoteClient" --crypto-self-test

for dylib in "$bundle"/Contents/Frameworks/*.dylib "$bundle"/Contents/Frameworks/ossl-modules/*.dylib; do
  codesign --force --options runtime --sign "$sign_identity" "$dylib" >/dev/null
done
codesign --force --options runtime \
  --entitlements "$repo/apps/macos/server-dev.entitlements" \
  --sign "$sign_identity" "$bundle/Contents/MacOS/macremote-server"
codesign --force --options runtime --sign "$sign_identity" \
  "$bundle/Contents/MacOS/macremote-display-overrides"
codesign --force --options runtime --sign "$sign_identity" \
  "$bundle/Contents/MacOS/macremote-display-activate"
codesign --force --options runtime --entitlements "$repo/apps/macos/server-dev.entitlements" --sign "$sign_identity" \
  "$bundle/Contents/MacOS/MacRemote"
codesign --force --options runtime --entitlements "$repo/apps/macos/server-dev.entitlements" --sign "$sign_identity" "$bundle"
codesign --verify --deep --strict --verbose=2 "$bundle"
plutil -lint "$bundle/Contents/Info.plist"
"$bundle/Contents/MacOS/MacRemote" --update-self-test
"$bundle/Contents/MacOS/macremote-server" version
"$bundle/Contents/MacOS/macremote-server" doctor
[[ -s "$bundle/Contents/Resources/MacRemote.icns" ]] || {
  echo "App icon is missing" >&2; exit 2
}
mv -n "$bundle" "$dest"
echo "MACREMOTE_APP=$dest"
echo "Standalone App: FreeRDP and all transitive dylibs embedded."
echo "Signed with: $sign_identity"
