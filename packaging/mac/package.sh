#!/bin/bash
# Makes the Mac download: Blood-Browser-VERSION.dmg with the browser app (apps/mac).
#
#   packaging/mac/package.sh [--ref TAG | --program FILE] [--sign adhoc|sign|notarize] [--out DIR]
#
#   --ref TAG       build this release tag in a disposable worktree (default: the newest vX.Y.Z tag)
#   --program FILE  package a program that is already built
#   --sign adhoc    no keys; only for trying it on this Mac (default)
#   --sign sign     Developer ID and hardened runtime; uploads nothing
#   --sign notarize as sign, then upload to Apple, wait and staple: the one to give to people
#   --out DIR       default: out/mac
#
# Whose keys: packaging/mac/signing.env (see signing.env.example) or the same variables in the environment.
set -euo pipefail
umask 022   # the app's files must be readable by whoever opens the disk image
usage() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die() { echo "error: $*" >&2; exit 1; }
step() { echo "==> $*"; }

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=$root/out/mac ref='' program='' mode=adhoc
while test $# -gt 0; do
    case $1 in --ref|--program|--sign|--out) test $# -ge 2 || usage ;; *) usage ;; esac
    case $1 in --ref) ref=$2 ;; --program) program=$2 ;; --sign) mode=$2 ;; --out) out=$2 ;; esac
    shift 2
done
case $mode in adhoc|sign|notarize) ;; *) usage ;; esac
test -z "$ref" || test -z "$program" || usage
test "$(uname -sm)" = 'Darwin arm64' || die 'this needs an Apple silicon Mac'

# --- Keys: check them before a long build ---
config=${MAC_SIGNING_ENV:-$here/signing.env}
if test -f "$config"; then
    # shellcheck disable=SC1090
    . "$config"
elif test -n "${MAC_SIGNING_ENV:-}"; then
    die "no such file: $config"
fi
bundle_id=${MAC_BUNDLE_ID:-dev.context.blood-browser.app}
if test "$mode" = adhoc; then
    signing=(--sign -)
else
    test -n "${MAC_SIGN_IDENTITY:-}" || die "set MAC_SIGN_IDENTITY; see $here/signing.env.example"
    grep -qF "\"$MAC_SIGN_IDENTITY\"" <<<"$(security find-identity -v -p codesigning)" ||
        die "no valid signing identity \"$MAC_SIGN_IDENTITY\" in the Keychain"
    signing=(--sign "$MAC_SIGN_IDENTITY" --timestamp)
