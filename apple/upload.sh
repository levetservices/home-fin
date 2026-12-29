#!/usr/bin/env bash
# Build Home Fin on this Mac and upload it to TestFlight, without waiting for GitHub's Macs.
#
#   apple/upload.sh TEAM_ID [both|iOS|macOS]
#
# Needs Xcode 26, signed in to the Apple Developer account (Xcode → Settings → Accounts), and
# Homebrew. Builds a fresh copy of the fix/downloads branch (or $BRANCH) in a temporary folder.
set -euo pipefail

TEAM_ID="${1:?Usage: upload.sh TEAM_ID [both|iOS|macOS]}"
WHICH="${2:-both}"
case "$WHICH" in
    both) PLATFORMS="iOS macOS" ;;
    iOS | macOS) PLATFORMS="$WHICH" ;;
    *) echo "Choose both, iOS or macOS" >&2; exit 1 ;;
esac
BRANCH="${BRANCH:-fix/downloads}"
REPO=levetservices/home-fin

command -v xcodegen >/dev/null || brew install xcodegen </dev/null

# TestFlight wants every build number higher than the last. GitHub's are its run numbers, so go just
# above the latest: 14.1229, 14.1230… (counting minutes).
RUN=$(curl -fsSL "https://api.github.com/repos/$REPO/actions/workflows/apple-testflight.yml/runs?per_page=1" \
    | sed -n 's/^ *"run_number": \([0-9]*\),*$/\1/p' | head -1)
[ -n "$RUN" ] || { echo "Couldn't read the latest build number from GitHub" >&2; exit 1; }
BUILD="$RUN.$((($(date +%s) - 1798500000) / 60))"

DIR=$(mktemp -d "$HOME/homefin-build-XXXX")
trap 'echo "Build files are in $DIR (safe to delete)."' EXIT
git clone -q --depth 1 -b "$BRANCH" "https://github.com/$REPO.git" "$DIR/src"
cd "$DIR/src/apple"
echo "Building $(git log -1 --format='%h %s') as build $BUILD"
xcodegen -q

cat > Export.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>app-store-connect</string>
<key>destination</key><string>upload</string>
<key>teamID</key><string>$TEAM_ID</string>
<key>signingStyle</key><string>automatic</string>
<key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST

for PLATFORM in $PLATFORMS; do
    # Signed for real at the upload step. The Mac app gets a throwaway signature first so that its
    # sandbox entitlements stay with it.
    if [ "$PLATFORM" = iOS ]; then SIGNING=(CODE_SIGNING_ALLOWED=NO); else SIGNING=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-); fi
    echo "== $PLATFORM: building (a few minutes)"
    if ! xcodebuild archive -project HomeFin.xcodeproj -scheme HomeFin -configuration Release \
        -destination "generic/platform=$PLATFORM" -archivePath "build/$PLATFORM.xcarchive" \
        CURRENT_PROJECT_VERSION="$BUILD" "${SIGNING[@]}" </dev/null >"$PLATFORM-build.log" 2>&1; then
        grep -E 'error:' "$PLATFORM-build.log" | sort -u | head -20
        echo "== $PLATFORM: BUILD FAILED"; exit 1
    fi
    echo "== $PLATFORM: uploading"
    if ! xcodebuild -exportArchive -archivePath "build/$PLATFORM.xcarchive" -exportOptionsPlist Export.plist \
        -exportPath "build/$PLATFORM" -allowProvisioningUpdates </dev/null >"$PLATFORM-upload.log" 2>&1; then
        grep -iE 'error' "$PLATFORM-upload.log" | sort -u | head -20
        echo "== $PLATFORM: UPLOAD FAILED"; exit 1
    fi
    echo "== $PLATFORM: UPLOADED as build $BUILD"
done
