#!/usr/bin/env bash
# Builds build/macrest.app, signed with the local identity from make-signing-identity.sh (ad-hoc if absent). Optionally bundle restic: RESTIC_BIN=$(which restic) scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"

# Use the exact release tag. A copy without .git can supply both values from its source checkout.
tag="${MACREST_RELEASE_TAG:-}"
pattern='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc[1-9][0-9]*)?$'
if [[ -n "$tag" && ! "$tag" =~ $pattern ]]; then
  echo "Expected a release tag like v0.1.0-rc1 or v0.1.0, got '$tag'" >&2
  exit 1
fi
if [[ -e .git ]]; then
  GIT_COMMIT="$(git rev-parse --short=12 HEAD)"
  changes="$(git status --porcelain)"
  if [[ -n "$changes" ]]; then
    GIT_COMMIT="$GIT_COMMIT-dirty"
  elif [[ -n "$tag" ]]; then
    if [[ "$(git rev-parse --verify "refs/tags/$tag^{commit}")" != "$(git rev-parse HEAD)" ]]; then
      echo "Release tag $tag does not point to HEAD" >&2
      exit 1
    fi
  else
    while read -r candidate; do
      if [[ "$candidate" =~ $pattern ]]; then tag="$candidate"; break; fi
    done < <(git -c versionsort.suffix=-rc tag --points-at HEAD --sort=-version:refname 'v*')
  fi
fi
GIT_COMMIT="${GIT_COMMIT:-unknown}"
if [[ -n "$tag" && ( "$GIT_COMMIT" == *-dirty || "$GIT_COMMIT" == unknown ) ]]; then
  echo "Cannot stamp release $tag from $GIT_COMMIT" >&2
  exit 1
fi

# selfcheck uses @testable import, which release builds reject: build only the shipped products
swift build -c "$CONFIG" --product macrest
swift build -c "$CONFIG" --product macrest-run
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

APP="build/macrest.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/macrest" "$APP/Contents/MacOS/macrest"
cp "$BIN/macrest-run" "$APP/Contents/MacOS/macrest-run"
cp Resources/macrest.icns "$APP/Contents/Resources/macrest.icns"
cp -R Resources/excludes "$APP/Contents/Resources/excludes"
cp -R Resources/*.lproj "$APP/Contents/Resources/"
# The one background item (SMAppService.agent), DECISIONS 20.
mkdir -p "$APP/Contents/Library/LaunchAgents"
cp Resources/LaunchAgents/io.github.zblach.macrest.tick.plist "$APP/Contents/Library/LaunchAgents/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.zblach.macrest</string>
  <key>CFBundleIconFile</key><string>macrest</string>
  <key>CFBundleName</key><string>macrest</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>macrest</string>
  <key>CFBundleExecutable</key><string>macrest</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Build number: the commit count (BUILD_NUMBER overrides it, e.g. when building from a copy without .git).
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
if [[ -n "$tag" ]]; then
  # Keep the macOS version numeric and preserve the full tag for display.
  version="${tag#v}"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${version%-rc*}" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :MacrestReleaseTag string $tag" "$APP/Contents/Info.plist"
fi
/usr/libexec/PlistBuddy -c "Add :MacrestGitCommit string $GIT_COMMIT" "$APP/Contents/Info.plist"

if [[ -n "${RESTIC_BIN:-}" ]]; then
  cp "$RESTIC_BIN" "$APP/Contents/Resources/restic"
fi

# A stable identity keeps privacy grants (Full Disk Access) across rebuilds; ad-hoc loses them every build.
SIGN_ID="${MACREST_SIGN_ID:-macrest local signing}"
# Not `-v`: that lists only trusted identities, and an imported self-signed one (CI) is valid for signing but untrusted.
if grep -qF "\"$SIGN_ID\"" <<<"$(security find-identity -p codesigning 2>/dev/null)"; then
  SIGN=("$SIGN_ID")
elif [[ "${MACREST_REQUIRE_SIGN:-}" == 1 ]]; then
  echo "error: no \"$SIGN_ID\" identity, and MACREST_REQUIRE_SIGN=1 forbids signing ad-hoc." >&2
  exit 1
else
  SIGN=(-)
  echo "warning: no \"$SIGN_ID\" identity; signing ad-hoc, so Full Disk Access resets on every build." >&2
  echo "         Run scripts/make-signing-identity.sh once to fix that." >&2
fi
# Sign the runner on its own with a fixed identifier: it is the binary TCC grants apply to.
# Hardened runtime on everything: it ignores DYLD_* variables, so nothing can load code into the runner the Keychain
# trusts. It doesn't change the designated requirement, so existing "Always Allow" grants stay.
codesign --force --options runtime --sign "${SIGN[@]}" --identifier io.github.zblach.macrest.run "$APP/Contents/MacOS/macrest-run"
[[ -f "$APP/Contents/Resources/restic" ]] && codesign --force --options runtime --sign "${SIGN[@]}" "$APP/Contents/Resources/restic"
codesign --force --options runtime --sign "${SIGN[@]}" "$APP"
echo "Built $APP — move it to /Applications and launch it once to install the schedules."
echo "Backups run via $APP/Contents/MacOS/macrest-run; grant that binary Full Disk Access if you back up protected folders."
