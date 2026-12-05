#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
REPO="$(git remote get-url origin | sed -E 's#^(https://github.com/|git@github.com:)##; s#\.git$##')"
PROFILE="frontline-notary"
BUILD="$ROOT/build/release-app"
DIST="$ROOT/build/dist"
ZIP_NAME="MacAndreas.zip"

usage() {
    cat >&2 <<'USAGE'
usage: tools/release.sh <version> [--prerelease] [--notes FILE.md] [--dry-run]

  <version>      0.1.0, or 0.1.0-rc1 with --prerelease
  --prerelease   publish as a GitHub pre-release (only pre-release builds are told about it)
  --notes FILE   release notes in Markdown; an editor opens otherwise
  --dry-run      check and build with an ad hoc signature; sign, notarize, tag and publish nothing

One-time setup: docs/release.md.
USAGE
    exit 2
}

version=""
prerelease=0
notes=""
dry=0
while [ $# -gt 0 ]; do
    case "$1" in
        --prerelease) prerelease=1 ;;
        --notes) [ $# -ge 2 ] || usage; notes="$2"; shift ;;
        --dry-run) dry=1 ;;
        -h|--help) usage ;;
        -*) echo "unknown option $1" >&2; usage ;;
        *) version="$1" ;;
    esac
    shift
done

say() { printf '\n==> %s\n' "$*"; }
fail() { printf 'release: %s\n' "$*" >&2; exit 1; }
act() {
    if [ "$dry" = 1 ]; then
        printf '   (dry run) %s\n' "$*"
    else
        "$@"
    fi
}
need() {
    if [ "$dry" = 1 ]; then
        echo "   would stop a release: $1"
    else
        fail "$1"
    fi
}

echo "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$' || fail "give a version like 0.1.0 or 0.1.0-rc1"
case "$version" in *-*) [ "$prerelease" = 1 ] || fail "$version looks like a release candidate: add --prerelease" ;; esac
tag="v$version"

say "Checking"
[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || need "check out main first"
[ -z "$(git status --porcelain)" ] || need "commit or stash your changes first"
git fetch --quiet origin main --tags || need "cannot fetch from origin"
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main 2>/dev/null || echo none)" ] || need "main differs from origin/main: pull or push first"
! git rev-parse -q --verify "refs/tags/$tag" >/dev/null || fail "$tag already exists here"
[ -z "$(git ls-remote --tags origin "refs/tags/$tag" 2>/dev/null)" ] || fail "$tag already exists on origin"
for f in meta.json functions.json jumptables.json extra_roots.txt; do
    git ls-files --error-unmatch "analysis/sa-1.0us/$f" >/dev/null 2>&1 || need "analysis/sa-1.0us/$f is not committed"
done
lld="$(ls /opt/homebrew/opt/lld@22/bin/ld64.lld 2>/dev/null || true)"
[ -n "$lld" ] || fail "ld64.lld is missing: brew install lld@22"
[ -f "$ROOT/.cache/remill/install/share/remill/22/semantics/x86.bc" ] || fail "Remill is not built: tools/recomp/setup-remill.sh"
identity="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)".*/\1/p' | head -1)"
if [ -z "$identity" ]; then
    need "no Developer ID Application certificate in the keychain (docs/release.md)"
fi
if [ "$dry" = 0 ]; then
    xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 || fail "no notarytool profile $PROFILE (docs/release.md)"
    command -v gh >/dev/null && gh auth status >/dev/null 2>&1 || fail "install gh and run gh auth login (docs/release.md)"
fi
if [ -z "$notes" ]; then
    notes="$(mktemp -t macandreas-notes).md"
    printf '## MacAndreas %s\n\n- \n' "$version" >"$notes"
    ${EDITOR:-vi} "$notes"
fi
[ -s "$notes" ] || fail "the release notes are empty"
sign_identity="$identity"
[ "$dry" = 0 ] || sign_identity="-"
echo "   $tag from $(git rev-parse --short HEAD), signed by ${identity:-nobody (dry run)}"

