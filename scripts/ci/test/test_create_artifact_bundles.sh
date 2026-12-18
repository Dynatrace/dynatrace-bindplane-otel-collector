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

# Runs create-artifact-bundles.sh against fake release trees and checks which
# bundles it makes and what each one holds. Bindplane's offline upload takes a
# platform only when its bundle has the archive, the installer and the
# SHA256SUMS, so a bundle missing one of them is a failure here.
# Usage: test_create_artifact_bundles.sh [path-to-create-artifact-bundles.sh]
set -u

SCRIPT=${1:-$(dirname "$0")/../create-artifact-bundles.sh}
case "$SCRIPT" in /*) ;; *) SCRIPT="$(pwd)/$SCRIPT" ;; esac
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
pass=0
fail=0
VERSION=v1.2.3

# fake_tree <dir> <product> <bsd-platforms> <sunos-platforms>
# Lays out what the release job has before it bundles: goreleaser's dist, the
# install scripts, the MSIs, gpg-keys.tar.gz and the archives of the split builds, each
# with its cosign bundle and GPG signature.
fake_tree() {
  local dir=$1 product=$2 bsd=$3 sunos=$4 p
  local prefix="$product-$VERSION"
  mkdir -p "$dir/dist" "$dir/release_deps" "$dir/scripts/install"
  for f in install_unix.sh install_macos.sh install_windows.ps1; do
    echo "$f" > "$dir/scripts/install/$f"
  done
  echo keys > "$dir/release_deps/gpg-keys.tar.gz"
  echo sums > "$dir/dist/$prefix-SHA256SUMS"
  echo a > "$dir/dist/$prefix-linux-amd64.tar.gz"
  echo a > "$dir/dist/${product}_${VERSION}_linux_amd64.rpm"
  echo a > "$dir/dist/${product}_${VERSION}_linux_amd64.deb"
  echo a > "$dir/dist/$prefix-darwin-arm64.tar.gz"
  echo a > "$dir/dist/$prefix-windows-amd64.zip"
  echo a > "$dir/dynatrace-bindplane-otel-collector-amd64.msi"
  echo a > "$dir/dynatrace-bindplane-otel-collector-arm64.msi"
  for p in $bsd; do
    mkdir -p "$dir/bsd-dist"
    for ext in "" .sigstore.json .gpg.sig; do
      echo a > "$dir/bsd-dist/$prefix-$p.tar.gz$ext"
    done
  done
  for p in $sunos; do
    mkdir -p "$dir/sunos-dist"
    for ext in "" .sigstore.json .gpg.sig; do
      echo a > "$dir/sunos-dist/$prefix-$p.tar.gz$ext"
    done
  done
}

# bundle_files <tarball> lists the files in a bundle, one per line, sorted.
bundle_files() {
  tar -tzf "$1" | sed -e 's|^\./||' -e '/^$/d' -e '/\/$/d' | sort
}

# expect_bundle <case> <dir> <product> <label> <expected file>...
expect_bundle() {
  local name=$1 dir=$2 product=$3 label=$4
  shift 4
  local tarball="$dir/$product-$VERSION-$label.tar.gz"
  if [ ! -f "$tarball" ]; then
    fail=$((fail + 1))
    echo "FAIL $name: no $label bundle"
    return
  fi
  local want got
  want=$(printf '%s\n' "$@" | sort)
  got=$(bundle_files "$tarball")
  if [ "$want" = "$got" ]; then
    pass=$((pass + 1))
    echo "PASS $name: $label"
  else
    fail=$((fail + 1))
    echo "FAIL $name: $label"
    diff <(echo "$want") <(echo "$got") | sed 's/^/    /'
  fi
}

# expect_no_bundle <case> <dir> <product> <label>
expect_no_bundle() {
  local name=$1 dir=$2 product=$3 label=$4
  if [ -e "$dir/$product-$VERSION-$label.tar.gz" ]; then
    fail=$((fail + 1))
    echo "FAIL $name: unexpected $label bundle"
  else
    pass=$((pass + 1))
    echo "PASS $name: no $label bundle"
  fi
}

# run_bundles <dir> <product> [env...]
run_bundles() {
  local dir=$1 product=$2
  shift 2
  if ! (cd "$dir" && env "$@" bash "$SCRIPT" "$VERSION" "$product" >"$dir/out.log" 2>&1); then
    fail=$((fail + 1))
    echo "FAIL $product: create-artifact-bundles.sh exited non-zero"
    sed 's/^/    /' "$dir/out.log" | tail -20
    return 1
  fi
}

# signed <prefix> <platform> lists a split build's archive with its signatures.
signed() {
  echo "$1-$2.tar.gz" "$1-$2.tar.gz.sigstore.json" "$1-$2.tar.gz.gpg.sig"
}

# The full build: every BSD and SunOS platform it releases gets an offline
# bundle per OS, with install_unix.sh, the full SHA256SUMS and the GPG keys.
case_full() {
  local dir="$WORK/full" product=dynatrace-bindplane-otel-collector
  local prefix="$product-$VERSION"
  local common=("$prefix-SHA256SUMS" gpg-keys.tar.gz install_unix.sh)
  fake_tree "$dir" "$product" \
    "freebsd-amd64 freebsd-arm64 freebsd-arm openbsd-amd64 openbsd-arm64 openbsd-riscv64 netbsd-amd64 netbsd-arm64 dragonfly-amd64" \
    "solaris-amd64 illumos-amd64"
  run_bundles "$dir" "$product" BUNDLE_INSTALLERS=true || return
  # shellcheck disable=SC2046 # word splitting of signed's file list is wanted
  expect_bundle full "$dir" "$product" artifacts-freebsd "${common[@]}" \
    $(signed "$prefix" freebsd-amd64) $(signed "$prefix" freebsd-arm64) $(signed "$prefix" freebsd-arm)
  # shellcheck disable=SC2046
  expect_bundle full "$dir" "$product" artifacts-openbsd "${common[@]}" \
    $(signed "$prefix" openbsd-amd64) $(signed "$prefix" openbsd-arm64) $(signed "$prefix" openbsd-riscv64)
  # shellcheck disable=SC2046
  expect_bundle full "$dir" "$product" artifacts-netbsd "${common[@]}" \
    $(signed "$prefix" netbsd-amd64) $(signed "$prefix" netbsd-arm64)
  # shellcheck disable=SC2046
  expect_bundle full "$dir" "$product" artifacts-dragonfly "${common[@]}" $(signed "$prefix" dragonfly-amd64)
  # shellcheck disable=SC2046
  expect_bundle full "$dir" "$product" artifacts-solaris "${common[@]}" $(signed "$prefix" solaris-amd64)
  # shellcheck disable=SC2046
  expect_bundle full "$dir" "$product" artifacts-illumos "${common[@]}" $(signed "$prefix" illumos-amd64)
  # The existing bundles keep their contents.
  expect_bundle full "$dir" "$product" artifacts-linux "${common[@]}" \
    "$prefix-linux-amd64.tar.gz" "${product}_${VERSION}_linux_amd64.rpm" "${product}_${VERSION}_linux_amd64.deb"
}

# The slim build ships no MSIs or install scripts in its other bundles, but the
# BSD archives install only through install_unix.sh, so the BSD bundles carry
# it, as the AIX bundle does. Slim has no SunOS archives.
case_slim() {
  local dir="$WORK/slim" product=dynatrace-bindplane-otel-collector-slim
  local prefix="$product-$VERSION"
  local common=("$prefix-SHA256SUMS" gpg-keys.tar.gz install_unix.sh)
  fake_tree "$dir" "$product" "openbsd-amd64 openbsd-arm netbsd-arm dragonfly-amd64" ""
  run_bundles "$dir" "$product" BUNDLE_INSTALLERS=false || return
  # shellcheck disable=SC2046
  expect_bundle slim "$dir" "$product" artifacts-openbsd "${common[@]}" \
    $(signed "$prefix" openbsd-amd64) $(signed "$prefix" openbsd-arm)
  # shellcheck disable=SC2046
  expect_bundle slim "$dir" "$product" artifacts-netbsd "${common[@]}" $(signed "$prefix" netbsd-arm)
  # shellcheck disable=SC2046
  expect_bundle slim "$dir" "$product" artifacts-dragonfly "${common[@]}" $(signed "$prefix" dragonfly-amd64)
  expect_no_bundle slim "$dir" "$product" artifacts-freebsd
  expect_no_bundle slim "$dir" "$product" artifacts-solaris
  expect_no_bundle slim "$dir" "$product" artifacts-illumos
  expect_bundle slim "$dir" "$product" artifacts-linux "$prefix-SHA256SUMS" gpg-keys.tar.gz \
    "$prefix-linux-amd64.tar.gz" "${product}_${VERSION}_linux_amd64.rpm" "${product}_${VERSION}_linux_amd64.deb"
}

# A build without the split builds' archives makes no BSD or SunOS bundles.
case_none() {
  local dir="$WORK/none" product=dynatrace-bindplane-otel-collector
  fake_tree "$dir" "$product" "" ""
  run_bundles "$dir" "$product" BUNDLE_INSTALLERS=true || return
  local label
  for label in freebsd openbsd netbsd dragonfly solaris illumos aix; do
    expect_no_bundle none "$dir" "$product" "artifacts-$label"
  done
}

# A split build archive whose name does not fit <product>-<version>-<os>-<arch>
# would be left out of every bundle without a word, so it fails the run.
case_unknown() {
  local dir="$WORK/unknown" product=dynatrace-bindplane-otel-collector
  fake_tree "$dir" "$product" "freebsd-amd64" ""
  echo a > "$dir/bsd-dist/other-v9.9.9-freebsd-amd64.tar.gz"
  if (cd "$dir" && BUNDLE_INSTALLERS=true bash "$SCRIPT" "$VERSION" "$product" >"$dir/out.log" 2>&1); then
    fail=$((fail + 1))
    echo "FAIL unknown: an archive of another product or version was accepted"
  else
    pass=$((pass + 1))
    echo "PASS unknown: rejected"
  fi
}

case_full
case_slim
case_none
case_unknown

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
