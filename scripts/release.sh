#!/bin/bash
#
# release.sh — build, sign, notarize and staple Diptychon into a shippable disk image.
#
# Produces build/release/Diptychon.dmg (the download: a window with the app and an
# Applications link to drag it onto) and build/release/Diptychon.zip. The disk
# image is what gets copied into the site checkout and deployed. Placement and deploy are deliberately NOT done here —
# see "Next steps" printed at the end.
#
# Prerequisites (one-time, interactive):
#   1. A "Developer ID Application" certificate in the login keychain.
#   2. Notary credentials stored under a keychain profile:
#        xcrun notarytool store-credentials diptychon-notary \
#          --key <AuthKey_XXXX.p8> --key-id <KEY_ID> --issuer <ISSUER_UUID>
#
# No keys, passwords or issuer IDs live in this repo — only the profile name.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

NOTARY_PROFILE="${NOTARY_PROFILE:-diptychon-notary}"
DERIVED_DATA=".build-dd"
APP="$DERIVED_DATA/Build/Products/Release/Diptychon.app"
ENTITLEMENTS="Resources/Diptychon.entitlements"
OUT_DIR="build/release"
SUBMIT_ZIP="$OUT_DIR/Diptychon-submit.zip"
FINAL_ZIP="$OUT_DIR/Diptychon.zip"
NOTARY_LOG="$OUT_DIR/notarytool.log"
SUBMISSION_FILE="$OUT_DIR/last-submission-id.txt"
FINAL_DMG="$OUT_DIR/Diptychon.dmg"
DMG_LOG="$OUT_DIR/notarytool-dmg.log"
DMG_SUBMISSION_FILE="$OUT_DIR/last-dmg-submission-id.txt"
RELEASE_BRANCH="${RELEASE_BRANCH:-main}"

# --resume picks up an in-flight submission whose poller died (network drop).
# It does NOT rebuild — the ticket is bound to the exact binary that was
# submitted, so a fresh build would invalidate it.
RESUME=0
case "${1:-}" in
  --resume) RESUME=1 ;;
  "") ;;
  *) echo "usage: $0 [--resume]" >&2; exit 2 ;;
esac

step() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }
fail() { printf '\n\033[1;31mrelease.sh: %s\033[0m\n' "$1" >&2; exit 1; }

# --- 0. Preflight -------------------------------------------------------------
# Fail here rather than half-way through a five-minute notarization round-trip.

step "Preflight"

IDENTITY_LINES="$(security find-identity -v -p codesigning | grep 'Developer ID Application' || true)"
IDENTITY_COUNT="$(printf '%s' "$IDENTITY_LINES" | grep -c . || true)"

if [ "$IDENTITY_COUNT" -eq 0 ]; then
  fail "no 'Developer ID Application' identity in the keychain.
Create one in Xcode > Settings > Accounts > Manage Certificates > + , then re-run.
(Apple Development / Apple Distribution certificates do NOT work for direct distribution.)"
fi
if [ "$IDENTITY_COUNT" -gt 1 ]; then
  fail "more than one 'Developer ID Application' identity found — refusing to guess:
$IDENTITY_LINES
Set IDENTITY_HASH=<sha1> and re-run, or remove the stale certificate."
fi

# Line shape: `  1) <SHA1> "Developer ID Application: Name (TEAMID)"`
IDENTITY_HASH="${IDENTITY_HASH:-$(printf '%s' "$IDENTITY_LINES" | awk '{print $2}')}"
IDENTITY_NAME="$(printf '%s' "$IDENTITY_LINES" | sed -n 's/.*"\(.*\)".*/\1/p')"
TEAM_ID="$(printf '%s' "$IDENTITY_NAME" | sed -n 's/.*(\([A-Z0-9]*\))$/\1/p')"
[ -n "$TEAM_ID" ] || fail "could not parse the team ID out of: $IDENTITY_NAME"

echo "identity: $IDENTITY_NAME"
echo "team ID:  $TEAM_ID"

