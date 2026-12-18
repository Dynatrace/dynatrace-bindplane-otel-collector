#!/usr/bin/env bash
# Copyright  Dynatrace LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Bundles the release artifacts into tarballs that get attached to the release.
#
# Produces, in the current directory:
#   <product>-<version>-artifacts-linux.tar.gz    Linux only
#   <product>-<version>-artifacts-darwin.tar.gz   macOS only
#   <product>-<version>-artifacts-windows.tar.gz  Windows only
#   <product>-<version>-artifacts-aix.tar.gz      AIX only
#   <product>-<version>-artifacts-<os>.tar.gz     one per BSD, Solaris and illumos
#                                                 OS (freebsd, openbsd, netbsd,
#                                                 dragonfly, solaris, illumos)
#
# Bindplane merges per-platform bundles uploaded for the same version, so each
# bundle is self-contained: it carries every artifact for its platforms, the
# full SHA256SUMS file, and gpg-keys.tar.gz. Verify a per-platform bundle's
# contents with `sha256sum -c --ignore-missing`.
#
# Usage: create-artifact-bundles.sh <version> [product]
#
# product is the prefix of the bundle names and defaults to
# dynatrace-bindplane-otel-collector.
#
# Run from the repository root after goreleaser has populated ./dist, the
# MSIs have been downloaded to the root, the AIX packages to ./aix-dist, the BSD
# archives to ./bsd-dist and the Solaris and illumos archives to ./sunos-dist.
# A missing directory means no bundles for its platforms. The bundle of an OS
# holds every archive of that OS with its cosign bundle and GPG signature.
#
# BUNDLE_INSTALLERS (default true) controls whether the install scripts and the
# MSIs are bundled. Builds that ship neither, like the slim build, set it to
# false.

set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "usage: $0 <version> [product]" >&2
  exit 1
fi

version="$1"
product="${2:-dynatrace-bindplane-otel-collector}"
prefix="${product}-${version}"

# Fail on a glob that matches nothing rather than copying the literal pattern.
shopt -s failglob

# bundle <label> <file>... tars the given files into <prefix>-<label>.tar.gz.
bundle() {
  local label="$1"
  shift
  local dir="bundle-${label}"
  rm -rf "$dir"
  mkdir "$dir"
  cp "$@" "$dir"
  tar -czvf "${prefix}-${label}.tar.gz" -C "$dir" .
}

# Files every bundle needs, regardless of platform.
common=(
  ./release_deps/gpg-keys.tar.gz
  ./dist/*SHA256SUMS
)

# Optional files. These are not allowed to fail the run when missing, so they
# are collected with failglob off and nullglob on.
shopt -u failglob
shopt -s nullglob
aix=(./aix-dist/*)
split_archives=(./bsd-dist/*.tar.gz ./sunos-dist/*.tar.gz)
shopt -u nullglob
shopt -s failglob

installers_unix=()
installers_macos=()
installers_windows=()
msis=()
if [ "${BUNDLE_INSTALLERS:-true}" = "true" ]; then
  installers_unix=(./scripts/install/install_unix.sh)
  installers_macos=(./scripts/install/install_macos.sh)
  installers_windows=(./scripts/install/install_windows.ps1)
  msis=(
    ./dynatrace-bindplane-otel-collector-amd64.msi
    ./dynatrace-bindplane-otel-collector-arm64.msi
  )
fi

# "${arr[@]+"${arr[@]}"}" expands an empty array to nothing under set -u on
# every bash version.
bundle artifacts-linux \
  "${common[@]}" \
  ${installers_unix[@]+"${installers_unix[@]}"} \
  ./dist/*-linux-*.tar.gz \
  ./dist/*.rpm \
  ./dist/*.deb

bundle artifacts-darwin \
  "${common[@]}" \
  ${installers_macos[@]+"${installers_macos[@]}"} \
  ./dist/*-darwin-*.tar.gz

bundle artifacts-windows \
  "${common[@]}" \
  ${installers_windows[@]+"${installers_windows[@]}"} \
  ${msis[@]+"${msis[@]}"} \
  ./dist/*-windows-*.zip

# Builds without AIX packages, like the slim build, have no AIX bundle.
if [ "${#aix[@]}" -gt 0 ]; then
  bundle artifacts-aix \
    "${common[@]}" \
    ./scripts/install/install_unix.sh \
    "${aix[@]}"
fi

# The BSD, Solaris and illumos archives are named <prefix>-<os>-<arch>.tar.gz.
# Each OS gets its own bundle. An archive of another product or version would
# not be bundled at all, so it fails the run instead.
split_oses=()
for archive in ${split_archives[@]+"${split_archives[@]}"}; do
  name="${archive##*/}"
  case "$name" in
    "${prefix}"-*-*.tar.gz) ;;
    *)
      echo "error: ${archive} is not named ${prefix}-<os>-<arch>.tar.gz" >&2
      exit 1
      ;;
  esac
  os="${name#"${prefix}"-}"
  os="${os%%-*}"
  case " ${split_oses[*]-} " in
    *" ${os} "*) ;;
    *) split_oses+=("$os") ;;
  esac
done

# install_unix.sh is the only way to install these archives, so their bundles
# carry it even for builds that bundle no other installer, as the AIX bundle does.
for os in ${split_oses[@]+"${split_oses[@]}"}; do
  bundle "artifacts-${os}" \
    "${common[@]}" \
    ./scripts/install/install_unix.sh \
    ./*-dist/"${prefix}-${os}"-*
done
