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

# TEST BUILD ONLY (dylanmyers/unix-testing): re-cuts the combined host metrics branch of the
# Bindplane contrib fork for one contrib release tag, then re-pins the hostmetrics and filestats
# replace directives of every manifest and of pkg/hostmetricsshim/go.mod to its tip.
#
# The branch is the release tag plus the commits of each listed upstream PR, cherry-picked in the
# order given. A PR that is already merged into the tag is dropped. A commit that is already on the
# branch (same patch, as for a PR stacked on an earlier one) is skipped.
#
# Usage:
#   scripts/recut-contrib-combined.sh [--apply] [--contrib-dir DIR] [--branch NAME] TAG PR...
#
#   TAG   contrib release tag, e.g. v0.168.0
#   PR    upstream open-telemetry/opentelemetry-collector-contrib PR numbers, e.g. 54112 54123
#
# Without --apply (the default) it is a dry run: it builds the branch in a temporary worktree,
# compares its tree with the branch on the push remote, and prints the DBDOT pin diff without
# writing anything or pushing. With --apply it pushes the branch to the Bindplane remote with
# --force-with-lease, edits the DBDOT files in place and runs `go mod tidy` in
# pkg/hostmetricsshim. It never commits in DBDOT.
#
# Environment:
#   CONTRIB_DIR      contrib clone (default ~/git/opentelemetry-collector-contrib)
#   PUSH_REMOTE      remote that holds the combined branch (default bindplane, the observIQ fork)
#   UPSTREAM_REMOTE  remote for open-telemetry/opentelemetry-collector-contrib (default upstream)
#   UPSTREAM_REPO    GitHub slug used with gh (default open-telemetry/opentelemetry-collector-contrib)

set -euo pipefail

APPLY=0
CONTRIB_DIR=${CONTRIB_DIR:-$HOME/git/opentelemetry-collector-contrib}
PUSH_REMOTE=${PUSH_REMOTE:-bindplane}
UPSTREAM_REMOTE=${UPSTREAM_REMOTE:-upstream}
UPSTREAM_REPO=${UPSTREAM_REPO:-open-telemetry/opentelemetry-collector-contrib}
BRANCH=""

usage() { sed -n '/^# Usage:/,/^# Environment:/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2; }
die() { echo "error: $*" >&2; exit 1; }
log() { echo "== $*" >&2; }

while [ $# -gt 0 ]; do
	case "$1" in
	--apply) APPLY=1 ;;
	--contrib-dir) CONTRIB_DIR=$2; shift ;;
	--branch) BRANCH=$2; shift ;;
	-h | --help) usage ;;
	--*) die "unknown flag $1" ;;
	*) break ;;
	esac
	shift
done
[ $# -ge 2 ] || usage
TAG=$1
shift
PRS=("$@")

case "$TAG" in v[0-9]*.[0-9]*.[0-9]*) ;; *) die "TAG must look like v0.168.0, got $TAG" ;; esac
# The origin remote of the contrib clone is Dylan's personal fork; the branch never goes there.
[ "$PUSH_REMOTE" != origin ] || die "refusing to push to origin; the combined branch lives on the Bindplane remote"
# v0.168.0 -> dylanmyers/hostmetrics-combined-test-v0.168
[ -n "$BRANCH" ] || BRANCH="dylanmyers/hostmetrics-combined-test-${TAG%.*}"

DBDOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v gh >/dev/null || die "gh is required"
git -C "$CONTRIB_DIR" rev-parse --git-dir >/dev/null || die "$CONTRIB_DIR is not a git clone"
cg() { git -C "$CONTRIB_DIR" "$@"; }

log "fetching $TAG and main from $UPSTREAM_REMOTE, $BRANCH from $PUSH_REMOTE"
cg fetch -q "$UPSTREAM_REMOTE" "refs/tags/$TAG:refs/tags/$TAG" "refs/heads/main:refs/remotes/$UPSTREAM_REMOTE/main"
UPSTREAM_MAIN=$(cg rev-parse "refs/remotes/$UPSTREAM_REMOTE/main")
cg rev-parse -q --verify "refs/tags/$TAG^{commit}" >/dev/null || die "tag $TAG not found"
OLD_TIP=""
if cg fetch -q "$PUSH_REMOTE" "refs/heads/$BRANCH" 2>/dev/null; then
	OLD_TIP=$(cg rev-parse FETCH_HEAD)
