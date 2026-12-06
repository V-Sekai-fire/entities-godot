#!/usr/bin/env bash
# Merges the pinned branches of an assembly list onto HEAD, in order, with a fixed identity and date,
# so the same list gives the same commit. A conflict stops with the conflicting files and no merge.
# Usage: ./assemble.sh [assembly.txt]
set -euo pipefail
list=${1:-assembly.txt}
export GIT_AUTHOR_NAME=assembly GIT_AUTHOR_EMAIL=assembly@invalid
export GIT_COMMITTER_NAME=assembly GIT_COMMITTER_EMAIL=assembly@invalid
export GIT_AUTHOR_DATE=2000-01-01T00:00:00Z GIT_COMMITTER_DATE=2000-01-01T00:00:00Z
grep -v -e '^#' -e '^$' "$list" | while read -r branch commit; do
	git fetch -q origin "$commit"
	if ! git merge -q --no-edit -m "Merge $branch ($commit)" "$commit" > /dev/null; then
		echo "error: $branch ($commit) conflicts in: $(git diff --name-only --diff-filter=U | paste -sd ' ')" >&2
		git merge --abort
		exit 1
	fi
	echo "merged $branch $commit"
done
echo "assembled tree: $(git rev-parse 'HEAD^{tree}')"
