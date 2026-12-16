"""Render the deterministic build record and check the source inventory."""
import hashlib
import json
from pathlib import Path

root = Path(__file__).resolve().parent.parent
native = root / "Native"
pins = dict(line.split("=", 1) for line in (native / "versions.env").read_text().splitlines()
            if line and not line.startswith("#"))
packages = {item["SPDXID"]: item for item in json.loads(
    (native / "SBOM.spdx.json").read_text())["packages"]}


def dependency(name, key, version="version"):
    value = pins[key + "_" + version.upper()]
    digest = pins[key + "_SHA256"]
    item = packages["SPDXRef-" + name]
    if value not in item["versionInfo"] or item.get("checksums") != [
        {"algorithm": "SHA256", "checksumValue": digest}
    ]:
        raise SystemExit(f"SBOM disagrees with {name} pin")
    return {version: value, "sha256": digest}


metadata = {
    "schemaVersion": 2,
    "libdave": dict(dependency("libdave", "LIBDAVE", "revision"),
                    repository=pins["LIBDAVE_REPOSITORY"], tag=pins["LIBDAVE_TAG"]),
    "mlspp": dependency("mlspp", "MLSPP", "revision"),
    "openssl": dependency("OpenSSL", "OPENSSL"),
    "nlohmannJson": dependency("nlohmann-json", "NLOHMANN_JSON"),
    "cmake": {"version": pins["CMAKE_VERSION"], "sha256": pins["CMAKE_SHA256"]},
    "target": {"platform": "macOS", "architecture": "arm64",
               "deploymentTarget": pins["MACOS_DEPLOYMENT_TARGET"]},
    "xcode": {"version": pins["XCODE_VERSION"], "buildVersion": pins["XCODE_BUILD_VERSION"],
              "sdkBuildVersion": pins["SDK_BUILD_VERSION"]},
    "sourceDateEpoch": int(pins["SOURCE_DATE_EPOCH"]),
    "recipeSHA256": {path: hashlib.sha256((root / path).read_bytes()).hexdigest()
                     for path in ["Native/CMakeLists.txt", "Scripts/build-native-framework.sh",
                                  "Native/patches/0001-generic-persisted-key-store.patch",
                                  "Native/patches/0002-test-remove-proposal.patch"]},
}
print(json.dumps(metadata, indent=2, sort_keys=True))
