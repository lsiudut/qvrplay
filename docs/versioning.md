# Build versions

Run `python3 tools/version.py --json` in a checkout to inspect a build. Desktop and Android use this same resolver. The root Cargo package version is the next release target. The shared core and Android JNI crate have independent internal versions.

| Git state | Display version |
| --- | --- |
| 33 mainline commits, no tags | `0.2.0-dev.33+abcdef0123` |
| Tracked edits to that checkout | `0.2.0-dev.33+abcdef0123.dirty` |
| Clean candidate tag | `0.2.0-rc.1` |
| Two commits after the candidate | `0.2.0-rc.1.2+abcdef0123` |
| Clean final tag | `0.2.0` |
| First commit after release, unchanged manifest | `0.2.1-dev.1+abcdef0123` |

Only tags of the form `vMAJOR.MINOR.PATCH` and `vMAJOR.MINOR.PATCH-rc.N` on the first-parent history count. Use one version tag per commit. Git's ten-character hash prefix and dirty flag are build metadata. Both staged and unstaged tracked edits count. Untracked files are ignored. `--committed` describes HEAD when packaging a Git archive.

## Preparing a release

Configure [GitHub releases and Android signing](../ci/README.md#configure-releases-once) before pushing the first version tag.

1. Set the target in the root `Cargo.toml`, refresh `Cargo.lock` with `cargo check`, and commit the change. Set a new target for a minor or major release. After a final tag the resolver automatically previews the next patch until the manifest is updated.
2. On the clean release commit, create an annotated tag such as `git tag -a v0.2.0 -m "QVR Play 0.2.0"`. For a candidate use `v0.2.0-rc.1`. Make a new commit before tagging the final release.
3. Run `python3 tools/version.py --check-tag v0.2.0` with the actual tag. An inconsistent tag fails the build. Push the commit and tag when ready.

Fetch full history and tags in CI. Use `fetch-depth: 0` with GitHub checkout or `GIT_DEPTH: "0"` on GitLab. An incomplete history without a reachable version tag uses distance zero. A source tree without Git metadata builds as `MAJOR.MINOR.PATCH-dev.0+unknown`. For a desktop archive or isolated container, resolve the version in the checkout first and pass it to Cargo in `QVRPLAY_VERSION`.

## Packaging

- `--field arch`, `--field deb` and `--field rpm` produce package versions. The package recipe adds the distribution revision separately.
- Android displays the same version name. Its integer code is `major × 10000000 + minor × 100000 + patch × 1000 + slot`. Development builds and candidates count commits since the last final release. Slot 999 is reserved for the final build. Minor and patch must each fit two digits. Release before reaching 999 mainline commits between final tags. Branches may share a code. Use a single release lineage and signing key for upgrades.
- `python3 tests/version.py` exercises version ordering and validation in disposable repositories.