say "Building MacAndreas $version"
rm -rf "$BUILD/launcher/MacAndreas.app" "$BUILD/launcher/MacAndreas.dSYM"
cmake --preset release -B "$BUILD" -DMACANDREAS_VERSION="$version" >/dev/null
cmake --build "$BUILD"
app="$BUILD/launcher/MacAndreas.app"
[ -d "$app" ] || fail "the build made no app"
[ -x "$app/Contents/MacOS/ld64.lld" ] || fail "the app has no ld64.lld"
[ -f "$app/Contents/Resources/remill/semantics/x86.bc" ] || fail "the app has no Remill semantics"
[ -f "$app/Contents/Resources/analysis/functions.json" ] || fail "the app has no analysis data"
for f in "$app"/Contents/MacOS/* "$app"/Contents/Frameworks/*.dylib; do
    if otool -L "$f" | grep -Eq '/opt/homebrew|/Cellar/|\.cache/'; then
        fail "$f still links outside the bundle"
    fi
done

say "Checking the bundle for game content"
python3 -I tools/repo-guard/repo_guard.py --release "$app"

say "Signing"
sign() {
    codesign --force --options runtime --timestamp --sign "$sign_identity" "$@"
}
if [ "$sign_identity" = "-" ]; then
    sign() {
        codesign --force --options runtime --sign - "$@"
    }
fi
for lib in "$app"/Contents/Frameworks/*.dylib; do
    sign "$lib"
done
for tool in ld64.lld sa-recomp sa-verify; do
    sign "$app/Contents/MacOS/$tool"
done
sign --entitlements launcher/sa-host.entitlements "$app/Contents/MacOS/sa-host"
sign "$app"
codesign --verify --deep --strict --verbose=2 "$app"
codesign -d --entitlements - "$app/Contents/MacOS/sa-host" 2>/dev/null | grep -q disable-library-validation ||
    fail "sa-host lost its entitlement"

rm -rf "$DIST/$version"
mkdir -p "$DIST/$version"
zip="$DIST/$version/$ZIP_NAME"
ditto -c -k --keepParent "$app" "$zip"

say "Notarizing"
act xcrun notarytool submit "$zip" --keychain-profile "$PROFILE" --wait
act xcrun stapler staple "$app"
act spctl --assess --type execute --verbose=2 "$app"
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"
if [ -d "$BUILD/launcher/MacAndreas.dSYM" ]; then
    ditto -c -k --keepParent "$BUILD/launcher/MacAndreas.dSYM" "$DIST/$version/MacAndreas-dSYM.zip"
fi

say "Publishing"
assets="$zip"
[ ! -f "$DIST/$version/MacAndreas-dSYM.zip" ] || assets="$assets $DIST/$version/MacAndreas-dSYM.zip"
if [ "$dry" = 1 ]; then
    echo "   (dry run) git tag -a $tag && git push origin $tag"
    echo "   (dry run) gh release create $tag $assets"
    echo "Dry run done: $zip (ad hoc signed, not notarized)."
    exit 0
fi
printf 'Tag %s, push it and publish the release on GitHub? [y/N] ' "$tag"
read -r answer
case "$answer" in
    y|Y|yes) ;;
    *) echo "Stopped before tagging. The signed build is in $DIST/$version."; exit 1 ;;
esac
git tag -a "$tag" -m "MacAndreas $version"
git push origin "$tag"
pre=""
[ "$prerelease" = 0 ] || pre="--prerelease"
cat "$notes" >"$DIST/$version/notes.md"
printf '\n\nSource for this release: https://github.com/%s/tree/%s (GPL-3.0-or-later). Third-party components and their sources are listed in THIRD_PARTY_NOTICES.md.\n' \
    "$REPO" "$tag" >>"$DIST/$version/notes.md"
gh release create "$tag" $assets --repo "$REPO" --verify-tag \
    --title "MacAndreas $version" --notes-file "$DIST/$version/notes.md" $pre
echo "Published $tag: https://github.com/$REPO/releases/tag/$tag"
