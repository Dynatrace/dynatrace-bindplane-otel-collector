#!/bin/sh
# Copyright  Dynatrace LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Checks that every platform built by its own goreleaser config (AIX, the BSDs, Solaris and illumos)
# is signed and summed like the others: its config signs with cosign and GPG (<archive>.gpg.sig, which
# the install script and Bindplane's offline upload use) and writes no checksum file of its own, and
# the main config of the same product lists its <name>-dist folder in the main SHA256SUMS, the GitHub
# release and the GCS upload. Bindplane reads only the main SHA256SUMS.
set -eu

# product split-config dist-folder
SPLITS="dynatrace-bindplane-otel-collector .goreleaser-aix.yml aix-dist
dynatrace-bindplane-otel-collector .goreleaser-bsd.yml bsd-dist
dynatrace-bindplane-otel-collector .goreleaser-solaris.yml sunos-dist
dynatrace-bindplane-otel-collector-slim .goreleaser-bsd.yml bsd-dist"

# section <file> <top-level key> prints the lines of that top-level section.
section() {
	awk -v key="$2:" '/^[^[:space:]#]/ { in_s = ($1 == key) } in_s' "$1"
}

fail=0
err() {
	echo "$1" >&2
	fail=1
}

echo "$SPLITS" | while read -r product config dist; do
	split=manifests/$product/$config
	main=manifests/$product/.goreleaser.yml

	signs=$(section "$split" signs)
	echo "$signs" | grep -q 'cmd: cosign' || err "$split: signs must include cosign"
	echo "$signs" | grep -q 'cmd: gpg' || err "$split: signs must include gpg"
	# shellcheck disable=SC2016 # the literal goreleaser template
	echo "$signs" | grep -qF 'signature: "${artifact}.gpg.sig"' || err "$split: the gpg signature must be \${artifact}.gpg.sig"
	section "$split" checksum | grep -q 'disable: true' ||
		err "$split: checksum must be disabled, the main SHA256SUMS of $main lists the $dist archives"

	section "$main" checksum | grep -qF "glob: \"./$dist/*.tar.gz\"" ||
		err "$main: checksum.extra_files must list ./$dist/*.tar.gz"
	section "$main" release | grep -qF "glob: \"./$dist/*\"" ||
		err "$main: release.extra_files must list ./$dist/*"
	# The slim build uploads nothing extra to GCS.
	if section "$main" blobs | grep -q 'extra_files:'; then
		section "$main" blobs | grep -qF "glob: \"./$dist/*\"" ||
			err "$main: blobs extra_files must list ./$dist/*"
	fi
	[ "$fail" -eq 0 ] || exit 1
done
