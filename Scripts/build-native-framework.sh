#!/bin/bash
set -euo pipefail
umask 022
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C TZ=UTC ZERO_AR_DATE=1
unset CFLAGS CXXFLAGS CPPFLAGS LDFLAGS CPATH CPLUS_INCLUDE_PATH C_INCLUDE_PATH LIBRARY_PATH \
  CMAKE_PREFIX_PATH CMAKE_TOOLCHAIN_FILE PKG_CONFIG_PATH OPENSSL_ROOT_DIR MAKEFLAGS ARCHFLAGS
repository_root="$(cd "$(dirname "$0")/.." && pwd -P)"
source "$repository_root/Native/versions.env"
export SOURCE_DATE_EPOCH MACOSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export CC=clang CXX=clang++
[[ "$(uname -m)" == arm64 && "$(xcodebuild -version)" == "$(printf 'Xcode %s\nBuild version %s' "$XCODE_VERSION" "$XCODE_BUILD_VERSION")" \
   && "$(xcrun --sdk macosx --show-sdk-build-version)" == "$SDK_BUILD_VERSION" ]] || {
  echo "Require arm64 Xcode $XCODE_VERSION ($XCODE_BUILD_VERSION), macOS SDK build $SDK_BUILD_VERSION" >&2
  exit 1
}
[[ $# == 0 || ( $# == 1 && "$1" == --reference ) ]] || { echo "Usage: $0 [--reference]" >&2; exit 1; }

# Never pick up objects, generated config or source edits from another build.
work="${DAVE_NATIVE_WORK_DIR:-$repository_root/.build/native-rebuild}"
mkdir -p "$(dirname "$work")"
mkdir -m 700 "$work" || { echo "Choose a fresh DAVE_NATIVE_WORK_DIR" >&2; exit 1; }
work="$(cd "$work" && pwd -P)"
source_dir="$work/src/libdave"
build_dir="$work/build"
output_dir="$work/output"
framework_dir="$output_dir/Dave.xcframework"
prefix="$work/deps"
mkdir -p "$output_dir" "$work/src" "$prefix"
jobs="${DAVE_NATIVE_JOBS:-6}"
[[ "$jobs" =~ ^[1-9][0-9]*$ ]]

# An optional local cache holds only archives. Always verify a private copy.
extract_archive() {
  local name="$1" url="$2" digest="$3" archive="$work/source.tar.gz"
  if [[ -n "${DAVE_NATIVE_DOWNLOADS:-}" ]]; then
    cp "$DAVE_NATIVE_DOWNLOADS/${url##*/}" "$archive"
  else
    curl --fail --silent --show-error --location --proto '=https' --retry 3 "$url" -o "$archive"
  fi
  [[ "$(shasum -a 256 "$archive" | cut -d' ' -f1)" == "$digest" ]] || {
    echo "Checksum mismatch for $name" >&2; exit 1
  }
  mkdir "$work/src/$name"
  tar -xzf "$archive" --strip-components=1 -C "$work/src/$name"
  rm "$archive"
}
extract_archive libdave "https://codeload.github.com/discord/libdave/tar.gz/$LIBDAVE_REVISION" "$LIBDAVE_SHA256"
extract_archive mlspp "https://codeload.github.com/cisco/mlspp/tar.gz/$MLSPP_REVISION" "$MLSPP_SHA256"
extract_archive json "https://codeload.github.com/nlohmann/json/tar.gz/v$NLOHMANN_JSON_VERSION" "$NLOHMANN_JSON_SHA256"
extract_archive cmake "https://github.com/Kitware/CMake/releases/download/v$CMAKE_VERSION/cmake-$CMAKE_VERSION-macos-universal.tar.gz" "$CMAKE_SHA256"
extract_archive openssl "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz" "$OPENSSL_SHA256"
cmake_path="$work/src/cmake/CMake.app/Contents/bin/cmake"
[[ "$("$cmake_path" --version | awk 'NR==1 {print $3}')" == "$CMAKE_VERSION" ]]
cmp "$work/src/libdave/LICENSE" "$repository_root/ThirdPartyLicenses/libdave-MIT.txt"
cmp "$work/src/mlspp/LICENSE" "$repository_root/ThirdPartyLicenses/mlspp-BSD-2-Clause.txt"
sed "s/ *$//" "$work/src/json/LICENSE.MIT" | cmp - "$repository_root/ThirdPartyLicenses/nlohmann-json-MIT.txt"
cmp "$work/src/openssl/LICENSE.txt" "$repository_root/ThirdPartyLicenses/OpenSSL-Apache-2.0.txt"
# Apply only inside the extracted source, even if work is in a Git checkout.
(
  cd "$source_dir"
  patch -p1 -F 0 < "$repository_root/Native/patches/0001-generic-persisted-key-store.patch"
  patch -p1 -F 0 < "$repository_root/Native/patches/0002-test-remove-proposal.patch"
)

# Build in-tree using relative source names. No temporary install locations in
# buildinfo.h, and no dynamic module or system config loading in the consumer.
crypto="$work/src/openssl"
(
  cd "$crypto"
  /usr/bin/perl ./Configure darwin64-arm64-cc no-shared no-tests no-module no-dso no-autoload-config \
    --prefix=/var/empty/libdave --openssldir=/var/empty/libdave/ssl \
    "-mmacosx-version-min=$MACOS_DEPLOYMENT_TARGET"
  make -j"$jobs" build_generated
  make -j"$jobs" libcrypto.a
)

# No package registry or host libraries. Use explicit paths for OpenSSL,
# nlohmann_json and MLSPP in every dependent project.
configure_native() {
  local src="$1" build="$2"
  shift 2
  "$cmake_path" --fresh -S "$src" -B "$build" -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_DEPLOYMENT_TARGET" \
    -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_EXPORT_NO_PACKAGE_REGISTRY=ON \
    -DCMAKE_FIND_USE_PACKAGE_REGISTRY=OFF -DCMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY=OFF \
    -DCMAKE_CXX_FLAGS="-ffile-prefix-map=$work=/native -ffile-prefix-map=${work#/private}=/native" \
    "$@"
  "$cmake_path" --build "$build" --parallel "$jobs"
}
configure_native "$work/src/json" "$work/json-build" -DJSON_BuildTests=OFF
"$cmake_path" --install "$work/json-build"
deps=(
  "-Dnlohmann_json_DIR=$prefix/share/cmake/nlohmann_json"
  "-DOPENSSL_INCLUDE_DIR=$crypto/include"
  "-DOPENSSL_CRYPTO_LIBRARY=$crypto/libcrypto.a"
  -DOPENSSL_USE_STATIC_LIBS=TRUE -DOPENSSL_SSL_LIBRARY:FILEPATH=
  "-DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew;/usr/local" -DPKG_CONFIG_EXECUTABLE:FILEPATH=
)
configure_native "$work/src/mlspp" "$work/mls-build" "${deps[@]}" \
  -DMLS_CXX_NAMESPACE=mlspp -DDISABLE_GREASE=ON -DTESTING=OFF
"$cmake_path" --install "$work/mls-build"
configure_native "$repository_root/Native" "$build_dir" "${deps[@]}" \
  -DMLSPP_DIR="$prefix/share/MLSPP" -DDAVE_SOURCE_DIR="$source_dir" \
  -DDAVE_OPENSSL_VERSION="$OPENSSL_VERSION"

merged_archive="$output_dir/libdave_merged.a"
/usr/bin/libtool -static -o "$merged_archive" \
  "$build_dir/libdave-build/libdave.a" \
  "$prefix/lib/libbytes.a" "$prefix/lib/libtls_syntax.a" \
  "$prefix/lib/libhpke.a" "$prefix/lib/libmlspp.a" "$crypto/libcrypto.a"

xcodebuild -create-xcframework -library "$merged_archive" \
  -headers "$source_dir/cpp/includes" -output "$framework_dir"

python3 "$repository_root/Scripts/native-metadata.py" > "$framework_dir/BUILD-METADATA.json"
cp "${repository_root}/Native/SBOM.spdx.json" "${framework_dir}/SBOM.spdx.json"
mkdir -p "${framework_dir}/Licenses"
cp "${repository_root}"/ThirdPartyLicenses/*.txt "${framework_dir}/Licenses/"

(
  cd "${framework_dir}"
  find . -type f ! -name SHA256SUMS -print0 \
    | sort -z \
    | xargs -0 shasum -a 256 \
    | sed 's#  \./#  Frameworks/Dave.xcframework/#' \
    > "${framework_dir}/SHA256SUMS"
)

echo "Framework: ${framework_dir}"
echo "Integration helper: ${build_dir}/integration/dave_external_sender_helper"
