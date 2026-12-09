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

# Fails if a component module has different versions in different manifests
# (full, slim, AIX), so the distros do not drift apart.
#
# Adapted from the upstream opentelemetry-collector-releases
# scripts/validate-version-consistency.sh. Upstream requires one version for
# all core and all contrib components; here each module is compared on its own,
# because DBDOT deliberately pins single components to an older version (e.g.
# jmxreceiver, or a component held back during an OTel bump). A pin is fine as
# long as every manifest that contains the module uses the same version.
#
# Every gomod: entry in the component sections is checked, both the
# "- gomod: <module> <version>" and the "- name: ..." + "gomod: ..." forms.
# replaces: and dist: are not components, so versions pinned through replaces:
# are not checked here. The AIX-vs-full part overlaps with check-aix-manifest.sh.
#
# Usage: check-version-consistency.sh [manifest...]
# Without arguments, every manifests/*/manifest*.yaml is checked.
set -eu

# Modules skipped by this check; see the file for the format.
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

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

# Not piped, so set -e stops the script when awk fails on a missing version.
components "$@" > "$tmp"

failed=0
for mod in $(awk '{ print $1 }' "$tmp" | sort -u); do
	if printf '%s\n' "$IGNORED_MODULES" | grep -qxF "$mod"; then
		echo "Skipping ignored module: $mod"
		continue
	fi
	versions=$(awk -v m="$mod" '$1 == m { print $2 }' "$tmp" | sort -u)
	if [ "$(echo "$versions" | wc -l)" -gt 1 ]; then
		failed=1
		echo "$mod has more than one version:"
		awk -v m="$mod" '$1 == m { print "  " $2 ": " $3 }' "$tmp"
	fi
done

if [ "$failed" -ne 0 ]; then
	echo "Use the same version of each module in every manifest."
	exit 1
fi
echo "Component versions are consistent across: $*"
