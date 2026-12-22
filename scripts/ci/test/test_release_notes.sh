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

# Tests for release-notes.sh.
# Usage: test_release_notes.sh [path-to-release-notes.sh]
SCRIPT=${1:-$(dirname "$0")/../release-notes.sh}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0

ok() { pass=$((pass+1)); echo "PASS $1"; }
ko() { fail=$((fail+1)); echo "FAIL $1: $2"; }

# changelog <file> <sections...>: writes a changelog in the layout chloggen
# writes, with one "## <version>" section per "<version>=<body>" argument.
changelog() {
  file=$1; shift
  printf '<!-- header -->\n\n# Changelog\n\n<!-- next version -->\n' > "$file"
  for s in "$@"; do
    printf '\n## %s\n\n%s\n\n<!-- previous-version -->\n' "${s%%=*}" "${s#*=}" >> "$file"
  done
}

# expect_ok <name> <version> <expected notes>
expect_ok() {
  got=$(sh "$SCRIPT" "$2" "$WORK/full.md" "$WORK/slim.md" 2>"$WORK/err") || { ko "$1" "exit $?: $(cat "$WORK/err")"; return; }
  if [ "$got" = "$3" ]; then ok "$1"; else ko "$1" "got:
$got
want:
$3"; fi
}

# expect_fail <name> <version> <part of the expected error>
expect_fail() {
  if sh "$SCRIPT" "$2" "$WORK/full.md" "$WORK/slim.md" >"$WORK/out" 2>"$WORK/err"; then
    ko "$1" "exit 0, want an error"
  elif ! grep -qF "$3" "$WORK/err"; then
    ko "$1" "error '$(cat "$WORK/err")' does not contain '$3'"
  elif [ -s "$WORK/out" ]; then
    ko "$1" "printed notes on error"
  else
    ok "$1"
  fi
}

changelog "$WORK/full.md" "v1.2.30=- \`a\`: Not this one. (#9)" "v1.2.3=### 🧰 Bug fixes 🧰

- \`a\`: Full fix. (#1)
  Subtext." "v1.2.2=- \`a\`: Older. (#0)"
changelog "$WORK/slim.md" "v1.2.3=- \`b\`: Slim fix. (#2)" "v1.2.2=- \`b\`: Older. (#0)"
expect_ok "cuts the version's section from both changelogs" v1.2.3 "## Full build

### 🧰 Bug fixes 🧰

- \`a\`: Full fix. (#1)
  Subtext.

## Slim build

- \`b\`: Slim fix. (#2)"

changelog "$WORK/slim.md" "v1.2.3=" "v1.2.2=- \`b\`: Older. (#0)"
expect_ok "an empty section says so" v1.2.3 "## Full build

### 🧰 Bug fixes 🧰

- \`a\`: Full fix. (#1)
  Subtext.

## Slim build

No changes in this build."

expect_fail "fails without a section in the full changelog" v1.2.4 "full.md has no \"## v1.2.4\" section"

changelog "$WORK/slim.md" "v1.2.2=- \`b\`: Older. (#0)"
expect_fail "fails without a section in the slim changelog" v1.2.3 "slim.md has no \"## v1.2.3\" section"

changelog "$WORK/slim.md" "v1.2.3=- \`b\`: Slim fix. (#2)" "v1.2.3=- \`b\`: Again. (#3)"
expect_fail "fails with two sections for the version" v1.2.3 "more than one"

rm "$WORK/slim.md"
expect_fail "fails without the slim changelog" v1.2.3 "slim.md not found"

# The notes add 33 characters ("## Full build", "## Slim build" and the line
# breaks around them) to the two section bodies: 124958 + 9 + 33 = 125000.
long=$(head -c 124958 /dev/zero | tr '\0' x)
changelog "$WORK/full.md" "v1.2.3=$long"
changelog "$WORK/slim.md" "v1.2.3=yyyyyyyyy"
if notes=$(sh "$SCRIPT" v1.2.3 "$WORK/full.md" "$WORK/slim.md" 2>/dev/null) && [ "$(printf '%s\n' "$notes" | wc -c | tr -d ' ')" -eq 125000 ]; then
  ok "allows notes of 125000 characters"
else
  ko "allows notes of 125000 characters" "failed or wrong length"
fi
changelog "$WORK/slim.md" "v1.2.3=yyyyyyyyyy"
expect_fail "fails above 125000 characters" v1.2.3 "125001 characters, GitHub allows 125000"

# Multi-byte characters count once: 125000 characters, more than 125000 bytes.
changelog "$WORK/slim.md" "v1.2.3=yyyyyyyy€"
if sh "$SCRIPT" v1.2.3 "$WORK/full.md" "$WORK/slim.md" >/dev/null 2>&1; then
  ok "counts characters, not bytes"
else
  ko "counts characters, not bytes" "failed"
fi

echo "pass=$pass fail=$fail"; [ $fail -eq 0 ]
