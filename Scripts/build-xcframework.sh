#!/usr/bin/env bash
# Package the SDK as ONE distributable xcframework.
#
# The seven Swift modules are compiled together into a single `LJMeet` module, so an
# integrator links one static framework and imports one module. WebRTC is deliberately not
# embedded: the host app provides it as an SPM binary target or the JitsiWebRTC CocoaPods
# pod (LJMeet.podspec declares it as a dependency; see the generated INTEGRATION.txt).
#
#   ./Scripts/build-xcframework.sh
#   DIST=/tmp/sdk ./Scripts/build-xcframework.sh
set -euo pipefail
cd "$(dirname "$0")/.."

MODULE=LJMeet
SOURCE_MODULES=(JitsiCore JitsiMedia JitsiJSRuntime JitsiUI JitsiCall JitsiMeetSDK JitsiObjC JitsiMeetExample)
RESOURCE_TARGET=LJMeet
DIST="${DIST:-dist}"
STAGE=.build/single-xcframework-stage
UNIFIED=.build/unified-package
VERSION="${DEMO_VERSION:-1.0}"

rm -rf "$STAGE" "$DIST" "$UNIFIED"
mkdir -p "$STAGE" "$DIST" "$UNIFIED/Sources/$MODULE" "$UNIFIED/Frameworks"

# ---------------------------------------------------------------------------
# One module: flatten every public source file into a single target and drop the
# cross-module imports (they no longer exist inside the merged module). `@_exported` lines
# from the umbrella go too.
# ---------------------------------------------------------------------------
for module in "${SOURCE_MODULES[@]}"; do
  find "Sources/$module" -name '*.swift' -print0 | while IFS= read -r -d '' file; do
    cp "$file" "$UNIFIED/Sources/$MODULE/$(basename "$file")"
  done
done

DUPLICATES=$(find "$UNIFIED/Sources/$MODULE" -maxdepth 1 -name '*.swift' -exec basename {} \; | sort | uniq -d)
if [ -n "$DUPLICATES" ]; then
  echo "error: two source files share a name; flattening would drop one:" >&2
  echo "$DUPLICATES" >&2
  exit 1
fi

find "$UNIFIED/Sources/$MODULE" -name '*.swift' -exec sed -i '' -E \
  '/^(@_exported )?import Jitsi(Core|Media|JSRuntime|UI|Call|MeetSDK|ObjC)$/d' {} +

cp -R Sources/JitsiJSRuntime/Resources "$UNIFIED/Sources/$MODULE/Resources"
# WebRTC is only needed to compile the backend here; it is not part of the deliverable.
cp -R Frameworks/WebRTC.xcframework "$UNIFIED/Frameworks/"

cat >"$UNIFIED/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription

let settings: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "LJMeet",
    platforms: [.iOS("15.0")],
    products: [.library(name: "LJMeet", type: .static, targets: ["LJMeet"])],
    targets: [
        .binaryTarget(name: "WebRTC", path: "Frameworks/WebRTC.xcframework"),
        .target(
            name: "LJMeet",
            dependencies: ["WebRTC"],
            resources: [.copy("Resources/js")],
            swiftSettings: settings
        )
    ]
)
SWIFT

