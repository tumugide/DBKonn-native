#!/bin/bash
# Builds a DBKonn release. CI runs this (.github/workflows/release.yml), and it
# runs the same way on a Mac with Xcode.
#
#     scripts/release.sh 0.2.0
#
# Output, in dist/:
#   DBKonn.app          the signed app
#   DBKonn.dmg          drag-to-Applications disk image, for first installs
#   DBKonn-<v>.zip      the archive Sparkle downloads to update
#   appcast.xml         Sparkle feed listing this release, EdDSA-signed
#
# Code signing. The app is ad-hoc signed, like the Tauri app, unless
# DEVELOPER_ID names a "Developer ID Application: …" identity in the keychain.
# Then it is signed with the hardened runtime. If NOTARY_PROFILE also names a
# `xcrun notarytool store-credentials` profile, the disk image is notarized and
# the app and image are stapled.
#
# Update signing. Sparkle rejects an update or feed that is not signed with the
# key matching the app's SUPublicEDKey. The key comes from SPARKLE_PRIVATE_KEY
# when that is set (CI), else from the login keychain, account "dbkonn".
#
# RELEASE_NOTES_HTML may name a file holding an HTML fragment. It becomes the
# release notes Sparkle shows in its update prompt.

set -euo pipefail

VERSION="${1:-}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "usage: $0 <major.minor.patch>" >&2
    exit 2
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
PACKAGES="$ROOT/.build/xcode-packages"
SPARKLE_BIN="$PACKAGES/artifacts/sparkle/Sparkle/bin"
APP="$DIST/DBKonn.app"
DMG="$DIST/DBKonn.dmg"
ZIP="$DIST/DBKonn-$VERSION.zip"
APPCAST="$DIST/appcast.xml"

# The same repo the app's SUFeedURL names, so download URLs cannot drift from it.
REPO="$(awk '$1 == "DBKONN_RELEASES_REPO:" { print $2 }' "$ROOT/project.yml")"
[[ -n "$REPO" ]] || { echo "error: DBKONN_RELEASES_REPO is missing from project.yml" >&2; exit 1; }

# xcodebuild needs full Xcode. The Command Line Tools may be the active
# developer directory (see PLAN.md, Risk 2).
if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" == *CommandLineTools* ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

step() { printf '\n==> %s\n' "$*"; }

rm -rf "$DIST"
mkdir -p "$DIST"

# ── Build ────────────────────────────────────────────────────────────────────
# The committed project lists every source file. A file added since the last
# `xcodegen generate` would otherwise be missing from the build.
if command -v xcodegen >/dev/null; then
    step "Generating DBKonn.xcodeproj"
    xcodegen generate --quiet --spec "$ROOT/project.yml"
else
    echo "warning: xcodegen is not installed; building the committed DBKonn.xcodeproj as is" >&2
fi

step "Building DBKonn $VERSION"
# Unsigned: the app is signed below, where Sparkle's nested helpers can be
# signed in the order they need.
xcodebuild archive \
    -project "$ROOT/DBKonn.xcodeproj" \
    -scheme DBKonn \
    -configuration Release \
    -destination "generic/platform=macOS" \
    -archivePath "$DIST/DBKonn.xcarchive" \
    -clonedSourcePackagesDirPath "$PACKAGES" \
    -quiet \
    MARKETING_VERSION="$VERSION" \
    CURRENT_PROJECT_VERSION="$VERSION" \
    CODE_SIGNING_ALLOWED=NO
ditto "$DIST/DBKonn.xcarchive/Products/Applications/DBKonn.app" "$APP"

plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
PUBLIC_KEY="$(plist SUPublicEDKey)"
FEED_URL="$(plist SUFeedURL)"
if [[ "$(plist CFBundleShortVersionString)" != "$VERSION" || "$(plist CFBundleVersion)" != "$VERSION" ]]; then
    echo "error: the built app is not version $VERSION" >&2
    exit 1
fi
if [[ "$PUBLIC_KEY$FEED_URL" == *'$('* ]]; then
    echo "error: Info.plist has an unexpanded build setting: $FEED_URL $PUBLIC_KEY" >&2
    exit 1
fi

# ── Code signing ─────────────────────────────────────────────────────────────
if [[ -n "${DEVELOPER_ID:-}" ]]; then
    step "Signing with $DEVELOPER_ID"
    SIGN=(codesign --force --sign "$DEVELOPER_ID" --options runtime --timestamp)
else
    step "Signing ad hoc"
    SIGN=(codesign --force --sign -)
fi
# Inside out, as Sparkle's documentation lists it: its XPC services and
# helpers, then the framework, then the app. `--deep` would re-sign
# Downloader.xpc without the entitlements it needs.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
"${SIGN[@]}" "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
"${SIGN[@]}" --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
"${SIGN[@]}" "$SPARKLE/Versions/B/Autoupdate"
"${SIGN[@]}" "$SPARKLE/Versions/B/Updater.app"
"${SIGN[@]}" "$SPARKLE"
"${SIGN[@]}" "$APP"
codesign --verify --deep --strict "$APP"

# ── Disk image ───────────────────────────────────────────────────────────────
step "Creating $(basename "$DMG")"
STAGING="$DIST/dmg"
mkdir "$STAGING"
ditto "$APP" "$STAGING/DBKonn.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create -quiet -volname DBKonn -srcfolder "$STAGING" -fs HFS+ -format ULFO -ov "$DMG"
rm -rf "$STAGING"

if [[ -n "${DEVELOPER_ID:-}" ]]; then
    codesign --force --sign "$DEVELOPER_ID" --timestamp "$DMG"
    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
        step "Notarizing"
        # Notarizing the image registers the app inside it too, so both staple.
        xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$DMG"
        xcrun stapler staple "$APP"
    fi
fi

# ── Sparkle update ───────────────────────────────────────────────────────────
step "Creating $(basename "$ZIP") and the appcast"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

sparkle_sign() {
    if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
        printf '%s' "$SPARKLE_PRIVATE_KEY" | "$SPARKLE_BIN/sign_update" --ed-key-file - "$@"
    else
        "$SPARKLE_BIN/sign_update" --account dbkonn "$@"
    fi
}

# `sparkle:edSignature="…" length="…"`, the enclosure's signature attributes.
ENCLOSURE_SIGNATURE="$(sparkle_sign "$ZIP")"
SIGNATURE="$(sed -E 's/.*edSignature="([^"]+)".*/\1/' <<<"$ENCLOSURE_SIGNATURE")"
swift "$ROOT/scripts/verify-update-signature.swift" "$ZIP" "$SIGNATURE" "$PUBLIC_KEY"

NOTES=""
if [[ -n "${RELEASE_NOTES_HTML:-}" ]]; then
    NOTES="$(cat "$RELEASE_NOTES_HTML")"
fi

cat >"$APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>DBKonn</title>
    <link>https://github.com/$REPO</link>
    <item>
      <title>DBKonn $VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$VERSION</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <description><![CDATA[$NOTES]]></description>
      <enclosure url="https://github.com/$REPO/releases/download/v$VERSION/$(basename "$ZIP")" type="application/octet-stream" $ENCLOSURE_SIGNATURE />
    </item>
  </channel>
</rss>
EOF
# Embeds the feed's own signature, which SURequireSignedFeed makes mandatory.
sparkle_sign "$APPCAST"

step "Done"
ls -lh "$DMG" "$ZIP" "$APPCAST"