fi

WORK=$(mktemp -d)
WT="$WORK/contrib"
cleanup() {
	cg worktree remove --force "$WT" >/dev/null 2>&1 || true
	rm -rf "$WORK"
}
trap cleanup EXIT
cg worktree add -q --detach "$WT" "refs/tags/$TAG"
wt() { git -C "$WT" "$@"; }

INCLUDED=()
DROPPED=()
for pr in "${PRS[@]}"; do
	case "$pr" in '' | *[!0-9]*) die "PR must be a number, got $pr" ;; esac
	info=$(gh pr view "$pr" -R "$UPSTREAM_REPO" --json state,mergeCommit,title \
		--jq '[.state, (.mergeCommit.oid // ""), .title] | @tsv')
	state=$(cut -f1 <<<"$info")
	merge=$(cut -f2 <<<"$info")
	title=$(cut -f3- <<<"$info")
	if [ "$state" = MERGED ]; then
		cg cat-file -e "$merge^{commit}" 2>/dev/null || cg fetch -q "$UPSTREAM_REMOTE" "$merge"
		if cg merge-base --is-ancestor "$merge" "refs/tags/$TAG"; then
			log "#$pr dropped: merged as ${merge:0:11}, already in $TAG"
			DROPPED+=("$pr")
			continue
		fi
	elif [ "$state" != OPEN ]; then
		die "#$pr is $state; leave it off the list or reopen it"
	fi
	if [ "$state" = MERGED ]; then
		# Merged after the tag: take the change exactly as it landed on main.
		mflag=()
		[ "$(cg rev-list --parents -n 1 "$merge" | wc -w)" -le 2 ] || mflag=(-m 1)
		log "#$pr (merged as ${merge:0:11}, after $TAG) $title"
		wt cherry-pick -x "${mflag[@]}" "$merge" >/dev/null ||
			die "cherry-pick of #$pr (${merge:0:11}) conflicts on $TAG"
		INCLUDED+=("$pr")
		continue
	fi
	cg fetch -q "$UPSTREAM_REMOTE" "refs/pull/$pr/head"
	head=$(cg rev-parse FETCH_HEAD)
	base=$(cg merge-base "$head" "$UPSTREAM_MAIN")
	# Commits of the PR whose patch is not on the branch yet ("+" lines of git cherry). Merge
	# commits (main merged into the PR) are left out; their content is main's, not the PR's.
	picks=$(wt cherry HEAD "$head" "$base" | sed -n 's/^+ //p' |
		while read -r c; do [ "$(cg rev-list --parents -n 1 "$c" | wc -w)" -le 2 ] && echo "$c"; done)
	if [ -z "$picks" ]; then
		log "#$pr dropped: every commit is already on the branch"
		DROPPED+=("$pr")
		continue
	fi
	log "#$pr (open) $title: $(wc -w <<<"$picks") commit(s)"
	# shellcheck disable=SC2086 # one SHA per word
	wt cherry-pick -x --allow-empty $picks >/dev/null ||
		die "cherry-pick of #$pr conflicts on $TAG; resolve it upstream (rebase the PR) and re-run"
	INCLUDED+=("$pr")
done

NEW_TIP=$(wt rev-parse HEAD)
NEW_TREE=$(wt rev-parse "HEAD^{tree}")
TS=$(TZ=UTC git -C "$WT" log -1 --format=%cd --date=format-local:%Y%m%d%H%M%S HEAD)
SHORT=${NEW_TIP:0:12}
PSEUDO="v0.0.0-$TS-$SHORT"

