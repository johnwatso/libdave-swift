# Releasing libdave-swift

`libdave-swift` uses plain SemVer Git tags (`1.3.1`, not `v1.3.1`) as its
package version. `Package.swift` has no duplicate version field, so the tag,
release notes, bundled framework, and checksums must describe the same commit.

## Version choice

Use a patch version only for a compatible bug fix with no new public contract.
Use a minor version for an additive API that leaves existing source, persisted
data, and documented runtime behavior compatible. Use a major version when an
existing client needs a code or deployment migration — including a new public
enum case that breaks an exhaustive switch, a change to persisted diagnostics
data, a change to media-readiness or gateway action delivery, or a raised
toolchain or platform requirement.

Pre-release tags such as `3.0.0-rc.1` are **not** supported by the release
pipeline: the tag check in CI requires plain SemVer. Validate a candidate from
its commit SHA, or from a branch, rather than from a pre-release tag.

## Before tagging

Perform the following on an Apple Silicon Mac running macOS 26 or later, from
the release candidate commit:

1. Move the `Unreleased` section in [CHANGELOG.md](../CHANGELOG.md) to the
   intended version and date. The notes must describe observable behavior, not
   implementation guesses.
2. Verify the working tree only contains intended changes and has no whitespace
   errors:

   ```sh
   git status --short
   git diff --check
   ```

3. Validate source and test builds from the candidate:

   ```sh
   swift build -c release
   swift test
   ```

4. Validate the shipped binary exactly as consumers will receive it:

   ```sh
   Scripts/verify-native-provenance.sh
   ```

   This validates checksums, pinned build metadata, the `arm64` slice, and the
   embedded OpenSSL version. If the framework changed, rebuild it with
   `Scripts/build-native-framework.sh` and update the inventory, licenses, and
   SBOM together. Follow the [reference build procedure](../THIRD_PARTY_NOTICES.md#rebuilding)
   using two clean directories on Xcode 27.0 (27A266a).

5. Rebuild the immutable native inputs and run the live MLS loopback described
   in [MLS_INTEGRATION_FIXTURES.md](MLS_INTEGRATION_FIXTURES.md):

   ```sh
   DEVELOPER_DIR="$(Scripts/select-native-xcode.sh)" || exit 1
   export DEVELOPER_DIR
   export DAVE_NATIVE_WORK_DIR="$(mktemp -d)/build-root"
   Scripts/build-native-framework.sh --reference
   python3 Scripts/compare-native-frameworks.py "$DAVE_NATIVE_WORK_DIR/output/Dave.xcframework" Frameworks/Dave.xcframework
   DAVE_EXTERNAL_SENDER_HELPER="$DAVE_NATIVE_WORK_DIR/build/integration/dave_external_sender_helper" \
     swift test --filter RuntimeMLSIntegrationTests
   ```

   This is required for changes to MLS transitions, rosters, ratchets, or media.
   A disposable real Voice-channel run remains valuable for gateway integration
   changes that the external-sender protocol does not model.
6. Confirm the CI build-and-test, sanitizers and native-integration jobs have
   passed for the exact candidate SHA. The native job must independently
   reproduce every file of the bundled framework, including the static archive.
   The consumer smoke test verifies that a fresh Swift package can link and run
   against the bundled framework.

## Independent rebuild on GitHub Actions

The `native-integration` job uses GitHub’s hosted Apple Silicon
[`xcode-27` image](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md).
The image and its default Xcode change over time. The job selects the exact
Xcode version, Xcode build and macOS SDK build in [Native/versions.env](../Native/versions.env).
If any pin is unavailable, stop release verification. Restore the pinned
toolchain on a clean independent Mac or review a toolchain change and
regenerate the reference before repeating the comparison.

1. After approval to push, a pull request targeting `main` exercises the
   workflow on the PR merge commit. Verify the actual candidate SHA separately
   on a `main` push or with **Actions → CI → Run workflow** on the candidate
   branch. [Manual runs](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow)
   require the workflow with `workflow_dispatch` on the default branch.
2. Match the summary commit to the candidate. Record the run URL, image
   version, toolchain and both archive SHA-256 values. Require a successful
   provenance check, a byte match for the entire XCFramework and explicit
   passes for both native MLS loopback tests. These tests run without Discord.
3. On comparison failure, the job retains the rebuilt framework as a diagnostic
   artifact for two days. Investigate differences against the checked-in copy
   before retrying. The workflow never replaces the reference or publishes a release.

## Tag and publish

After all checks pass, create an annotated tag on the verified commit and push
the branch and tag:

```sh
git tag -a 3.0.0 -m "libdave-swift 3.0.0"
git push origin main 3.0.0
```

Wait for the tag-triggered CI run to pass, then create the GitHub release using
the matching changelog section. Keep the release notes explicit about the
supported platform: Apple Silicon macOS 26+ only.

## After publishing

Verify a clean consumer resolves the immutable tag, rather than the local
checkout:

```swift
.package(url: "https://github.com/johnwatso/libdave-swift.git", exact: "3.0.0")
```

For SwiftBot, land its dependency and integration update only after that tag
and consumer verification have succeeded. This makes a bot rollback a normal
package-version rollback rather than a source-tree recovery exercise.
