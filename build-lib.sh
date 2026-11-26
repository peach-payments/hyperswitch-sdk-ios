#!/bin/bash

# Builds and publishes the Peach iOS SDK as CocoaPods pods.
#
# GitLab's package registry has NO CocoaPods publish API (it is pull-only), so distribution is:
#   1. a prebuilt binary zip attached to a GitHub Release on the fork, and
#   2. the podspecs pushed into the fork's CocoaPods spec-repo layout (`pod repo push`).
# The pod's `s.source` is an :http URL pointing at that Release zip.
#
# This script is the release engineer's one command. Run it from a mac with the iOS toolchain,
# authenticated to GitHub via `gh auth login`.
#
# Ordering rule (do not reorder): build zip -> local file:// lint -> SPM zips + Package.swift
# rewrite -> commit + push the release commit -> draft Release on that commit with every asset ->
# publish it (this creates the tag, once) -> pod repo push. Never push a podspec whose :http asset
# is not yet live, and never create the tag before the release commit exists: SPM reads
# Package.swift from the tag, so the tag must be born on the commit that points at this version's
# binaries. Any content change REQUIRES a version bump (CocoaPods caches by version + checksum).

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"   # the ios/ dir
REPO_ROOT="${SCRIPT_DIR}/.."

# ----- configuration ---------------------------------------------------------------------------
FORK_SLUG="peach-payments/hyperswitch-sdk-ios"   # GitHub repo: source-of-truth + spec source + releases
SPEC_REPO_NAME="peach-hyperswitch"               # local `pod repo` name for the spec source
SPEC_REPO_URL="https://github.com/${FORK_SLUG}.git"

# The two vendored xcframeworks that NO build script regenerates. They are preserved as assets on a
# one-time GitHub Release (see Stage 0). Set this tag once that release exists, then this script
# pulls them when assembling the zip.
VENDOR_FRAMEWORKS_TAG="${VENDOR_FRAMEWORKS_TAG:-vendor-frameworks}"

# Pod names are peach-prefixed to avoid colliding with juspay's identically-named pods on the
# public CocoaPods CDN (theirs are at higher versions and would otherwise win resolution). The
# Release zip + GitHub repo keep the hyperswitch-sdk-ios name — that's the repo, not the pod.
PODSPECS=(
    "peachpayments-hyperswitch-ios.podspec"
    "peachpayments-hyperswitch-ios-lite.podspec"
    "peachpayments-hyperswitch-ios-authentication.podspec"
)
MAIN_PODSPEC="peachpayments-hyperswitch-ios.podspec"
POD="bundle exec pod"

# ----- helpers ---------------------------------------------------------------------------------
read_podspec_version() {   # $1 = podspec path
    grep -m1 -E '^version[[:space:]]*=' "$1" | sed -E 's/.*"([^"]+)".*/\1/'
}

require() {                 # $1 = command name
    command -v "$1" >/dev/null 2>&1 || { echo "ERROR: '$1' is required but not installed."; exit 1; }
}

require gh
require zip
require curl
gh auth status >/dev/null 2>&1 || { echo "ERROR: not authenticated to GitHub. Run 'gh auth login'."; exit 1; }

cd "$SCRIPT_DIR"

# ----- 0. git preconditions --------------------------------------------------------------------
# Step 6c commits the release files and pushes main, and the release tag is created on that
# commit. main has no branch protection, so the script must never push anything but its own
# release commit. Start from main exactly at origin/main -- or one commit ahead when that commit is
# a "chore: record the X release artefacts" left by a run whose push failed -- with nothing
# modified or untracked except the files a release edits. Untracked files count: anything new
# under hyperswitchSDK/ would ship in the pod zip (built from disk) but not in the SPM tag.
RELEASE_FILES_RE='^(Package\.swift|hyperswitchSDK/Shared/Version\.swift|peachpayments-hyperswitch-ios(-lite|-authentication)?\.podspec|hyperswitch-sdk-ios-[0-9.]+\.zip)$'
echo "==> Checking git state"
git fetch -q origin
[ "$(git rev-parse --abbrev-ref HEAD)" = "main" ] || { echo "ERROR: run releases from main (currently on $(git rev-parse --abbrev-ref HEAD))."; exit 1; }
if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]; then
    if [ "$(git rev-parse HEAD~1 2>/dev/null)" = "$(git rev-parse origin/main)" ] \
       && git log -1 --format=%s | grep -qE '^chore: record the [0-9.]+ release artefacts$'; then
        echo "    resuming: local main carries one unpushed release commit"
    else
        echo "ERROR: local main must equal origin/main (it is $(git rev-list --count origin/main..HEAD) ahead," \
             "$(git rev-list --count HEAD..origin/main) behind). Push, drop or move other commits first;" \
             "only an unpushed 'chore: record the X release artefacts' commit may be ahead."
        exit 1
    fi
