#!/bin/sh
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

# Prints the GitHub release notes of a version: a "Full build" and a "Slim build"
# section, each with the version's section of that build's changelog.
#
# Fails when a changelog has no section for the version (or more than one), so a
# release cannot go out without its changelog, and when the notes are longer than
# GitHub allows.
#
# Usage: release-notes.sh <version> [full changelog] [slim changelog]
#   version         the release tag, e.g. v1.2.3; the changelog sections are "## v1.2.3"
#   full changelog  defaults to CHANGELOG.md
#   slim changelog  defaults to CHANGELOG-slim.md

usage="usage: $0 <version> [full changelog] [slim changelog]"
version=${1:?$usage}
full_changelog=${2:-CHANGELOG.md}
slim_changelog=${3:-CHANGELOG-slim.md}

# GitHub rejects release notes longer than this many characters.
max_chars=125000

# cut_section <changelog>: prints the body of the changelog's "## <version>"
# section, without the heading, the <!-- previous-version --> marker chloggen
# ends each section with, and leading and trailing blank lines.
cut_section() {
  if [ ! -f "$1" ]; then
    echo "error: $1 not found" >&2
    return 1
  fi
  awk -v heading="## $version" '
    $0 == heading { found++; in_section = (found == 1); next }
    in_section && (/^## / || $0 == "<!-- previous-version -->") { in_section = 0 }
    in_section { lines[++n] = $0 }
    END {
      if (found == 0) exit 2
      if (found > 1) exit 3
      first = 1
      while (first <= n && lines[first] ~ /^[ \t]*$/) first++
      last = n
      while (last >= first && lines[last] ~ /^[ \t]*$/) last--
      for (i = first; i <= last; i++) print lines[i]
    }' "$1"
  case $? in
    0) ;;
    2) echo "error: $1 has no \"## $version\" section, run 'make chlog-update VERSION=$version' before tagging" >&2; return 1 ;;
    3) echo "error: $1 has more than one \"## $version\" section" >&2; return 1 ;;
    *) echo "error: reading $1 failed" >&2; return 1 ;;
  esac
}

# build_notes <title> <changelog>
build_notes() {
  body=$(cut_section "$2") || return 1
  printf '## %s\n\n%s\n' "$1" "${body:-No changes in this build.}"
}

full_notes=$(build_notes "Full build" "$full_changelog") || exit 1
slim_notes=$(build_notes "Slim build" "$slim_changelog") || exit 1
notes=$(printf '%s\n\n%s\n' "$full_notes" "$slim_notes")

# Count characters, not bytes: drop the UTF-8 continuation bytes and count the rest.
chars=$(printf '%s\n' "$notes" | LC_ALL=C tr -d '\200-\277' | wc -c | tr -d ' ')
if [ "$chars" -gt "$max_chars" ]; then
  echo "error: the release notes have $chars characters, GitHub allows $max_chars" >&2
  exit 1
fi

printf '%s\n' "$notes"
