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

# Fails if component versions drift, so a module that a dependency bump missed
# is caught before release. Two checks:
#
# 1. Family check: every module of a family has the same version across all
#    manifests (full, slim, AIX). Families are the modules of one source repo
#    (see family() below), each split by major version (stable v1 and unstable
#    v0 modules are released with different versions). This catches a module
#    left on an old version while the rest of its family was bumped, even when
#    the module is only in one manifest.
# 2. Module check: each module has the same version in every manifest that
#    contains it. This also covers modules outside the families above.
#
# Known gap: a family with a single module (e.g. contrib v1, which today is
# only k8sattributesprocessor) has nothing to be compared against, and a module
# that moves to another major version in one manifest only lands in another
# family. Such drift is caught only by the module check, so only when the
# module is in more than one manifest.
#
# Adapted from the upstream opentelemetry-collector-releases
# scripts/validate-version-consistency.sh. Modules pinned on purpose (e.g.
# jmxreceiver) are listed in version-consistency-ignore.txt and skipped by the
# family check only: a pin must still be the same in every manifest. An entry
# fails the check once it is stale: its module is in no manifest, or it is
# already on the version of the rest of its family.
#
# Every gomod: entry in the component sections is checked, both the
# "- gomod: <module> <version>" and the "- name: ..." + "gomod: ..." forms.
# replaces: and dist: are not components, so versions pinned through replaces:
# are not checked here. The AIX-vs-full part overlaps with check-aix-manifest.sh.
#
# Usage: check-version-consistency.sh [manifest...]
# Without arguments, every manifests/*/manifest*.yaml is checked.
set -eu