# ---------------------------------------------------------------------------
# Build one platform slice, including the ObjC compatibility header.
# ---------------------------------------------------------------------------
build_platform() { # $1 = slice id, $2 = swift triple, $3 = sdk, $4 = module suffix, $5 = plist platform
  local slice="$1" triple="$2" sdk="$3" suffix="$4" plist_platform="$5"
  local out="$STAGE/$slice"
  mkdir -p "$out"

  swift build --package-path "$UNIFIED" --configuration release \
    --triple "$triple" --sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" \
    -Xswiftc -emit-objc-header \
    -Xswiftc -emit-objc-header-path -Xswiftc "$out/$MODULE-Swift.h"

  # Depending on the build system SwiftPM may move (or re-point) the ObjC header into its
  # intermediates directory instead of honouring -emit-objc-header-path. 先在本次 triple
  # 的作用域内找，避免多 triple 顺序构建时命中前一个 slice 的同名产物。
  if [ ! -f "$out/$MODULE-Swift.h" ]; then
    local generated
    generated=$(find "$UNIFIED/.build/$triple" -name "$MODULE-Swift.h" -print -quit 2>/dev/null || true)
    if [ -z "$generated" ]; then
      generated=$(find "$UNIFIED/.build" -name "$MODULE-Swift.h" -print -quit 2>/dev/null || true)
    fi
    [ -n "$generated" ] && cp "$generated" "$out/$MODULE-Swift.h"
  fi

  # SwiftPM 产物目录布局随工具链版本不同，且目录名会去掉 triple 里的版本号
  # （arm64-apple-ios15.0 -> arm64-apple-ios）。必须用 --show-bin-path 精确取本次
  # triple 的产物目录：多个 slice 顺序构建时 .build 下会同时存在多个 lib$MODULE.a，
  # 全局 find -quit 会命中第一个（device arm64），导致模拟器/x86_64 slice 拷错库，
  # 最终 lipo 合并时报 "have the same architectures (arm64)"。
  local products
  products=$(swift build --package-path "$UNIFIED" --configuration release --triple "$triple" --show-bin-path 2>/dev/null || true)
  if [ -z "$products" ] || [ ! -f "$products/lib$MODULE.a" ]; then
    echo "error: lib$MODULE.a not found for $triple (bin path: ${products:-<none>})" >&2
    exit 1
  fi

  local fw="$out/$MODULE.framework"
  mkdir -p "$fw/Modules/$MODULE.swiftmodule" "$fw/Headers"
  cp "$products/lib$MODULE.a" "$fw/$MODULE"
  # swiftmodule 输出位置随 SwiftPM 版本不同，全部按文件名搜索定位：
  #   新 SwiftPM（Xcode 27）：.build/release/LJMeet.swiftmodule/<triple>.{swiftmodule,swiftdoc,abi.json}
  #   旧 SwiftPM（Xcode ≤26）：.build/<triple>/release/{Modules/,}LJMeet.swiftmodule（单文件，
  #   不在 lib 旁边）。优先在本次 triple 的作用域内找，防止多 triple 顺序构建时命中
  #   前一个 slice 的同名单文件模块。
  local dstmod="$fw/Modules/$MODULE.swiftmodule"
  mkdir -p "$dstmod"
  local srcmod found=0 base
  for base in "$UNIFIED/.build/$triple" "$UNIFIED/.build"; do
    # 目录布局：包含 <triple>.swiftmodule 的目录，连同 swiftdoc/abi.json 一起拷
    srcmod=$(find "$base" -type f -name "$suffix.swiftmodule" -print -quit 2>/dev/null || true)
    if [ -n "$srcmod" ]; then
      local srcmoddir
      srcmoddir=$(dirname "$srcmod")
      cp "$srcmoddir/$suffix.swiftmodule" "$dstmod/"
      cp "$srcmoddir/$suffix.swiftdoc" "$dstmod/" 2>/dev/null || true
      cp "$srcmoddir/$suffix.abi.json" "$dstmod/" 2>/dev/null || true
      found=1
      break
    fi
    # 单文件布局：LJMeet.swiftmodule + 旁路 LJMeet.swiftdoc，重命名为 triple 名落盘
    srcmod=$(find "$base" -type f -name "$MODULE.swiftmodule" -print -quit 2>/dev/null || true)
    if [ -n "$srcmod" ]; then
      cp "$srcmod" "$dstmod/$suffix.swiftmodule"
      cp "${srcmod%.swiftmodule}.swiftdoc" "$dstmod/$suffix.swiftdoc" 2>/dev/null || true
      found=1
      break
    fi
  done
  if [ "$found" != 1 ]; then
    echo "error: cannot locate $MODULE swiftmodule output under $UNIFIED/.build" >&2
    exit 1
  fi

  if [ ! -f "$out/$MODULE-Swift.h" ]; then
    echo "error: $MODULE-Swift.h was not generated for $slice" >&2
    exit 1
  fi
  cp "$out/$MODULE-Swift.h" "$fw/Headers/"
  # Swift 6.4 的 -emit-objc-header 产物自带架构守卫（首行 `#if 0`，次行
  # `#elif defined(__arm64__) && __arm64__`）。模拟器 slice 同时含 arm64 与 x86_64，
  # 两个架构生成的头文件除这一行守卫外逐字节相同——把守卫拓宽为双架构，否则 x86_64
  # 编译直接落进内层 `#error unsupported Swift architecture`。
  local hdr="$fw/Headers/$MODULE-Swift.h"
  awk '{ if ($0 == "#elif defined(__arm64__) && __arm64__") print "#elif (defined(__arm64__) && __arm64__) || (defined(__x86_64__) && __x86_64__)"; else print }' \
    "$hdr" > "$hdr.tmp" && mv "$hdr.tmp" "$hdr"
  cat >"$fw/Headers/$MODULE.h" <<HEADER
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "$MODULE-Swift.h"
HEADER
  cat >"$fw/Modules/module.modulemap" <<MODULEMAP
framework module $MODULE {
  umbrella header "$MODULE.h"
  export *
  module * { export * }
}
MODULEMAP

  cat >"$fw/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$MODULE</string>
  <key>CFBundleIdentifier</key><string>org.jitsi.swift.$MODULE</string>
  <key>CFBundleName</key><string>$MODULE</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$plist_platform</string></array>
  <key>MinimumOSVersion</key><string>15.0</string>
</dict>
</plist>
PLIST

  # A static framework cannot carry resources that reach the app by itself. Ship the JS
  # bundle beside the framework; the app adds it to Copy Bundle Resources. bundle 位置
  # 同样随 SwiftPM 版本变化，先看 products 目录，找不到再按名字搜索（优先本次 triple）。
  local bundle="$products/${RESOURCE_TARGET}_${RESOURCE_TARGET}.bundle"
  if [ ! -d "$bundle" ]; then
    bundle=$(find "$UNIFIED/.build/$triple" -type d -name "${RESOURCE_TARGET}_${RESOURCE_TARGET}.bundle" -print -quit 2>/dev/null || true)
  fi
  if [ ! -d "$bundle" ]; then
    bundle=$(find "$UNIFIED/.build" -type d -name "${RESOURCE_TARGET}_${RESOURCE_TARGET}.bundle" -print -quit 2>/dev/null || true)
  fi
  if [ -n "$bundle" ] && [ -d "$bundle" ]; then
    cp -R "$bundle" "$out/"
  fi
}