echo "tag:       $TAG"
echo "branch:    $BRANCH"
echo "included:  ${INCLUDED[*]:-none}"
echo "dropped:   ${DROPPED[*]:-none}"
echo "new tip:   $NEW_TIP (tree $NEW_TREE)"
echo "pin:       $PSEUDO"
if [ -n "$OLD_TIP" ]; then
	OLD_TREE=$(cg rev-parse "$OLD_TIP^{tree}")
	if [ "$OLD_TREE" = "$NEW_TREE" ]; then
		echo "remote:    $PUSH_REMOTE/$BRANCH at ${OLD_TIP:0:12} has the SAME tree"
	else
		echo "remote:    $PUSH_REMOTE/$BRANCH at ${OLD_TIP:0:12} has a DIFFERENT tree:"
		cg diff --stat "$OLD_TIP" "$NEW_TIP" | sed 's/^/           /'
	fi
else
	echo "remote:    $PUSH_REMOTE/$BRANCH does not exist yet"
fi

# Rewrites the pin comment block and the replace lines under the given root (a DBDOT checkout or
# a scratch copy of its pinned files).
repin() {
	local root=$1 f
	local prlist="" p
	for p in "${INCLUDED[@]}"; do prlist="$prlist #$p"; done
	prlist=${prlist# }
	while IFS= read -r f; do
		awk -v branch="$BRANCH" -v short="$SHORT" -v tag="$TAG" -v prs="${prlist:-none}" -v pseudo="$PSEUDO" '
			/# TEST BUILD ONLY \(dylanmyers\/unix-testing\): host metrics.*Bindplane contrib fork$/ {
				ind = $0; sub(/#.*/, "", ind)
				print
				print ind "# branch " branch " at " short ": the OTel " tag " tag plus Dylan'"'"'s upstream PRs"
				print ind "# not in that tag: " prs ". The in-repo hostmetricsshim package covers the remaining gaps."
				print ind "# https://github.com/observIQ/opentelemetry-collector-contrib/tree/" branch
				skip = 1; next
			}
			skip && /^[[:space:]]*#/ { next }
			{ skip = 0 }
			/receiver\/(hostmetricsreceiver|filestatsreceiver) => github.com\/observiq\/opentelemetry-collector-contrib\// {
				sub(/ v0\.0\.0-[0-9]+-[0-9a-f]+$/, " " pseudo)
			}
			{ print }
		' "$root/$f" >"$root/$f.recut" && mv "$root/$f.recut" "$root/$f"
	done < <(cd "$root" && grep -rlE 'receiver/(hostmetricsreceiver|filestatsreceiver) => github.com/observiq/' manifests pkg/hostmetricsshim/go.mod)
}

if [ "$APPLY" = 0 ]; then
	SCRATCH="$WORK/dbdot"
	mkdir -p "$SCRATCH"
	(cd "$DBDOT_DIR" && grep -rlE 'receiver/(hostmetricsreceiver|filestatsreceiver) => github.com/observiq/' manifests pkg/hostmetricsshim/go.mod) |
		while IFS= read -r f; do mkdir -p "$SCRATCH/$(dirname "$f")" "$WORK/orig/$(dirname "$f")"; cp "$DBDOT_DIR/$f" "$SCRATCH/$f"; cp "$DBDOT_DIR/$f" "$WORK/orig/$f"; done
	repin "$SCRATCH"
	echo "dry run: DBDOT pin diff (not written; go.sum is updated by go mod tidy under --apply):"
	(cd "$WORK" && diff -ru orig dbdot) || true
	exit 0
fi

if [ -n "$OLD_TIP" ] && [ "$(cg rev-parse "$OLD_TIP^{tree}")" = "$NEW_TREE" ]; then
	die "the re-cut has the same tree as $PUSH_REMOTE/$BRANCH; nothing to push"
fi
log "pushing $BRANCH to $PUSH_REMOTE"
cg push --force-with-lease="refs/heads/$BRANCH:${OLD_TIP}" "$PUSH_REMOTE" "$NEW_TIP:refs/heads/$BRANCH"
repin "$DBDOT_DIR"
log "go mod tidy in pkg/hostmetricsshim"
(cd "$DBDOT_DIR/pkg/hostmetricsshim" && go mod tidy)
echo "applied: review and commit the DBDOT changes (git -C $DBDOT_DIR diff)"