fi
stray=$(git status --porcelain | cut -c4- | grep -vE "$RELEASE_FILES_RE" || true)
[ -z "$stray" ] || { printf "ERROR: changes outside the release files (modified or untracked) would ship in the release:\n%s\n" "$stray"; exit 1; }

# ----- 1. version lockstep ---------------------------------------------------------------------
# The main podspec's version is authoritative. lite + authentication + Version.swift are rewritten
# to match so all three pods share ONE zip / tag / URL (single download, single cached source).
VERSION=$(read_podspec_version "$MAIN_PODSPEC")
[ -n "$VERSION" ] || { echo "ERROR: could not read version from $MAIN_PODSPEC"; exit 1; }
TAG="v${VERSION}"
ZIP="hyperswitch-sdk-ios-${VERSION}.zip"
ASSET_URL="https://github.com/${FORK_SLUG}/releases/download/${TAG}/${ZIP}"

echo "==> Release version ${VERSION} (tag ${TAG}, asset ${ZIP})"

# A published version is immutable. Refuse now, before anything is built, committed or pushed --
# checking only at step 7 let a re-run push a second release commit to main first. (A DRAFT of
# this version is fine: step 7 resumes it.)
if gh release view "$TAG" --repo "$FORK_SLUG" >/dev/null 2>&1 \
   && [ "$(gh release view "$TAG" --repo "$FORK_SLUG" --json isDraft -q .isDraft)" != "true" ]; then
    echo "ERROR: ${TAG} is already published. Released versions are immutable: bump the version in ${MAIN_PODSPEC}."
    echo "    If a previous run published ${TAG} and then failed while pushing the pods, push them"
    echo "    by hand instead of re-running: for each podspec, \`${POD} repo push ${SPEC_REPO_NAME} <podspec>"
    echo "    --allow-warnings --skip-import-validation --sources=${SPEC_REPO_URL},https://cdn.cocoapods.org/\`"
    exit 1
fi
# The tag must not exist yet: publishing the draft would then reuse it as-is, ignoring the release
# commit we target, and nothing could fix it afterwards. (A draft Release never creates a tag.)
if [ -n "$(git ls-remote --tags origin "refs/tags/${TAG}")" ]; then
    echo "ERROR: tag ${TAG} already exists on origin without a published Release (e.g. left by the"
    echo "    old retag flow). Delete it only if nobody can have resolved it, or bump the version."
    exit 1
fi

lockstep_version() {        # $1 = podspec path
    local current; current=$(read_podspec_version "$1")
    if [ "$current" != "$VERSION" ]; then
        echo "    lockstepping $1: ${current} -> ${VERSION}"
        # the version literal is always on line 1 of each podspec; rewrite just that line
        sed -i.bak -E "1s/^version[[:space:]]*=.*/version = \"${VERSION}\"/" "$1"
        rm -f "${1}.bak"
    fi
}
lockstep_version "peachpayments-hyperswitch-ios-lite.podspec"
lockstep_version "peachpayments-hyperswitch-ios-authentication.podspec"

VERSION_SWIFT="hyperswitchSDK/Shared/Version.swift"
if [ -f "$VERSION_SWIFT" ]; then
    echo "    setting ${VERSION_SWIFT} SDKVersion.current = ${VERSION}"
    sed -i.bak -E "s/(static let current[[:space:]]*=[[:space:]]*\")[^\"]*(\")/\1${VERSION}\2/" "$VERSION_SWIFT"
    rm -f "${VERSION_SWIFT}.bak"
fi