build_platform ios-arm64 arm64-apple-ios15.0 iphoneos arm64-apple-ios iPhoneOS
build_platform ios-arm64-simulator arm64-apple-ios15.0-simulator iphonesimulator arm64-apple-ios-simulator iPhoneSimulator

# The simulator slice must cover both arm64 and x86_64: consumers build the simulator
# for either architecture (Intel hosts, Rosetta, and `pod lib lint`, which uses a
# generic destination). Build the x86_64 triple too, lipo the two static archives into
# one fat binary, and keep both triple-named swiftmodules side by side in the module dir.
build_platform ios-x86_64-simulator x86_64-apple-ios15.0-simulator iphonesimulator x86_64-apple-ios-simulator iPhoneSimulator
lipo -create \
  "$STAGE/ios-arm64-simulator/$MODULE.framework/$MODULE" \
  "$STAGE/ios-x86_64-simulator/$MODULE.framework/$MODULE" \
  -output "$STAGE/ios-arm64-simulator/$MODULE.framework/$MODULE"
MODDIR="$STAGE/ios-arm64-simulator/$MODULE.framework/Modules/$MODULE.swiftmodule"
cp "$STAGE/ios-x86_64-simulator/$MODULE.framework/Modules/$MODULE.swiftmodule/"* "$MODDIR/"
rm -rf "$STAGE/ios-x86_64-simulator"

# ---------------------------------------------------------------------------
# Single xcframework container.
# ---------------------------------------------------------------------------
OUT="$DIST/$MODULE.xcframework"
mkdir -p "$OUT/ios-arm64" "$OUT/ios-arm64-simulator"
cp -R "$STAGE/ios-arm64/$MODULE.framework" "$OUT/ios-arm64/"
cp -R "$STAGE/ios-arm64-simulator/$MODULE.framework" "$OUT/ios-arm64-simulator/"
cat >"$OUT/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundlePackageType</key><string>XFWK</string>
  <key>XCFrameworkFormatVersion</key><string>1.0</string>
  <key>AvailableLibraries</key>
  <array>
    <dict>
      <key>BinaryPath</key><string>$MODULE.framework/$MODULE</string>
      <key>LibraryIdentifier</key><string>ios-arm64</string>
      <key>LibraryPath</key><string>$MODULE.framework</string>
      <key>SupportedArchitectures</key><array><string>arm64</string></array>
      <key>SupportedPlatform</key><string>ios</string>
    </dict>
    <dict>
      <key>BinaryPath</key><string>$MODULE.framework/$MODULE</string>
      <key>LibraryIdentifier</key><string>ios-arm64-simulator</string>
      <key>LibraryPath</key><string>$MODULE.framework</string>
      <key>SupportedArchitectures</key><array><string>arm64</string><string>x86_64</string></array>
      <key>SupportedPlatform</key><string>ios</string>
      <key>SupportedPlatformVariant</key><string>simulator</string>
    </dict>
  </array>
</dict>
</plist>
PLIST

# One copy of the JS bundle for the app's Resources; both slices carry the same files.
BUNDLE="$STAGE/ios-arm64/${RESOURCE_TARGET}_${RESOURCE_TARGET}.bundle"
if [ -d "$BUNDLE" ]; then
  cp -R "$BUNDLE" "$DIST/"
fi
cp Frameworks/WebRTC-LICENSE.txt "$DIST/" 2>/dev/null || true

cat >"$DIST/INTEGRATION.txt" <<'TXT'
LJMeet — single static xcframework
==================================

