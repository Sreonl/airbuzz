#!/usr/bin/env bash
# Builds Golden Gate's C core (with Mbed TLS, lwIP and smo) for iPhone as one static library:
#   ios/build/goldengate/libgoldengate.a, plus the generated headers in ios/build/goldengate/include.
# Source: the third_party/golden-gate submodule (commit b8a6f25). Skips the build when the library is newer
# than this script. Xcode runs it before compiling the app; it can also be run by hand.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
out="$repo/ios/build/goldengate"
work="$out/cmake"
lib="$out/libgoldengate.a"

# Xcode's build environment sets SDK and toolchain variables that confuse a nested CMake build.
unset SDKROOT IPHONEOS_DEPLOYMENT_TARGET MACOSX_DEPLOYMENT_TARGET ARCHS PLATFORM_NAME

if [[ -f "$lib" && "$lib" -nt "$here/build.sh" && "$lib" -nt "$here/CMakeLists.txt" ]]; then
  exit 0
fi

gg="$repo/third_party/golden-gate"
if [[ ! -f "$gg/external/mbedtls/include/mbedtls/ssl.h" || ! -f "$gg/external/lwip/src/core/udp.c" ]]; then
  git -C "$repo" submodule update --init third_party/golden-gate
  git -C "$gg" submodule update --init external/lwip external/mbedtls
fi

cmake=$(command -v cmake || echo /opt/homebrew/bin/cmake)
rm -rf "$work"
"$cmake" -S "$here" -B "$work" -G Xcode -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=27.0 >/dev/null
xcodebuild -project "$work/airbuzz_goldengate_ios.xcodeproj" -target GoldenGateXP -configuration Release \
  -sdk iphoneos -quiet DISABLE_MANUAL_TARGET_ORDER_BUILD_WARNING=YES 2>&1 | grep -v "warning:" || true

built="$work/gg/lib-iphoneos/Release/GoldenGateXP.framework/GoldenGateXP"
[[ -f "$built" ]] || { echo "Golden Gate build failed" >&2; exit 1; }
mkdir -p "$out/include/config" "$out/include/xp/common"
# Upstream's bundle leaves out lwIP's network-interface glue (gg-lwip-netif), which the IPv4 stack needs.
libtool -static -no_warning_for_no_symbols -o "$lib" "$built" "$work/gg/lib-iphoneos/Release/libgg-lwip-netif.a"
cp "$work/gg/config/lwipopts.h" "$out/include/config/"
cp "$work/gg/common/xp/common/gg_version_info.h" "$out/include/xp/common/"
echo "Built $lib"
