#!/usr/bin/env bash
# Emit one zip + checksum per xcframework and rewrite Package.swift to consume them remotely.
#
# SPM binaryTargets can take `path:` (fine for a checked-out repo) or `url:` + `checksum:`.
# Remote consumers need the latter, and the manifest carrying those URLs has to exist AT the
# release tag -- SPM reads Package.swift from the tag, not from an asset. So this runs during
# a release, after the version is set and before the tag is pushed.
#
# A binaryTarget zip must contain the .xcframework at its ROOT, one per zip; SPM rejects a
# single archive holding several.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
VERSION="${1:?usage: spm-release.sh <version> <fork-slug> <tag> <vendor-frameworks-tag>}"
FORK_SLUG="${2:?}"
TAG="${3:?}"
# build-lib.sh's VENDOR_FRAMEWORKS_TAG: the release CocoaPods takes ThreeDS_SDK and
# HyperswitchScanCard from. Package.swift must reference the same tag, or CocoaPods and SPM ship
# different vendored binaries; the rewrite below refuses to run if they disagree.
VENDOR_TAG="${4:?usage: spm-release.sh <version> <fork-slug> <tag> <vendor-frameworks-tag>}"
OUT="${SCRIPT_DIR}/spm-artifacts"

rm -rf "$OUT"; mkdir -p "$OUT"

# Every xcframework this release builds, i.e. every binaryTarget that moves with the version.
# macOS ships bash 3.2, which has no mapfile/readarray.
# Not listed: ThreeDS_SDK and HyperswitchScanCard. They are vendored, unchanged between releases,
# and Package.swift references them on the $VENDOR_TAG release, so the rewrite below leaves their
# url: entries as they are.
# (Keep comments out of the process substitution below: bash 3.2 misparses quotes inside it.)
XCFS=()
while IFS= read -r line; do
  [ -n "$line" ] && XCFS+=("$line")
done < <(
  ls -d "${SCRIPT_DIR}"/frameworkgen/Frameworks/Core/*.xcframework \
        "${SCRIPT_DIR}"/frameworkgen/Frameworks/ReactNative/*.xcframework 2>/dev/null
)
[ "${#XCFS[@]}" -gt 0 ] || { echo "ERROR: no xcframeworks found; run the frameworkgen build first." >&2; exit 1; }

declare -a NAMES=() SUMS=()
for xcf in "${XCFS[@]}"; do
  name="$(basename "$xcf" .xcframework)"
  zip_path="${OUT}/${name}.xcframework.zip"
  # -y keeps symlinks as symlinks; a framework's Versions/Current would otherwise be inflated.
  ( cd "$(dirname "$xcf")" && zip -rqy "$zip_path" "$(basename "$xcf")" )
  sum="$(swift package compute-checksum "$zip_path")"
  NAMES+=("$name"); SUMS+=("$sum")
  printf '    %-32s %s\n' "$name" "${sum:0:16}..."
done

# Rewrite every binaryTarget from path: to url:/checksum:.
python3 - "$SCRIPT_DIR" "$FORK_SLUG" "$TAG" "$VENDOR_TAG" "${NAMES[@]}" -- "${SUMS[@]}" <<'PY'
import re, sys
root, slug, tag, vendor_tag = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
rest = sys.argv[5:]
sep = rest.index('--')
names, sums = rest[:sep], rest[sep+1:]
checksums = dict(zip(names, sums))

p = f"{root}/Package.swift"
src = open(p).read()

kept = []

vendor_prefix = f"https://github.com/{slug}/releases/download/{vendor_tag}/"

def swap(m):
    name = m.group(1)
    if name not in checksums:
        # Not built by this release. A vendored binary on the vendor tag build-lib.sh uses keeps
        # its committed url:/checksum:. Anything else is an error, never silently kept:
        #   - a url: on some other tag means Package.swift and VENDOR_FRAMEWORKS_TAG have drifted
        #     apart, so CocoaPods and SPM would ship different vendored binaries;
        #   - otherwise it is a target this release forgot to build.
        url = re.search(r'url:\s*"([^"]*)"', m.group(0))
        if url and url.group(1).startswith(vendor_prefix):
            kept.append(name)
            return m.group(0)
        if url and "/releases/download/" in url.group(1):
            raise SystemExit(
                f"ERROR: binaryTarget '{name}' is not built by this release and its url is not on "
                f"the vendor tag '{vendor_tag}':\n    {url.group(1)}\n"
                "Change VENDOR_FRAMEWORKS_TAG in build-lib.sh and the vendored url:s and checksums "
                "in Package.swift together, so CocoaPods and SPM ship the same binary."
            )
        raise SystemExit(f"ERROR: binaryTarget '{name}' has no built xcframework/checksum.")
    url = f"https://github.com/{slug}/releases/download/{tag}/{name}.xcframework.zip"
    return (f'.binaryTarget(\n            name: "{name}",\n'
            f'            url: "{url}",\n'
            f'            checksum: "{checksums[name]}"\n        )')

# Matches a binaryTarget in either form: the path: one a developer checks out with, and
# the url:/checksum: one this script itself produces. The rewrite is committed so that SPM
# can read it from the tag, which means the next release starts from the url: form -- a
# path-only pattern matched nothing then, and the script aborted mid-release.
pattern = re.compile(
    r'\.binaryTarget\(\s*name:\s*"([^"]+)"\s*,\s*'
    r'(?:path:\s*"[^"]*"'
    r'|url:\s*"[^"]*"\s*,\s*checksum:\s*"[^"]*")\s*,?\s*\)',
    re.S,
)

out, n = pattern.subn(swap, src)
# Every binaryTarget must be matched. A target the pattern skips (say, a comment after its url:)
# is left on the previous release's url, while its new zip is still built and uploaded -- a silent
# version mix. Requiring an exact count also catches a path: target the pattern cannot see.
total = len(re.findall(r'\.binaryTarget\(', src))
if n != total:
    seen = set(re.findall(r'\.binaryTarget\(\s*name:\s*"([^"]+)"', src))
    matched = set(m.group(1) for m in pattern.finditer(src))
    raise SystemExit(
        f"ERROR: matched {n} of {total} binaryTargets in Package.swift. Unmatched: "
        f"{', '.join(sorted(seen - matched)) or '(unnamed)'}.\n"
        'Keep each in the plain form: .binaryTarget(name: "X", url: "...", checksum: "...") with no '
        "comments inside the parentheses."
    )
# Every xcframework this release built must be referenced, or its zip is uploaded for nothing and
# SPM consumers never get it.
unused = sorted(set(names) - set(m.group(1) for m in pattern.finditer(src)))
if unused:
    raise SystemExit("ERROR: built but not a binaryTarget in Package.swift: " + ", ".join(unused))
# Hard guard: a path: binaryTarget must never reach a tag. The xcframeworks are gitignored, so
# SwiftPM finds no artifact at that path and refuses to resolve the entire package -- core-only
# consumers included -- with "local binary target ... does not contain a binary artifact".
leftover = re.findall(r'\.binaryTarget\(\s*name:\s*"([^"]+)"\s*,\s*path:', out)
if leftover:
    raise SystemExit("ERROR: path: binaryTargets would ship in the tag: " + ", ".join(leftover))
open(p, 'w').write(out)
print(f"    rewrote {n - len(kept)} binaryTarget(s) to {tag}; kept {len(kept)} vendored: {', '.join(kept) or 'none'}")
PY

echo "    SPM assets in ${OUT} -- upload them to release ${TAG} alongside the pod zip."