# ----- 2. build the JS bundle ------------------------------------------------------------------
echo "==> Building JS bundle (yarn bundle:ios)"
( cd "$REPO_ROOT" && yarn bundle:ios )

# ----- 3. (optional) rebuild reproducible xcframeworks (Core) ---------------------------------
# These change on a React Native bump -- and also whenever anything in patches/
# changes, since the Core frameworks are built from node_modules. The rebuild needs xcodegen +
# pod install to materialise frameworkgen/DummyApp.xcworkspace first. So the rebuild is OPT-IN:
# by default we ship the xcframeworks already on disk. Set REBUILD_XCFRAMEWORKS=1 to regenerate.
if [ "${REBUILD_XCFRAMEWORKS:-0}" = "1" ]; then
    echo "==> Rebuilding xcframeworks (frameworkgen)"
    require xcodegen
    (
        cd "$SCRIPT_DIR/frameworkgen"
        xcodegen generate                 # project.yml -> DummyApp.xcodeproj
        # USE_FRAMEWORKS is what makes the Podfile call use_frameworks!. Without it every
        # pod builds as a static library into Products/usr/local/lib, the archive contains
        # no Products/Library/Frameworks, and archive.sh has nothing to tar. The whole
        # point of frameworkgen is producing dynamic frameworks, so it is not optional.
        USE_FRAMEWORKS=dynamic bundle exec pod install   # -> DummyApp.xcworkspace
        ./scripts/archive.sh iphoneos
        ./scripts/archive.sh iphonesimulator
        ./scripts/framework.sh
    )
