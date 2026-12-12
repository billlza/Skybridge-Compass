#!/usr/bin/env bash
# Both evidence handoff and publication run this against a protected, verified file set.
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
if [[ $# -eq 5 && "$4" == "--qualification-release" ]]; then
  if [[ "$5" != "stable" ]]; then
    exec python3 "$root/check_major_release_interop.py" --qualification-release "$5" \
      --evidence-dir "$1" --candidate "$2" --product-inventory "$3" \
      --android-signers "${SKYBRIDGE_ANDROID_RELEASE_SIGNERS:-}"
  fi
  set -- "$1" "$2" "$3"
fi
directory="$1"
candidate="$2"
shift 2
if [[ $# -eq 1 ]]; then
  set -- --product-inventory "$1" --android-signers "${SKYBRIDGE_ANDROID_RELEASE_SIGNERS:-}"
elif [[ $# -ne 0 ]]; then
  echo "Expected evidence directory, candidate identity and optional approved product inventory" >&2
  exit 2
fi
if [[ "${SKYBRIDGE_MAJOR_PRODUCT_UPDATE:-false}" == true ]]; then
  set -- "$@" --require-matrix
fi
tags="$(mktemp)"
trap 'rm -f "$tags"' EXIT
# The first stable Mac predates immutable macos-v* release tags. Identify its
# shipped, signed update manifest by the digest of the published release asset.
gh api --paginate "repos/${GITHUB_REPOSITORY:?}/releases?per_page=100" --jq '
  .[] | select(.draft == false and .prerelease == false) | . as $release |
  (if .tag_name == "stable" and any(.assets[]; .name == "macos-stable.json" and
      .digest == "sha256:fd560a0588051a57320ee78b2809e81eaff61d539ef3ed2f23aa4ce3b244b00b")
   then "macos-v1.0.0-build-20260708202405" else .tag_name end) as $tag |
  select($tag | test("^macos-v[0-9]+[.][0-9]+[.][0-9]+-build-[0-9]+$")) |
  ($tag | sub("^macos-v"; "") | split("-build-")[0]) as $version |
  [$tag, ([$release.assets[] | select(.name == ("SkyBridgeCompassPro-" + $version + ".dmg")) | .digest][0] // "")] | @tsv' > "$tags"
python3 "$root/check_major_release_interop.py" --evidence-dir "$directory" --candidate "$candidate" --published-tags "$tags" "$@"