if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  fail "no notary credentials for keychain profile '$NOTARY_PROFILE'.
Run once:
  xcrun notarytool store-credentials $NOTARY_PROFILE \\
    --key <AuthKey_XXXX.p8> --key-id <KEY_ID> --issuer <ISSUER_UUID>
The .p8 downloads exactly once from App Store Connect > Users and Access > Integrations."
fi

[ -f "$ENTITLEMENTS" ] || fail "entitlements missing at $ENTITLEMENTS"

# The disk image layout (icon places, window size) is written by dmgbuild, which
# writes Finder's layout file directly instead of scripting Finder.
DMGBUILD="${DMGBUILD:-dmgbuild}"
command -v "$DMGBUILD" >/dev/null || fail "dmgbuild not found. Install it once, for example:
  python3 -m venv ~/.venvs/dmgbuild && ~/.venvs/dmgbuild/bin/pip install dmgbuild
then run with DMGBUILD=~/.venvs/dmgbuild/bin/dmgbuild"

# A release artifact nobody can tie to a commit is worthless — you cannot say
# what is in it. On 2026-08-05 a run built from a foreign branch with a dirty
# tree and produced a notarized bundle that had to be thrown away.
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
# Only build inputs matter. Scratch and docs churn constantly (parallel
# sessions, video harnesses) and cannot change the binary — blocking on them
# would train everyone to reach for RELEASE_ALLOW_DIRTY, which defeats the check.
BUILD_INPUTS="Sources Resources Tests project.yml"
DIRTY="$(git status --porcelain -- $BUILD_INPUTS)"
echo "branch:   $BRANCH ($(git rev-parse --short HEAD))"
[ -z "$(git status --porcelain)" ] || echo "note:     tree has changes outside $BUILD_INPUTS (does not affect the build)"

if [ "${RELEASE_ALLOW_DIRTY:-0}" = "1" ]; then
  echo "warning:  RELEASE_ALLOW_DIRTY=1 — build may not match any commit"
elif [ "$RESUME" = "1" ]; then
  : # resume does not build, so branch and tree state are irrelevant
else
  [ "$BRANCH" = "$RELEASE_BRANCH" ] || fail "on branch '$BRANCH', expected '$RELEASE_BRANCH'.
A release must be traceable to a commit. Switch branches, or set
RELEASE_BRANCH=$BRANCH to release from here on purpose."
  [ -z "$DIRTY" ] || fail "uncommitted build inputs — the binary would match no commit:
$(printf '%s\n' "$DIRTY" | head -10)
Commit or stash first, or set RELEASE_ALLOW_DIRTY=1 to override on purpose."
fi

# --- 1. Build -----------------------------------------------------------------
# Fresh from the current checkout. Issue 69 is explicit: never notarize the old
# zip, it predates the embedded terminal (#65) and everything after it.

if [ "$RESUME" = "1" ]; then
  [ -d "$APP" ] || fail "--resume needs the app bundle from the interrupted run at