else
    echo "==> Using on-disk xcframeworks (set REBUILD_XCFRAMEWORKS=1 to regenerate)"
    # Only Core is vendored as xcframeworks. The paypal subspec pulls the
    # public PayPal pods and compiles frameworkgen/paypal/Source, so there is no
    # frameworkgen/Frameworks/PayPal to check for -- the published pod has never had one.
    for d in Core; do
        count=$(ls -d "frameworkgen/Frameworks/$d"/*.xcframework 2>/dev/null | wc -l | tr -d ' ')
        [ "$count" -gt 0 ] || { echo "ERROR: no xcframeworks in frameworkgen/Frameworks/$d — run with REBUILD_XCFRAMEWORKS=1."; exit 1; }
        echo "    frameworkgen/Frameworks/$d: $count xcframework(s)"
    done
fi

# ----- 3a. package the JS bundle for Swift Package Manager -------------------------------------
# CocoaPods ships hyperswitch.bundle via core.resources, out of the pod archive. SPM takes
# package source from the git tag, where this build artifact is not committed, so it needs the
# bundle as a binary artifact instead. Must run after the bundle is built, and before
# spm-release.sh, which zips every xcframework under Frameworks/Core and Frameworks/ReactNative.
# (ThreeDS_SDK and HyperswitchScanCard are not zipped per release: Package.swift takes them from
# the vendor-frameworks release.)
"${SCRIPT_DIR}/frameworkgen/scripts/js-bundle-xcframework.sh"

# ----- 3b. the core subspec must be self-contained ---------------------------------------------
# Core is what peachpayments_flutter and every plain `pod '.../core'` integration gets. A
# framework vendored here that links something shipped only by another subspec passes every
# build and then kills the app at launch with
# `dyld: Library not loaded: @rpath/<X>.framework/<X>`.
#
# That shipped in 0.8.0 through 0.8.2: framework.sh meant to keep the netcetera 3DS module out of
# Core, but its exclusion list had stray commas and hyphens where the framework name has
# underscores, so the module -- which links ThreeDS_SDK -- was vendored by core while ThreeDS_SDK
# itself ships only in netcetera3ds. Three releases went out before a merchant reported it.
echo "==> Checking core's vendored frameworks are self-contained"
subspec_only_frameworks="ThreeDS_SDK HyperswitchScanCard"
dangling=""
for xc in frameworkgen/Frameworks/Core/*.xcframework; do
    name=$(basename "$xc" .xcframework)
    binary=$(find "$xc" -type f -name "$name" | head -1)
    [ -n "$binary" ] || continue
    for dep in $subspec_only_frameworks; do
        if otool -L "$binary" 2>/dev/null | grep -q "/${dep}.framework/${dep}"; then
            dangling="${dangling}\n    $name links $dep, which ships only in another subspec"
        fi
    done
done
if [ -n "$dangling" ]; then
    printf "ERROR: core would ship a dangling link and crash at launch:%b\n" "$dangling"
    echo "    Fix frameworkgen/scripts/framework.sh so the framework lands in its own subspec."
    exit 1
fi
echo "    core is self-contained"

# ----- 4. fetch the non-reproducible vendored xcframeworks ------------------------------------
# ThreeDS_SDK + HyperswitchScanCard are vendored binaries. CocoaPods ships them inside the pod zip
# (built from disk); SPM downloads them from the vendor-frameworks release by url + checksum in
# Package.swift. To guarantee both ship the SAME bytes, never trust a copy already on disk: always
# download the release asset, require its checksum to equal the one Package.swift pins, and unpack
# a fresh copy over whatever was there.
ensure_vendored() {        # $1 = relative path to .xcframework  $2 = asset name in vendor release
    local path="$1" asset="$2"
    local name; name=$(basename "$path" .xcframework)
    local dest_dir; dest_dir=$(dirname "$path")
    local tmp; tmp=$(mktemp -d)
    echo "    fetching $asset from release ${VENDOR_FRAMEWORKS_TAG}"
    gh release download "$VENDOR_FRAMEWORKS_TAG" --repo "$FORK_SLUG" --pattern "$asset" --dir "$tmp" --clobber
    local got want
    got=$(swift package compute-checksum "$tmp/$asset")
    want=$(grep -A3 "name: \"${name}\"" Package.swift | sed -n 's/.*checksum: "\([0-9a-f]*\)".*/\1/p' | head -1)
    if [ -z "$want" ] || [ "$got" != "$want" ]; then
        echo "ERROR: $asset on ${VENDOR_FRAMEWORKS_TAG} has checksum ${got:-?}, but Package.swift pins ${want:-nothing}"
        echo "    for ${name}. CocoaPods and SPM would ship different binaries; fix Package.swift or the release."
        rm -rf "$tmp"; exit 1
    fi
    mkdir -p "$dest_dir"
    rm -rf "$path"
    ( cd "$dest_dir" && unzip -oq "$tmp/$asset" )
    [ -d "$path" ] || { echo "ERROR: $asset did not contain ${name}.xcframework at its root."; rm -rf "$tmp"; exit 1; }
    rm -rf "$tmp"
    echo "    verified ${name} (${got:0:16}...) matches Package.swift; unpacked fresh"
}
echo "==> Fetching and verifying vendored xcframeworks"
ensure_vendored "frameworkgen/3ds/Frameworks/ThreeDS_SDK.xcframework" "ThreeDS_SDK.xcframework.zip"
ensure_vendored "frameworkgen/scanCard/Frameworks/HyperswitchScanCard.xcframework" "HyperswitchScanCard.xcframework.zip"

# ----- 5. assemble the distribution zip --------------------------------------------------------
# The zip root mirrors ios/ so every source_files / vendored_frameworks / resources glob in the
# podspecs resolves unchanged. Only the subtrees the podspecs reference are included.
echo "==> Assembling ${ZIP}"
STAGING=$(mktemp -d)
trap 'rm -rf "$STAGING"' EXIT

copy_into() {              # $1 = source path relative to ios/   (preserves the relative path under STAGING)
    local rel="$1"
    if [ ! -e "$rel" ]; then
        echo "ERROR: expected '$rel' to exist for the zip but it does not."
        exit 1
    fi
    mkdir -p "$STAGING/$(dirname "$rel")"
    # -R recurse, exclude junk
    rsync -a --exclude '.DS_Store' --exclude 'xcuserdata' "$rel" "$STAGING/$(dirname "$rel")/"
}

copy_into "LICENSE"
copy_into "hyperswitchSDK/Core"
copy_into "hyperswitchSDK/CoreLite"
copy_into "hyperswitchSDK/Shared"
copy_into "hyperswitchSDK/AuthenticationModule"
copy_into "frameworkgen/Frameworks/Core"
copy_into "frameworkgen/Frameworks/ReactNative"
copy_into "frameworkgen/scanCard/Source"
copy_into "frameworkgen/scanCard/Frameworks"
copy_into "frameworkgen/3ds/Source"
copy_into "frameworkgen/3ds/Frameworks"
copy_into "frameworkgen/paypal/Source"