fi
if test "$mode" = notarize; then
    if test -n "${MAC_NOTARY_PROFILE:-}"; then
        notary=(--keychain-profile "$MAC_NOTARY_PROFILE")
    else
        test -n "${MAC_NOTARY_KEY:-}" && test -n "${MAC_NOTARY_KEY_ID:-}" && test -n "${MAC_NOTARY_ISSUER:-}" ||
            die "set MAC_NOTARY_KEY, MAC_NOTARY_KEY_ID and MAC_NOTARY_ISSUER, or MAC_NOTARY_PROFILE; see $here/signing.env.example"
        test -r "$MAC_NOTARY_KEY" || die "can't read the notary key file $MAC_NOTARY_KEY"
        notary=(--key "$MAC_NOTARY_KEY" --key-id "$MAC_NOTARY_KEY_ID" --issuer "$MAC_NOTARY_ISSUER")
    fi
    step 'Checking the notary login'
    xcrun notarytool history "${notary[@]}" >/dev/null || die "notarytool can't log in"
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/blood-browser-mac.XXXXXXXX")
tree=
mount=
unmount() { # the system may still be looking at a disk image it has just opened
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if hdiutil detach "$mount" -quiet; then mount=; return; fi
        sleep 1
    done
    hdiutil detach "$mount" -force -quiet && mount=
}
cleanup() {
    test -z "$mount" || unmount || true
    test -z "$tree" || git -C "$root" worktree remove --force "$tree" || true
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$out"
out=$(cd "$out" && pwd)

# --- Program ---
if test -z "$program"; then
    # A checkout of main says an old version; only a tag has a right one to stamp (packaging/version.mjs).
    test -n "$ref" || ref=$(git -C "$root" tag --list 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | grep -Ex 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    [[ $ref =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "expected a vX.Y.Z tag, got '$ref'"
    step "Building $ref (5 to 15 minutes)"
    git -C "$root" worktree add --quiet --detach "$work/tree" "refs/tags/$ref"
    tree=$work/tree
    (cd "$tree" && node packaging/version.mjs stamp "${ref#v}" && ./install.sh build --prefix "$work/stage")
    program=$work/stage/bin/blood-browser
    test "$("$program" version)" = "blood-browser ${ref#v}" || die "the program doesn't say it is $ref"
    # To package it again without building: --program
    cp "$program" "$out/blood-browser-${ref#v}"
fi
test -x "$program" || die "no program at $program"
version=$("$program" version)
version=${version#blood-browser }
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "unexpected version '$version'"

# --- App ---
step "Making the app for $version"
app="$work/dmg/Blood Browser.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
xcrun swiftc -swift-version 6 -O -target arm64-apple-macos15.0 \
    "$root"/apps/mac/*.swift -o "$app/Contents/MacOS/Blood Browser"
cp "$program" "$app/Contents/Helpers/blood-browser"
chmod 755 "$app/Contents/Helpers/blood-browser"
cp "$here/AppIcon.icns" "$app/Contents/Resources/"
chmod 644 "$app/Contents/Resources/AppIcon.icns"
"$root/packaging/notices.sh" >"$app/Contents/Resources/NOTICES.txt"
# Web addresses other apps hand over, and for System Settings to offer it as the default browser.
plist=$app/Contents/Info.plist
plutil -create xml1 "$plist"
while read -r key type value; do
    plutil -insert "$key" "-$type" "$value" "$plist"
done <<EOF
CFBundleIdentifier string $bundle_id
CFBundleName string Blood Browser
CFBundleDisplayName string Blood Browser
CFBundleExecutable string Blood Browser
CFBundleIconFile string AppIcon
CFBundlePackageType string APPL
CFBundleInfoDictionaryVersion string 6.0
CFBundleShortVersionString string $version
CFBundleVersion string $version
LSMinimumSystemVersion string 15.0
LSApplicationCategoryType string public.app-category.developer-tools
NSHighResolutionCapable bool true
NSPrincipalClass string NSApplication
EOF

plutil -insert CFBundleURLTypes -json '[{"CFBundleURLName":"Web address","CFBundleTypeRole":"Viewer","CFBundleURLSchemes":["http","https"]}]' "$plist"

# Inside out: the app's signature covers the program's. The program writes no executable memory: no entitlements.
step "Signing ($mode)"
codesign --force --options runtime "${signing[@]}" --identifier dev.context.blood-browser "$app/Contents/Helpers/blood-browser"
codesign --force --options runtime "${signing[@]}" "$app"
codesign --verify --deep --strict "$app"
text=$("$app/Contents/Helpers/blood-browser" text 'data:text/html,<p id=p></p><script>p.textContent=6*7</script>')
test "$text" = 42 ||
    die 'the signed program does not render a page'

# --- Disk image ---
case $mode in
    adhoc) dmg=$out/Blood-Browser-$version-unsigned.dmg ;;
    sign) dmg=$out/Blood-Browser-$version-not-notarized.dmg ;;
    notarize) dmg=$out/Blood-Browser-$version.dmg ;;
esac
step 'Making the disk image'
image=$work/Blood-Browser-$version.dmg
ln -s /Applications "$work/dmg/Applications"
hdiutil create -quiet -volname 'Blood Browser' -srcfolder "$work/dmg" -fs HFS+ -format UDZO "$image"
if test "$mode" != adhoc; then codesign "${signing[@]}" "$image"; fi
if test "$mode" = notarize; then
    # Kept before the wait: if that is interrupted, Apple may still accept this exact file, and it can be stapled.
    kept=$out/Blood-Browser-$version-submitted.dmg
    cp "$image" "$kept"
    step 'Uploading to Apple and waiting'
    if ! xcrun notarytool submit "$image" "${notary[@]}" --wait --timeout 30m | tee "$work/notary.log" ||
        ! grep -q 'status: Accepted' "$work/notary.log"; then
        id=$(awk '$1 == "id:" { print $2; exit }' "$work/notary.log")
        die "not notarized. Before submitting again, look at: xcrun notarytool info ${id:-ID}, and notarytool log ${id:-ID}
       (with the same key options). If it was accepted later: xcrun stapler staple $kept"
    fi
    xcrun stapler staple "$image"
    rm -f "$kept"
fi

# --- Check what people get ---
step 'Checking the disk image'
mount=$work/mount
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mount" "$image"
codesign --verify --deep --strict "$mount/Blood Browser.app"
test "$("$mount/Blood Browser.app/Contents/Helpers/blood-browser" version)" = "blood-browser $version"
if test "$mode" = notarize; then
    xcrun stapler validate "$image"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
    spctl --assess --type execute --verbose=2 "$mount/Blood Browser.app"
fi
unmount
mv -f "$image" "$dmg"
(cd "$out" && shasum -a 256 "$(basename "$dmg")" | tee "$(basename "$dmg").sha256")
step "$dmg"
test "$mode" = notarize || echo 'Not for other people: Gatekeeper blocks a downloaded copy that is not notarized.'
