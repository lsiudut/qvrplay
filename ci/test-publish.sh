#!/usr/bin/env bash
# Exercise the release boundary locally without credentials or network access.
set -euo pipefail
script=$(realpath "$(dirname "$0")/publish.sh")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir dist
cat > gh <<'MOCK'
#!/usr/bin/env bash
set -eu
if [[ $1 == api ]]; then
    echo test-commit
else
    printf '%s\n' "$@" > ../published
fi
MOCK
chmod +x gh
export PATH="$work:$PATH" GITHUB_REPOSITORY=test/repo GITHUB_EVENT_NAME=push
export RELEASE_COMMIT=test-commit
reject() {
    if "$script" >log 2>&1 || [[ -e published ]]; then
        echo 'Unexpected publication' >&2
        exit 1
    fi
}
for version in 0.2.0 0.2.0-rc.1; do
    export QVRPLAY_VERSION=$version GITHUB_REF=refs/tags/v$version
    base=QVRPlay-$version
    echo linux > "dist/$base-x86_64.AppImage"
    echo windows > "dist/$base-win64.zip"
    echo debug > "dist/$base-arm64-debug.apk"
    (cd dist && sha256sum "$base-x86_64.AppImage" > SHA256SUMS)
    reject
    echo signed > "dist/$base-arm64.apk"
    RELEASE_COMMIT=moved reject
    GITHUB_EVENT_NAME=workflow_dispatch reject
    GITHUB_REF=refs/heads/main reject
    "$script"
    grep -Fxq "v$version" published
    grep -Fxq -- --verify-tag published
    grep -Fxq -- --generate-notes published
    if [[ $version == *-rc.* ]]; then
        grep -Fxq -- --prerelease published
        grep -Fxq -- --latest=false published
    else
        ! grep -Fxq -- --prerelease published || exit 1
    fi
    (cd dist && sha256sum --check SHA256SUMS)
    [[ $(wc -l < dist/SHA256SUMS) == 3 ]]
    mv published "$version.log"
    echo damaged >> "dist/$base-x86_64.AppImage"
    reject
done