ZIP_ABS="${SCRIPT_DIR}/${ZIP}"
rm -f "$ZIP_ABS"
( cd "$STAGING" && zip -rqy "$ZIP_ABS" . )
echo "    wrote $ZIP_ABS ($(du -h "$ZIP_ABS" | cut -f1))"

# ----- 6. pre-upload local lint (file:// against the just-built zip) ---------------------------
# Point each s.source at the local zip so lint can actually unzip + resolve every glob before the
# remote asset exists. Restore the real :http URL afterward via git checkout of the podspec line.
# NOTE: run this script under Xcode 26.x (DEVELOPER_DIR=/Applications/Xcode-26.3.0.app/
# Contents/Developer). Xcode 27 rejects IPHONEOS_DEPLOYMENT_TARGET below 15.0, and two
# subspecs pull dependencies that still declare lower: airborne -> HyperOTA/HyperCore at
# 12.0, paypal -> PayPal at 14.0. A podspec cannot raise a DEPENDENCY's deployment target,
# HyperOTA 0.0.8 is the newest published, and our frameworkgen Podfile's post_install does
# not apply here because lint resolves those pods fresh.
#
# Measured under Xcode 27: core, common, scancard and netcetera3ds all pass -- only
# airborne and paypal fail. Neither is in default_subspec, nothing references paypal, and
# airborne is pinned only by peachpayments_flutter_airborne, which is publish_to: none. So
# this blocks releases on this machine, not merchants. The lint is deliberately NOT narrowed
# to dodge it: that would hide a real defect in two published subspecs.
echo "==> Local lint (file://${ZIP})"
FILE_URL="file://${ZIP_ABS}"
for podspec in "${PODSPECS[@]}"; do
    cp "$podspec" "${podspec}.orig"
    sed -i.bak -E "s#\{ :http => \"[^\"]*\" \}#{ :http => \"${FILE_URL}\" }#" "$podspec"
    rm -f "${podspec}.bak"
done
lint_status=0
for podspec in "${PODSPECS[@]}"; do
    echo "--- pod lib lint $podspec"
    if ! $POD lib lint "$podspec" --allow-warnings --skip-import-validation; then
        lint_status=1
    fi
done
# restore real :http URLs
for podspec in "${PODSPECS[@]}"; do
    mv "${podspec}.orig" "$podspec"
done
[ "$lint_status" -eq 0 ] || { echo "ERROR: local lint failed; not publishing."; exit 1; }

# ----- 6b. Swift Package Manager artifacts + Package.swift rewrite ------------------------------
# One zip + checksum per xcframework, and every binaryTarget in Package.swift rewritten to this
# release's url:s. The urls are known before the Release exists
# (.../releases/download/${TAG}/<name>.xcframework.zip), so this runs BEFORE anything is
# published: a failure here stops the run with nothing public, and nothing to undo.
# There is deliberately no way to skip this. The tag is created once and never moves, so a
# release published without the rewrite would pair this version's sources with the previous
# binaries permanently, and SPM consumers on a `from:` range would pick it up.
echo "==> Building SPM artifacts"
"${SCRIPT_DIR}/frameworkgen/scripts/spm-release.sh" "$VERSION" "$FORK_SLUG" "$TAG" "$VENDOR_FRAMEWORKS_TAG" \
    || { echo "ERROR: spm-release.sh failed. Nothing has been published; fix it and re-run."; exit 1; }

# ----- 6c. commit and push the release commit --------------------------------------------------
# The tag created in step 7 points at THIS commit, so it must already hold the rewritten
# Package.swift, the lockstepped podspecs and Version.swift. Merchants resolve tags, not main, so
# the minutes in which main points at not-yet-published assets affect nobody.
echo "==> Committing the ${VERSION} release files"
git add Package.swift "$VERSION_SWIFT" "${PODSPECS[@]}"
if git diff --cached --quiet; then
    echo "    nothing to commit (release files already committed)"