# Modules skipped by the family check; see the file for the format.
ignore_file="$(dirname "$0")/version-consistency-ignore.txt"
[ -f "$ignore_file" ] || { echo "ignore list not found: $ignore_file"; exit 1; }
IGNORED_MODULES=$(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$ignore_file")

if [ "$#" -eq 0 ]; then
	set -- manifests/*/manifest*.yaml
fi

for f in "$@"; do
	[ -f "$f" ] || { echo "manifest not found: $f"; exit 1; }
done

# Prints "<module> <version> <file>" for every checked component.
components() {
	for f in "$@"; do
		awk -v file="$f" '
			{ sub(/\r$/, "") }
			/^[a-z_]+:/ { s = $1 }
			s ~ /^(extensions|exporters|processors|receivers|connectors|providers|converters):$/ && ($1 == "gomod:" || ($1 == "-" && $2 == "gomod:")) {
				line = $0; gsub(/["\047]/, "", line); n = split(line, f, " ")
				i = (f[1] == "-") ? 3 : 2
				mod = f[i]; ver = f[i + 1]
				if (ver == "" || ver ~ /^#/) { print "missing version: " file ": " mod > "/dev/stderr"; exit 2 }
				print mod, ver, file
			}' "$f"
	done
}

# Prints the family of a module, or nothing when it belongs to none. The major
# version is part of the family.
family() {
	case "$1" in
	github.com/open-telemetry/opentelemetry-collector-contrib/*) fam="contrib" ;;
	go.opentelemetry.io/collector/*) fam="core" ;;
	github.com/dynatrace/dynatrace-bindplane-otel-contrib/*) fam="dynatrace-bindplane-otel-contrib" ;;
	github.com/dynatrace/dynatrace-bindplane-otel-collector/*) fam="dynatrace-bindplane-otel-collector" ;;
	github.com/Dynatrace/dt-otelcol-edge-processing-components/*) fam="dt-otelcol-edge-processing-components" ;;
	*) return 0 ;;
	esac
	echo "$fam-${2%%.*}"
}

is_ignored() {
	printf '%s\n' "$IGNORED_MODULES" | grep -qxF "$1"
}

tmp=$(mktemp)
fam_tmp=$(mktemp)
ign_tmp=$(mktemp)
trap 'rm -f "$tmp" "$fam_tmp" "$ign_tmp"' EXIT

# Not piped, so set -e stops the script when awk fails on a missing version.
components "$@" > "$tmp"

failed=0

# A manifest without components means the parser no longer matches its layout;
# fail instead of reporting it as consistent.
for f in "$@"; do
	if ! awk -v f="$f" '$3 == f { found = 1; exit } END { exit !found }' "$tmp"; then
		failed=1
		echo "no components found in $f; does the parser still match the manifest layout?"
	fi
done

# 1. Family check, on "<family> <module> <version> <file>" lines. Ignored
# modules go to a separate file, used for the stale check below.
while read -r mod ver file; do
	fam=$(family "$mod" "$ver")
	if is_ignored "$mod"; then
		echo "${fam:--} $mod $ver" >> "$ign_tmp"
	elif [ -n "$fam" ]; then
		echo "$fam $mod $ver $file"
	fi
done < "$tmp" > "$fam_tmp"

for fam in $(awk '{ print $1 }' "$fam_tmp" | sort -u); do
	versions=$(awk -v f="$fam" '$1 == f { print $3 }' "$fam_tmp" | sort -u)
	if [ "$(echo "$versions" | wc -l)" -gt 1 ]; then
		failed=1
		echo "$fam modules have more than one version:"
		# Count per version; list the modules of every version but the most
		# used one, or of every version when the counts tie.
		awk -v f="$fam" '
			$1 == f { n[$3]++; m[$3] = m[$3] "\n    " $2 " (" $4 ")" }
			END {
				for (v in n) {
					if (n[v] > max) { max = n[v]; top = v; ties = 0 }
					else if (n[v] == max) ties = 1
				}
				for (v in n) {
					printf "  %s: %d entries", v, n[v]
					if (v == top && !ties) print " (most used)"; else print ":" m[v]
				}
			}' "$fam_tmp"
	fi
done

# Stale ignore entries: the module is in no manifest, or every entry of it is
# on the single version of the rest of its family.
for mod in $IGNORED_MODULES; do
	if ! awk -v m="$mod" '$2 == m { found = 1; exit } END { exit !found }' "$ign_tmp"; then
		failed=1
		echo "stale ignore entry, module is in no manifest: $mod"
		continue
	fi
	# Stale when the module has one version, in one family, and that is the
	# only version of the rest of the family.
	mod_fam=$(awk -v m="$mod" '$2 == m { print $1 }' "$ign_tmp" | sort -u)
	mod_ver=$(awk -v m="$mod" '$2 == m { print $3 }' "$ign_tmp" | sort -u)
	fam_ver=$(awk -v f="$mod_fam" '$1 == f { print $3 }' "$fam_tmp" | sort -u)
	if [ "$mod_fam" != "-" ] && [ "$(echo "$mod_fam" | wc -l)" -eq 1 ] &&
		[ "$(echo "$mod_ver" | wc -l)" -eq 1 ] && [ "$mod_ver" = "$fam_ver" ]; then
		failed=1
		echo "stale ignore entry, module is on its family version $mod_ver: $mod"
	else
		echo "Skipping ignored module in family check: $mod"
	fi
done

# 2. Module check, for every module including ignored ones.
for mod in $(awk '{ print $1 }' "$tmp" | sort -u); do
	versions=$(awk -v m="$mod" '$1 == m { print $2 }' "$tmp" | sort -u)
	if [ "$(echo "$versions" | wc -l)" -gt 1 ]; then
		failed=1
		echo "$mod has more than one version:"
		awk -v m="$mod" '$1 == m { print "  " $2 ": " $3 }' "$tmp"
	fi
done

if [ "$failed" -ne 0 ]; then
	echo "Use one version per module family and per module in every manifest,"
	echo "or list a module that is pinned on purpose in $ignore_file."
	exit 1
fi
echo "Component versions are consistent across: $*"
