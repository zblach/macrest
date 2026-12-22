# Build from source

macrest builds with Xcode's Swift toolchain. The maintainer builds in a throwaway macOS VM
([tart](https://tart.run), Cirrus Labs' Xcode image) rather than on the host; any Mac with Xcode works.

```
swift build                       # all targets
swift run selfcheck               # ~300 checks, incl. end-to-end runs against a fake restic
swift test
scripts/build-app.sh              # -> build/macrest.app, stamped with the commit
scripts/make-dmg.sh               # -> build/macrest-<version>.dmg (refuses a build with uncommitted changes)
scripts/dev-demo.sh               # install and open the app against demo data in /tmp; real schedules untouched
scripts/screenshots.sh            # the demo app in light and dark
```

`scripts/make-signing-identity.sh` creates a local self-signed code-signing identity, so rebuilt binaries keep their
privacy grants. Pushing `v0.1.0-rc1` triggers a GitHub prerelease. A tag like
`v0.1.0` publishes a stable release. On a clean checkout at that tag,
`scripts/build-app.sh` shows **Release v0.1.0** in **About macrest**.
For prereleases the CLI, backup history and disk image name retain the candidate suffix.
Untagged and modified checkouts show **Development**. For a VM copy without
`.git`, pass the clean checkout's `MACREST_RELEASE_TAG`, `GIT_COMMIT` and `BUILD_NUMBER`.

## Verify a release

Releases include SHA256SUMS and a GitHub build provenance attestation. From a checkout
of the publishing repository, run this with the downloaded image in the current directory.

```sh
gh attestation verify macrest-0.1.0.dmg -R "$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
```