$APP
It is gone (a later run's 'rm -rf $DERIVED_DATA' deletes it). The notarization
ticket is bound to that exact binary, so there is nothing to resume — rebuild
and submit again."
  echo "resume:   skipping build and signing, reusing $APP"
else

step "Building Release"
rm -rf "$DERIVED_DATA"
xcodebuild build \
  -scheme Diptychon \
  -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  | tail -5
[ -d "$APP" ] || fail "expected app bundle at $APP but it is not there"

# --- 2. Sign ------------------------------------------------------------------
# Inside-out, no --deep (Apple deprecated it for distribution signing).
# --options runtime  = hardened runtime, required for notarization
# --timestamp        = secure timestamp, required for notarization
# Both are the classic silent rejections.

step "Signing"
# Stray extended attributes (quarantine, Finder info) break codesign.
xattr -cr "$APP"

NESTED_COUNT=0
while IFS= read -r nested; do
  [ -n "$nested" ] || continue
  echo "  nested: ${nested#"$APP/"}"
  codesign --force --options runtime --timestamp --sign "$IDENTITY_HASH" "$nested"
  NESTED_COUNT=$((NESTED_COUNT + 1))
done < <(find "$APP/Contents" \
  \( -name '*.framework' -o -name '*.dylib' -o -name '*.xpc' -o -name '*.appex' \) \
  -depth 2>/dev/null || true)
[ "$NESTED_COUNT" -eq 0 ] && echo "  no nested code (SwiftTerm links statically)"

codesign --force --options runtime --timestamp \
  --entitlements "$ENTITLEMENTS" \
  --sign "$IDENTITY_HASH" \
  "$APP"

codesign --verify --strict --verbose=2 "$APP"
codesign -dv --verbose=4 "$APP" 2>&1 | grep -E 'Authority|TeamIdentifier|flags|Timestamp' || true

# --- 3. Notarize --------------------------------------------------------------
# notarytool will not accept a bare .app — it wants a zip/dmg/pkg container.

step "Notarizing (this waits on Apple; usually 1-5 min, first-ever submission took 40)"
mkdir -p "$OUT_DIR"
rm -f "$SUBMIT_ZIP" "$FINAL_ZIP"
ditto -c -k --keepParent "$APP" "$SUBMIT_ZIP"

# notarytool's exit code is not a reliable verdict, so the status is parsed out
# of the output. The submission ID is written to disk before the wait, so a
# dropped connection can be picked up with --resume.
set +e
xcrun notarytool submit "$SUBMIT_ZIP" \
  --keychain-profile "$NOTARY_PROFILE" \
  --wait 2>&1 | tee "$NOTARY_LOG"
set -e

SUBMISSION_ID="$(grep -m1 -E '^ +id: ' "$NOTARY_LOG" | awk '{print $2}')"
[ -n "$SUBMISSION_ID" ] && printf '%s\n' "$SUBMISSION_ID" > "$SUBMISSION_FILE"

fi  # end of the non-resume path

if [ "$RESUME" = "1" ]; then
  SUBMISSION_ID="$(cat "$SUBMISSION_FILE" 2>/dev/null || true)"
  [ -n "$SUBMISSION_ID" ] || fail "no submission ID recorded at $SUBMISSION_FILE — nothing to resume."
  step "Resuming submission $SUBMISSION_ID"
  set +e
  xcrun notarytool wait "$SUBMISSION_ID" --keychain-profile "$NOTARY_PROFILE" 2>&1 | tee "$NOTARY_LOG"
  set -e
fi

# --- 3b. Verdict --------------------------------------------------------------
# Accepted is the only status that may proceed to stapling.

STATUS="$(grep -E '^ +status: ' "$NOTARY_LOG" | tail -1 | awk '{print $2}')"
case "$STATUS" in
  Accepted)
    echo "notarization: Accepted (submission $SUBMISSION_ID)"
    ;;
  Invalid|Rejected)
    fail "notarization came back '$STATUS'. Read the reason:
  xcrun notarytool log $SUBMISSION_ID --keychain-profile $NOTARY_PROFILE"
    ;;
  *)
    fail "no usable status in the notary output (got: '${STATUS:-none}').
The submission may still be running at Apple. Check:
  xcrun notarytool info ${SUBMISSION_ID:-<id>} --keychain-profile $NOTARY_PROFILE
If it turns Accepted, pick this run back up without rebuilding:
  $0 --resume"
    ;;
esac

# --- 4. Staple ----------------------------------------------------------------
# The ticket is stapled onto the .app, then the .app is zipped AGAIN. Shipping
# the submission zip would ship an unstapled app: it passes Gatekeeper online
# via ticket lookup and fails offline.

step "Stapling"
# Apple's ticket service can answer with a retry-after for half an hour after a
# ticket is issued. A ticket that is already on the bundle needs no second trip.
if xcrun stapler validate "$APP" >/dev/null 2>&1; then
  echo "already stapled"
else
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
fi

step "Re-zipping the stapled app"
ditto -c -k --keepParent "$APP" "$FINAL_ZIP"
rm -f "$SUBMIT_ZIP"

