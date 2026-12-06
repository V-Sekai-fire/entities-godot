#!/usr/bin/env bash
# Assembles the engine from an assembly list: checks out its base commit, merges the pinned branches in
# order, then lays this branch's flake files over the result. The fixed identity and date make the same
# list give the same commit. A conflict stops with the conflicting files and no merge.
# The branch's own files (its workflows, for one) take no part in the merges.
# Usage: ./assemble.sh [assembly.txt]
set -euo pipefail
list=${1:-assembly.txt}
export GIT_AUTHOR_NAME=assembly GIT_AUTHOR_EMAIL=assembly@invalid
export GIT_COMMITTER_NAME=assembly GIT_COMMITTER_EMAIL=assembly@invalid
export GIT_AUTHOR_DATE=2000-01-01T00:00:00Z GIT_COMMITTER_DATE=2000-01-01T00:00:00Z
branch_head=$(git rev-parse HEAD)
grep -v -e '^#' -e '^$' "$list" > "${TMPDIR:-/tmp}/assembly.$$"
while read -r rule name commit; do
	git fetch -q origin "$commit"
	case "$rule" in
		base)
			git checkout -q --detach "$commit"
			echo "base $name $commit"
			;;
		merge)
			if ! git merge -q --no-edit -m "Merge $name ($commit)" "$commit" > /dev/null; then
				echo "error: $name ($commit) conflicts in: $(git diff --name-only --diff-filter=U | paste -sd ' ')" >&2
				git merge --abort
				exit 1
			fi
			echo "merged $name $commit"
			;;
		*)
			echo "error: unknown rule '$rule' in $list" >&2
			exit 1
			;;
	esac
done < "${TMPDIR:-/tmp}/assembly.$$"
git checkout -q "$branch_head" -- flake.nix flake.lock
git commit -q -m "Add the flake files of $branch_head"
echo "assembled tree: $(git rev-parse 'HEAD^{tree}')"
