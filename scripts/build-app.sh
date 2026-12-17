#!/bin/zsh
# Builds "Fulbright Study Tours.app" into ./dist (release build; ad-hoc or Apple Development signed, or Developer ID + notarized — see below).
set -euo pipefail
cd "$(dirname "$0")/.."

DEST="dist/Fulbright Study Tours.app"
swift build -c release --product StudyTours

# Assemble and sign outside the repo: if it lives in an iCloud-synced folder (e.g. ~/Documents),
# File Provider keeps adding Finder info to the bundle and codesign rejects it.
STAGE="$(mktemp -d)"
APP="$STAGE/Fulbright Study Tours.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Logos"
cp "$(swift build -c release --show-bin-path)/StudyTours" "$APP/Contents/MacOS/StudyTours"
cp Resources/Logos/* "$APP/Contents/Resources/Logos/" 2>/dev/null || true
mkdir -p "$APP/Contents/Resources/Bill" && cp Resources/Bill/bill-avatar.png "$APP/Contents/Resources/Bill/" 2>/dev/null || true
# organisation config (not part of the open-source code)
if [[ -f config/studytours.config.json ]]; then
  cp config/studytours.config.json "$APP/Contents/Resources/config.json"
else
  echo "Note: config/studytours.config.json not found — the app will ask for it (see config/studytours.config.example.json)."
fi

# App icon (optional): Resources/AppIcon.png, else the Fulbright globe from Resources/Logos if present.
SRC=""
if [[ -f Resources/AppIcon.png ]]; then SRC="Resources/AppIcon.png"
elif [[ -f Resources/Logos/Fulbright_Globe_RGB_FullColor.png ]]; then SRC="Resources/Logos/Fulbright_Globe_RGB_FullColor.png"; fi
ICON_PLIST=""
if [[ -n "$SRC" ]]; then
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$SRC" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$SRC" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
  ICON_PLIST="<key>CFBundleIconFile</key><string>AppIcon</string>"
else
  echo "Note: no app icon found (Resources/AppIcon.png) — building without icon."
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Fulbright Study Tours</string>
  <key>CFBundleDisplayName</key><string>Fulbright Study Tours</string>
  <key>CFBundleIdentifier</key><string>org.fulbright.studytours</string>
  <key>CFBundleExecutable</key><string>StudyTours</string>
  ICON_PLACEHOLDER
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.17</string>
  <key>CFBundleVersion</key><string>19</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>org.fulbright.studytours</string>
    <key>CFBundleURLSchemes</key><array><string>fulbright-tours</string></array>
  </dict></array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
</dict></plist>
PLIST
/usr/bin/sed -i '' "s|ICON_PLACEHOLDER|${ICON_PLIST}|" "$APP/Contents/Info.plist"

# Sign with a stable identity so the Keychain recognises rebuilt apps ("Always Allow" sticks).
# Override with SIGN_IDENTITY=…; falls back to the first Apple Development certificate, else ad-hoc
# (ad-hoc builds get a new identity each time, so macOS asks for the Keychain password after every rebuild).
#
# Release build for the team (Gatekeeper-clean, notarized): sign with the "Developer ID Application" certificate:
#   SIGN_IDENTITY="Developer ID Application: <Organisation> (<TEAMID>)" \
#   NOTARY_PROFILE=<name from `xcrun notarytool store-credentials`> \
#   TEAM_ID=<TEAMID> PROVISIONING_PROFILE=<path to the Developer ID .provisionprofile for org.fulbright.studytours> \
#   ./scripts/build-app.sh
# The hardened runtime is switched on for a Developer ID identity. NOTARY_PROFILE notarizes and staples the app.
# TEAM_ID + PROVISIONING_PROFILE add the Keychain entitlements (the secrets then sync through iCloud Keychain, like on
# the iPad); without them the app is still signed, but keeps its secrets on this Mac. The team id is deliberately not
# in the repository.
# Strip extended attributes (quarantine, Finder info, …) copied in with the resources — codesign rejects them.
xattr -cr "$APP"
IDENTITY=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2; exit}')}
SIGN_FLAGS=(--force --deep)
if [[ "${IDENTITY:-}" == *"Developer ID Application"* ]]; then
  SIGN_FLAGS+=(--options runtime --timestamp)
  if [[ -n "${TEAM_ID:-}" && -n "${PROVISIONING_PROFILE:-}" ]]; then
    cp "$PROVISIONING_PROFILE" "$APP/Contents/embedded.provisionprofile"
    ENTITLEMENTS="$STAGE/app.entitlements"
    cat > "$ENTITLEMENTS" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.application-identifier</key><string>${TEAM_ID}.org.fulbright.studytours</string>
  <key>com.apple.developer.team-identifier</key><string>${TEAM_ID}</string>
  <key>keychain-access-groups</key><array><string>${TEAM_ID}.org.fulbright.studytours</string></array>
</dict></plist>
ENT
    SIGN_FLAGS+=(--entitlements "$ENTITLEMENTS")
  fi
fi
codesign "${SIGN_FLAGS[@]}" --sign "${IDENTITY:--}" "$APP"
[[ -n "$IDENTITY" ]] || echo "Note: ad-hoc signed — the Keychain will ask again after each rebuild."
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  [[ "${IDENTITY:-}" == *"Developer ID Application"* ]] || { echo "NOTARY_PROFILE needs a Developer ID Application identity (SIGN_IDENTITY)."; exit 1; }
  ZIP="$STAGE/notarize.zip"
  ditto -c -k --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
fi
mkdir -p dist
rm -rf "$DEST"
ditto --noextattr "$APP" "$DEST"
rm -rf "$STAGE"
echo "Built: $DEST"