# --- 4b. Disk image -----------------------------------------------------------
# The stapled app plus a link to /Applications, so opening the image shows what
# to drag where: the app on the left, Applications on the right, as laid out in
# scripts/dmg-settings.py. ULMO (lzma) is the smallest format; it opens on macOS
# 10.15+, the app needs 14. The image itself is signed, notarized and stapled
# too: the stapled app inside is not enough for a first launch offline.
# Safe to run again: a stapled image from an earlier run is kept.

step "Disk image"
if [ -f "$FINAL_DMG" ] && xcrun stapler validate "$FINAL_DMG" >/dev/null 2>&1; then
  echo "already built and stapled: $FINAL_DMG"
else
  if [ -s "$DMG_SUBMISSION_FILE" ] && [ -f "$FINAL_DMG" ]; then
    DMG_ID="$(cat "$DMG_SUBMISSION_FILE")"
    echo "resuming disk image submission $DMG_ID"
    set +e
    xcrun notarytool wait "$DMG_ID" --keychain-profile "$NOTARY_PROFILE" 2>&1 | tee "$DMG_LOG"
    set -e
  else
    rm -f "$FINAL_DMG"
    "$DMGBUILD" -s scripts/dmg-settings.py -D app="$APP" Diptychon "$FINAL_DMG" >/dev/null
    codesign --force --timestamp --sign "$IDENTITY_HASH" "$FINAL_DMG"

    set +e
    xcrun notarytool submit "$FINAL_DMG" --keychain-profile "$NOTARY_PROFILE" \
      --wait 2>&1 | tee "$DMG_LOG"
    set -e
    DMG_ID="$(grep -m1 -E '^ +id: ' "$DMG_LOG" | awk '{print $2}')"
    [ -n "$DMG_ID" ] && printf '%s\n' "$DMG_ID" > "$DMG_SUBMISSION_FILE"
  fi

  DMG_STATUS="$(grep -E '^ +status: ' "$DMG_LOG" | tail -1 | awk '{print $2}')"
  [ "$DMG_STATUS" = "Accepted" ] || fail "disk image notarization: '${DMG_STATUS:-no status}'.
If it is still running at Apple, pick it up later with: $0 --resume"
  xcrun stapler staple "$FINAL_DMG"
  xcrun stapler validate "$FINAL_DMG"
fi

# --- 5. Local sanity check ----------------------------------------------------
# NOT the acceptance check. This bundle has no com.apple.quarantine attribute
# (we stripped it in step 2), so Gatekeeper assesses it more leniently than it
# will assess a browser download. Issue 69 accepts only the spctl output from a
# copy downloaded off diptychon.com. Do not paste this output into the ticket.

step "Local sanity check (NOT the acceptance check — see next steps)"
codesign --verify --deep --strict --verbose=2 "$APP"
xcrun stapler validate "$APP"

BYTES="$(stat -f%z "$FINAL_DMG")"
MB="$(echo "scale=2; $BYTES / 1000000" | bc)"

step "Done"
echo "artifact: $FINAL_DMG"
echo "size:     $BYTES bytes (~$MB MB)"
cat <<EOF

Next steps (manual, on purpose):
  1. Copy "$FINAL_DMG" into the site checkout as dist/Diptychon.dmg.
     The site is not part of the app; set DIPTYCHON_SITE_DIR to its folder.
       cp "$FINAL_DMG" "\${DIPTYCHON_SITE_DIR:?set it first}/dist/Diptychon.dmg"
  2. Deploy from that directory:  npx wrangler deploy   # bare, no CLI flags
  3. Update every size claim to $MB MB (download) and to the installed size,
     which is a separate measurement — du -sh the .app. The site has carried
     claims that disagreed with each other before, so grep for every one:
       grep -rn 'MB' "\${DIPTYCHON_SITE_DIR:?}"/*.html
  4. THE acceptance check: download from https://diptychon.com/download in a
     browser (a local copy carries no quarantine flag and proves nothing), then
       spctl -a -t open --context context:primary-signature -vv ~/Downloads/Diptychon.dmg
     open it, drag the app to Applications, and start it from there.
     Only that counts as proof the release is installable.
EOF
