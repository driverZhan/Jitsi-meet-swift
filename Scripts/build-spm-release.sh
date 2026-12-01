#!/usr/bin/env bash
# Refresh the binary SPM package under `spm/` from the artifacts in `dist/`.
#
#   ./Scripts/build-xcframework.sh     # produces dist/LJMeet.xcframework + JS bundle
#   ./Scripts/build-spm-release.sh     # zips it, rewrites spm/Package.swift, copies the bundle
#
# The script does NOT upload anything. Publish `spm/` as its own git repository (or a
# dedicated branch) with a version tag matching the release URL in spm/Package.swift,
# and attach dist/LJMeet.xcframework.zip to that tag on the source repository.
set -euo pipefail
cd "$(dirname "$0")/.."

DIST=dist
SPM=spm
MANIFEST="$SPM/Package.swift"
ZIP_NAME=LJMeet.xcframework.zip
ZIP="$DIST/$ZIP_NAME"
TAG="${SPM_TAG:-1.0.9}"
RELEASE_REPO="${SPM_RELEASE_REPO:-https://github.com/driverZhan/Jitsi-meet-swift}"

[ -d "$DIST/LJMeet.xcframework" ] || { echo "error: run build-xcframework.sh first" >&2; exit 1; }
[ -f "$MANIFEST" ] || { echo "error: missing $MANIFEST" >&2; exit 1; }

# Reproducible-enough zip: sorted paths, no macOS metadata. SwiftPM checksums the bytes.
rm -f "$ZIP"
( cd "$DIST" && zip -qry "$ZIP_NAME" LJMeet.xcframework -x '*.DS_Store' )
LJMEET_SHA=$(shasum -a 256 "$ZIP" | awk '{print $1}')

# The WebRTC binary is fetched from Jitsi's official release; recompute its checksum so a
# version bump is caught here instead of at the consumer's first `swift build`.
WEBRTC_URL="https://github.com/jitsi/webrtc/releases/download/v155.0.1/WebRTC.xcframework.zip"
WEBRTC_SHA=$(curl -sL --fail --max-time 600 "$WEBRTC_URL" | shasum -a 256 | awk '{print $1}')
[ -n "$WEBRTC_SHA" ] || { echo "error: could not checksum WebRTC release" >&2; exit 1; }

python3 - "$MANIFEST" "$LJMEET_SHA" "$WEBRTC_SHA" "$TAG" "$RELEASE_REPO" <<'PY'
import pathlib, re, sys
path = pathlib.Path(sys.argv[1])
ljmeet_sha, webrtc_sha, tag, repo = sys.argv[2:6]
text = path.read_text()
text = re.sub(
    r'(name: "LJMeetBinary",\n\s+url: ")[^"]+(",\n\s+checksum: ")[0-9a-f]+(")',
    lambda m: m.group(1) + f"{repo}/releases/download/{tag}/LJMeet.xcframework.zip" + m.group(2) + ljmeet_sha + m.group(3),
    text,
)
# Only the checksum changes for WebRTC; its URL is pinned to the official release above.
text = re.sub(
    r'(releases/download/v155\.0\.1/WebRTC\.xcframework\.zip",\n\s+checksum: ")[0-9a-f]+(")',
    lambda m: m.group(1) + webrtc_sha + m.group(2),
    text,
)
path.write_text(text)
PY

# Keep the JS bundle in the SPM package in sync with the framework build. The target ships
# the folder contents (`Resources/js`), so SwiftPM itself packages it as
# LJMeet_LJMeetResources.bundle — the name the framework probes for.
rm -rf "$SPM/Sources/LJMeetResources/Resources/js"
mkdir -p "$SPM/Sources/LJMeetResources/Resources"
cp -R "$DIST/LJMeet_LJMeet.bundle/js" "$SPM/Sources/LJMeetResources/Resources/js"

echo
echo "binary SPM package refreshed:"
printf '  %-32s %s\n' "$ZIP" "$(du -sh "$ZIP" | cut -f1)"
printf '  %-32s %s\n' 'LJMeet checksum' "$LJMEET_SHA"
printf '  %-32s %s\n' 'WebRTC checksum' "$WEBRTC_SHA"
echo
echo "next: push spm/ to its release repo at tag $TAG and attach $ZIP to the tag"