else
    git commit -q -m "chore: record the ${VERSION} release artefacts"
fi
git push -q origin HEAD:main
RELEASE_COMMIT=$(git rev-parse HEAD)
echo "    release commit ${RELEASE_COMMIT:0:8} pushed to main"

# ----- 7. GitHub Release: draft with every asset, then publish (creates the tag) ----------------
# A draft Release has no public tag and its assets are not downloadable, so uploading into a
# draft is invisible to merchants. Publishing it creates ${TAG} ONCE, on the release commit, with
# every asset already in place. The tag never moves, so no SwiftPM cache ever records a wrong
# revision for it.
ASSETS=("$ZIP_ABS" "${SCRIPT_DIR}"/spm-artifacts/*.xcframework.zip)
echo "==> GitHub Release ${TAG} on ${FORK_SLUG} (${#ASSETS[@]} asset(s))"
if gh release view "$TAG" --repo "$FORK_SLUG" >/dev/null 2>&1; then
    if [ "$(gh release view "$TAG" --repo "$FORK_SLUG" --json isDraft -q .isDraft)" != "true" ]; then
        echo "ERROR: ${TAG} is already published. Released versions are immutable: bump the version."
        echo "    If a previous run published ${TAG} and then failed while pushing the pods, push them"
        echo "    by hand instead of re-running: for each podspec, \`${POD} repo push ${SPEC_REPO_NAME} <podspec>"
        echo "    --allow-warnings --skip-import-validation --sources=${SPEC_REPO_URL},https://cdn.cocoapods.org/\`"
        exit 1
    fi
    echo "    resuming the existing draft"
    gh release edit "$TAG" --repo "$FORK_SLUG" --target "$RELEASE_COMMIT" >/dev/null
    gh release upload "$TAG" "${ASSETS[@]}" --repo "$FORK_SLUG" --clobber
else
    gh release create "$TAG" "${ASSETS[@]}" --repo "$FORK_SLUG" --draft \
        --target "$RELEASE_COMMIT" --title "$TAG" --notes "Peach Hyperswitch iOS SDK ${VERSION}"
fi
gh release edit "$TAG" --repo "$FORK_SLUG" --draft=false >/dev/null
tagged=$(git ls-remote origin "refs/tags/${TAG}" | cut -f1)
[ "$tagged" = "$RELEASE_COMMIT" ] || { echo "ERROR: ${TAG} points at ${tagged:-nothing}, expected ${RELEASE_COMMIT}."; exit 1; }
echo "    published; ${TAG} -> ${RELEASE_COMMIT:0:8}; asset live at ${ASSET_URL}"

# ----- 8. remote gate + publish podspecs -------------------------------------------------------
# Register the spec repo locally if needed.
if ! $POD repo list 2>/dev/null | grep -q "^${SPEC_REPO_NAME}$"; then
    echo "==> Adding spec repo ${SPEC_REPO_NAME} -> ${SPEC_REPO_URL}"
    $POD repo add "$SPEC_REPO_NAME" "$SPEC_REPO_URL"
fi

echo "==> Pushing podspecs to spec repo ${SPEC_REPO_NAME}"
for podspec in "${PODSPECS[@]}"; do
    echo "--- pod repo push $podspec"
    $POD repo push "$SPEC_REPO_NAME" "$podspec" \
        --allow-warnings --skip-import-validation \
        --sources="${SPEC_REPO_URL},https://cdn.cocoapods.org/"
done

rm -f "$ZIP_ABS"

cat <<EOF

================================================================================
${VERSION} released: CocoaPods and Swift Package Manager.

${TAG} was created once, on the release commit ${RELEASE_COMMIT:0:8}, with every asset
already uploaded. There is no retag step.

  git pull --ff-only   # pick up the pod repo push commits

Then verify in XCODE, not with \`swift package resolve\` (resolve has passed while
Xcode failed before -- see fa9ea56a): a clean app depending on exact ${VERSION},
built in the Release configuration.

Only after that passes, release the Flutter packages: they pin ${VERSION} exactly.
================================================================================

EOF
echo "Publish complete — pods ${VERSION} live via ${FORK_SLUG} (Release ${TAG} + spec repo ${SPEC_REPO_NAME})."
