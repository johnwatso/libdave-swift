#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd "${script_dir}/.." && pwd)"
framework_dir="${DAVE_FRAMEWORK_ROOT:-${repository_root}/Frameworks/Dave.xcframework}"
metadata_file="${framework_dir}/BUILD-METADATA.json"
checksum_file="${framework_dir}/SHA256SUMS"

[[ -f "${metadata_file}" ]] || {
  echo "Missing ${metadata_file}" >&2
  exit 1
}

python3 - "${framework_dir}" "${checksum_file}" <<'PY'
import hashlib
import pathlib
import sys

framework = pathlib.Path(sys.argv[1])
checksum_file = pathlib.Path(sys.argv[2])
prefix = "Frameworks/Dave.xcframework/"
entries = list(framework.rglob("*"))
if framework.is_symlink() or any(item.is_symlink() for item in entries):
    raise SystemExit("framework symlinks are not permitted")
files = {item.relative_to(framework).as_posix() for item in entries
         if item.is_file() and item != checksum_file}
required = {"macos-arm64/libdave_merged.a", "BUILD-METADATA.json", "Info.plist",
            "SBOM.spdx.json", "macos-arm64/Headers/dave/dave.h"}
if not required <= files:
    raise SystemExit("missing required framework files")
for line in checksum_file.read_text().splitlines():
    expected, recorded_path = line.split("  ", 1)
    if not recorded_path.startswith(prefix):
        raise SystemExit(f"unexpected checksum path: {recorded_path}")
    relative = recorded_path.removeprefix(prefix)
    if relative not in files:
        raise SystemExit(f"duplicate or unexpected checksum path: {relative}")
    files.remove(relative)
    artifact = framework / relative
    actual = hashlib.sha256(artifact.read_bytes()).hexdigest()
    if actual != expected:
        raise SystemExit(f"checksum mismatch: {artifact}")
    print(f"{recorded_path}: OK")
if files:
    raise SystemExit(f"unverified files: {sorted(files)}")
PY

# Compare the whole build record, including every source hash and recipe.
python3 "$repository_root/Scripts/native-metadata.py" | cmp - "$metadata_file"
cmp "$repository_root/Native/SBOM.spdx.json" "$framework_dir/SBOM.spdx.json"
diff -r "$repository_root/ThirdPartyLicenses" "$framework_dir/Licenses"
cmp "$repository_root/Sources/CDave/include/dave.h" "$framework_dir/macos-arm64/Headers/dave/dave.h"

source "$repository_root/Native/versions.env"
archive="$framework_dir/macos-arm64/libdave_merged.a"
[[ "$(lipo "$archive" -archs)" == "arm64" ]]
# The archive can contain hundreds of object files. Check each deployment
# target rather than trusting Info.plist or the build metadata.
xcrun otool -l "$archive" | awk -v target="$MACOS_DEPLOYMENT_TARGET" '
  $1 == "platform" { platforms++; if ($2 != "1" && $2 != "macOS" && $2 != "MACOS") bad=1 }
  $1 == "minos" { versions++; if ($2 != target) bad=1 }
  END { if (!versions || platforms != versions || bad) exit 1 }
'
python3 - "$archive" "$OPENSSL_VERSION" <<'PYTHON'
import pathlib
import re
import sys

data = pathlib.Path(sys.argv[1]).read_bytes()
versions = set(re.findall(rb"OpenSSL (\d+\.\d+\.\d+) ", data))
if versions != {sys.argv[2].encode()}:
    raise SystemExit("Unexpected embedded OpenSSL version")
if any(path in data for path in (b"/Users/", b"/private/tmp/", b"/opt/homebrew/", b"/tmp/")):
    raise SystemExit("Unexpected host path in native archive")
PYTHON

if [[ -z "${DAVE_FRAMEWORK_ROOT:-}" ]]; then
  digest="$(shasum -a 256 "${archive}" | cut -d' ' -f1)"
  grep -Fxq "| Archive SHA-256 | \`${digest}\` |" "${repository_root}/THIRD_PARTY_NOTICES.md" || {
    echo "Archive SHA-256 in THIRD_PARTY_NOTICES.md is stale" >&2
    exit 1
  }
fi

echo "Native framework provenance and integrity verified"
