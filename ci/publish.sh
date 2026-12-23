#!/usr/bin/env bash
set -euo pipefail
cd dist
tag="v$QVRPLAY_VERSION"
[[ $GITHUB_REF == "refs/tags/$tag" && $GITHUB_EVENT_NAME == push ]]
[[ $(gh api "repos/$GITHUB_REPOSITORY/commits/$tag" --jq .sha) == "$RELEASE_COMMIT" ]] || {
    echo 'The release tag no longer points at the validated commit.' >&2
    exit 1
}
base="QVRPlay-$QVRPLAY_VERSION"
assets=("$base-x86_64.AppImage" "$base-win64.zip" "$base-arm64.apk")
for file in "${assets[@]}"; do
    [[ -s $file && -f $file && ! -L $file ]] || { echo "Invalid asset: $file" >&2; exit 1; }
done
# Verify the Linux builder's checksum before replacing it with the combined list.
sha256sum "$base-x86_64.AppImage" | cmp - SHA256SUMS
sha256sum "${assets[@]}" > SHA256SUMS
flags=()
if [[ $tag == *-rc.* ]]; then
    flags+=(--prerelease --latest=false)
fi
gh release create "$tag" --repo "$GITHUB_REPOSITORY" --verify-tag --generate-notes \
    --title "QVR Play $QVRPLAY_VERSION" "${flags[@]}" "${assets[@]}" SHA256SUMS
