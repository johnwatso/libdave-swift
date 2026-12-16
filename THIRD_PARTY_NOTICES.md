# Native Framework Provenance and Third-Party Inventory

The committed `Dave.xcframework` is built from immutable inputs by
`Scripts/build-native-framework.sh`. Machine-readable build metadata, an SPDX
2.3 SBOM, license texts, and file digests are shipped inside the framework.

## Shipped artifact

| Property | Recorded value |
| --- | --- |
| Framework | `Frameworks/Dave.xcframework` |
| Platform/slice | macOS `arm64` only (`macos-arm64`) |
| Deployment target | macOS 26.0 |
| Static archive | `macos-arm64/libdave_merged.a` |
| Archive SHA-256 | `775e3f0c9ac8f97bdf35c9aff3a7cb567dc9faea0b7f969e2234bf4b982699cf` |
| Compiler | Xcode 27.0 (27A266a), SDK 27.0 (26A425) |

Verify every bundled file, its pinned inputs, architecture, and embedded
OpenSSL version from the repository root:

```bash
Scripts/verify-native-provenance.sh
```

## Native inputs

| Component | Immutable version | License |
| --- | --- | --- |
| Discord libdave | tag `v1.1.1/cpp`, commit `52cd56dc550f447fb354b3a06c9e2d2e2a4309c6` | MIT |
| Cisco mlspp | commit `1cc50a124a3bc4e143a787ec934280dc70c1034d` | BSD-2-Clause |
| OpenSSL/libcrypto | [3.5.10 LTS](https://openssl-library.org/source/) | Apache-2.0 |
| nlohmann/json | 3.11.3 | MIT |

The build downloads SHA-256 pinned source archives for these four components
and Kitware's CMake 3.30.1 macOS universal distribution. Each archive is
verified before extraction. The pins are in `Native/versions.env`. The old
vcpkg baseline selected OpenSSL 3.0.7 and is no longer used. Check the
[OpenSSL support schedule](https://openssl-library.org/policies/releasestrat/)
and upstream patches when updating the pin.

License copies live in `ThirdPartyLicenses/` and in the framework's `Licenses/`.
The SPDX inventory binds each component to its source archive digest. The build
record includes the CMake and native source hashes, both patch hashes and the
toolchain and build recipe. Review these pins and the build code independently
of the generated manifest.

## Rebuilding

Use an Apple Silicon Mac with Xcode 27.0 build 27A266a and macOS SDK build
26A425. Select that Xcode with `DEVELOPER_DIR` if necessary. Run from the
repository root. Use fresh work directories without spaces. Each build refuses
an existing work directory to avoid reusing objects. Both invocation modes
use the same checks. The default work path is `.build/native-rebuild`.

```bash
set -euo pipefail
root="$(mktemp -d)"
export DAVE_NATIVE_WORK_DIR="$root/one"
Scripts/build-native-framework.sh --reference
one="$DAVE_NATIVE_WORK_DIR/output/Dave.xcframework"
DAVE_FRAMEWORK_ROOT="$one" Scripts/verify-native-provenance.sh
export DAVE_NATIVE_WORK_DIR="$root/independent-rebuild"
DAVE_NATIVE_JOBS=4 Scripts/build-native-framework.sh --reference
two="$DAVE_NATIVE_WORK_DIR/output/Dave.xcframework"
python3 Scripts/compare-native-frameworks.py "$one" "$two"
python3 Scripts/compare-native-frameworks.py "$two" Frameworks/Dave.xcframework
Scripts/verify-native-provenance.sh
python3 -m unittest discover -s Tests/Scripts
DAVE_EXTERNAL_SENDER_HELPER="$DAVE_NATIVE_WORK_DIR/build/integration/dave_external_sender_helper" \
  swift test --filter RuntimeMLSIntegrationTests
```

For offline inputs, set `DAVE_NATIVE_DOWNLOADS` to a directory containing
each URL's last path component as a filename. The same hashes are enforced.
The build never uses precompiled dependency caches. The compiler maps C++
source paths to `/native`. OpenSSL builds in its source directory with a
fixed timestamp and a non-user installation prefix under `/var/empty`.
The archive contains static libcrypto with automatic config loading and
dynamic module loading disabled. No system libssl or libcrypto is required.
This build is not a FIPS validation.

The first patch keeps the generic persisted identity backend on Apple
platforms. The second patch affects the test helper only. No test executable
is distributed in the framework. When refreshing the binary, inspect both
builds, copy the verified candidate, update the recorded archive digest here
and rerun the comparison, provenance and integration tests. Require independent
CI reproduction before distribution.