Contents
--------
  LJMeet.xcframework         one static framework (device arm64 + universal arm64/x86_64 simulator)
  LJMeet_LJMeet.bundle       JS runtime resources; Copy Bundle Resources for pod/manual integration
  WebRTC-LICENSE.txt         provenance of the WebRTC build this was compiled against

WebRTC is NOT inside the framework. Link the same build described in WebRTC-LICENSE.txt
through an SPM binary target, or integrate via the LJMeet CocoaPods pod, which declares
JitsiWebRTC (the M155 build this framework was compiled against) as a dependency.
At minimum the app must link: WebRTC, AVFoundation, CoreMedia, CoreVideo, Accelerate,
CoreImage, JavaScriptCore, ReplayKit, SwiftUI, UIKit.

CocoaPods (binary pod)
----------------------
  use_frameworks! :linkage => :static

  target 'YourApp' do
    pod 'LJMeet'    # this xcframework + the JS bundle; pulls in JitsiWebRTC
  end

  LJMeet.podspec vendors this xcframework and ships the JS bundle via s.resources —
  the SDK probes the app root for LJMeet_LJMeet.bundle by name, so no shim is needed.
  LJMeet is static (linked, never embedded); the JitsiWebRTC dependency provides the
  WebRTC dynamic framework, which CocoaPods embeds and signs automatically. NOTE: trunk
  JitsiWebRTC (155.0.1) declares ios 14.0, below Xcode 27's 15.0 deployment floor — hosts
  on current toolchains need a post_install bump or a spec that declares 15.0. Bump the
  podspec version after every rebuild.

Lint the podspec (from the repo root)
-------------------------------------
  pod lib lint LJMeet.podspec --allow-warnings

Swift Package Manager (binary package)
--------------------------------------
  // Package.swift of the host app; <spm-repo> is wherever spm/ is published:
  .package(url: "https://github.com/<owner>/<spm-repo>", from: "1.0.9"),
  .target(name: "YourApp", dependencies: [.product(name: "LJMeet", package: "<spm-repo>")]),

  // then in Swift:
  import LJMeet

  `spm/` in this repository is that package: one binary target for LJMeet.xcframework.zip
  (attached to the release tag of this repository), one for the WebRTC build above
  (fetched from Jitsi's official release, embedded and signed by SwiftPM), and a resource
  target that ships the JS bundle as LJMeet_LJMeetResources.bundle. Nothing to add by
  hand — no framework in "Embedded Content", no resource in Copy Bundle Resources.

  SwiftPM has no "package in a subdirectory", so publish spm/ as its own repository (or a
  dedicated branch) and tag it with the same version as the release that carries
  LJMeet.xcframework.zip. After every rebuild run:

    ./Scripts/build-xcframework.sh && ./Scripts/build-spm-release.sh

Swift
-----
  import LJMeet                       // re-exports every SDK module

  The module ships as a binary .swiftmodule (no .swiftinterface), so build the host app with
  the same Xcode/Swift version that produced this framework. Packaging with the OLDEST
  supported Xcode makes the artifact consumable by both old and new hosts (newer compilers
  read older swiftmodules; the reverse is not true — a Xcode 27.1/Swift 6.4 build fails on
  Xcode 26.3 hosts with CoreAudioTypes/UIUtilities/AudioUnit auto-link warnings and
  Undefined symbol errors for the CoreMedia CMTime Swift extensions). Or rebuild from the
  source package with the host's toolchain.

Objective-C
-----------
  #import <LJMeet/LJMeet-Swift.h>
  // JitsiSDK.shared, settable JitsiSDKDelegate, completion blocks on the main queue.

Build settings (framework / manual integration only)
----------------------------------------------------
  * Add the xcframework under "Frameworks, Libraries and Embedded Content" (Do Not Embed;
    it is static). Embedding the WebRTC framework remains the single signed binary.
  * Add LJMeet_LJMeet.bundle to the app target's Copy Bundle Resources.
  * Set an App Group on the app and on its Broadcast Upload Extension, then assign the same
    id to ScreenShareConfiguration.appGroupIdentifier / the extension template. ReplayKit
    needs the extension; without it the screen-share track stays empty.
TXT

echo
echo "packaged into $DIST/"
printf '  %-30s %s\n' "$MODULE.xcframework" "$(du -sh "$OUT" | cut -f1)"
[ -d "$DIST/${RESOURCE_TARGET}_${RESOURCE_TARGET}.bundle" ] && \
  printf '  %-30s %s\n' "${RESOURCE_TARGET}_${RESOURCE_TARGET}.bundle" "$(du -sh "$DIST/${RESOURCE_TARGET}_${RESOURCE_TARGET}.bundle" | cut -f1)"
echo
echo "WebRTC is intentionally excluded; see $DIST/INTEGRATION.txt."
