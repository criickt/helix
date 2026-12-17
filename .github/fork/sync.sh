#!/usr/bin/env bash
# Keeps this fork as: upstream master + two commits.
#
#   HEAD~1  the fork's infrastructure (flake output, Home Manager module, these workflows)
#   HEAD    the source change the fork exists for
#
# The infrastructure commit also removes upstream's workflows. With them gone the workflow
# files of this branch never change when upstream moves, which is what lets the
# repository's own `GITHUB_TOKEN` push the rebased history: that token may not create or
# change workflow files.
#
#   sync.sh prepare [<upstream>]     rebase onto upstream (its branch, or that commit of
#                                    it), as far as that goes without help
#   sync.sh pick <commit>            apply one of the two commits to the working tree
#   sync.sh commit <commit>          commit the working tree with that commit's message and author
#   sync.sh check <old> <upstream> [<new>]
#                                    refuse a result that is not the two commits on top of
#                                    upstream, or that touches what only a person may change
#   sync.sh gate                     build and test, as upstream's CI does
set -euo pipefail

UPSTREAM_URL=${UPSTREAM_URL:-https://github.com/helix-editor/helix.git}
UPSTREAM_BRANCH=${UPSTREAM_BRANCH:-master}

# Paths of `.github` that belong to the fork. Everything else in `.github` is upstream's.
FORK_PATHS=(.github/workflows .github/fork)

die() {
  echo "sync: $*" >&2
  exit 1
}

output() {
  echo "$1=$2"
  if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    echo "$1=$2" >>"$GITHUB_OUTPUT"
  fi
}

# The two commits of the fork on top of `$1`, oldest first.
fork_commits() {
  local base=$1 tip=$2 commits
  mapfile -t commits < <(git rev-list --reverse "$base..$tip")
  [[ ${#commits[@]} -eq 2 ]] ||
    die "expected 2 commits on top of upstream, found ${#commits[@]} (between $base and $tip)"
  [[ -z $(git rev-list --merges "$base..$tip") ]] || die "merge commits on top of upstream"
  echo "${commits[@]}"
}

unmerged() {
  git diff --name-only --diff-filter=U
}

# Applies `$1` to the index and the working tree without committing. The fork's own part
# of `.github` is taken from the commit as it is: upstream's workflows stay removed, no
# matter how upstream changed them in the meantime.
pick() {
  local commit=$1 path
  git diff --quiet HEAD -- || die "the working tree has changes"
  if ! git cherry-pick --no-commit "$commit" >/dev/null 2>&1; then
    # anything but a conflict is not something to carry on from
    [[ -n $(unmerged) ]] || die "could not apply $commit"
  fi
  for path in "${FORK_PATHS[@]}"; do
    git rm -rq --cached --ignore-unmatch -- "$path" || die "could not reset $path"
    rm -rf -- "$path"
    if git cat-file -e "$commit:$path" 2>/dev/null; then
      git checkout -q "$commit" -- "$path" || die "could not restore $path"
    fi
  done
  if [[ -n $(unmerged) ]]; then
    echo "sync: conflicts in:" >&2
    unmerged >&2
    return 1
  fi
}

commit() {
  local commit=$1
  [[ -z $(unmerged) ]] || die "unresolved conflicts: $(unmerged | tr '\n' ' ')"
  git add -A
  git -c core.hooksPath=/dev/null commit -q --no-verify -C "$commit" || die "could not commit"
  git cherry-pick --quit 2>/dev/null || true
}

prepare() {
  local old upstream base commits infra change
  old=$(git rev-parse HEAD)
  git fetch -q --no-tags "$UPSTREAM_URL" "$UPSTREAM_BRANCH"
  upstream=$(git rev-parse "${1:-FETCH_HEAD}^{commit}") || die "no upstream commit ${1:-}"
  git merge-base --is-ancestor "$upstream" FETCH_HEAD || die "$upstream is not on upstream's branch"
  base=$(git merge-base "$old" "$upstream")
  commits=$(fork_commits "$base" "$old") || exit 1
  read -r infra change <<<"$commits"

  output old "$old"
  output upstream "$upstream"
  output infra "$infra"
  output change "$change"

  if [[ $base == "$upstream" ]]; then
    echo "sync: already on top of upstream $upstream"
    output changed false
    output state clean
    return
  fi
  output changed true
  echo "sync: upstream moved $base -> $upstream ($(git rev-list --count "$base..$upstream") commits)"

  git checkout -q --detach "$upstream"
  if ! pick "$infra"; then
    git reset -q --hard "$upstream"
    output state conflict-infra
    return
  fi
  commit "$infra"

  if ! git -c core.hooksPath=/dev/null cherry-pick "$change" >/dev/null 2>&1; then
    echo "sync: conflicts in:" >&2
    unmerged >&2
    git cherry-pick --abort
    output state conflict-change
    return
  fi
  output state clean
}

check() {
  local old=$1 upstream=$2 new=${3:-HEAD} base path commits
  local -a old_commits new_commits upstream_owned=(.github)

  git merge-base --is-ancestor "$upstream" "$new" || die "$new is not on top of upstream $upstream"
  base=$(git merge-base "$old" "$upstream")
  commits=$(fork_commits "$base" "$old") || exit 1
  read -r -a old_commits <<<"$commits"
  commits=$(fork_commits "$upstream" "$new") || exit 1
  read -r -a new_commits <<<"$commits"

  # the same two commits: subject and author, in the same order
  [[ $(git log --no-walk=unsorted --format='%s|%an|%ae' "${old_commits[@]}") == \
  $(git log --no-walk=unsorted --format='%s|%an|%ae' "${new_commits[@]}") ]] ||
    die "the commits on top of upstream are not the same two as before"

  # the fork's part of `.github` is only ever changed by a person
  git diff --quiet "$old" "$new" -- "${FORK_PATHS[@]}" ||
    die "the fork's workflows changed: $(git diff --name-only "$old" "$new" -- "${FORK_PATHS[@]}" | tr '\n' ' ')"

  # and the rest of `.github` is upstream's, untouched
  for path in "${FORK_PATHS[@]}"; do
    upstream_owned+=(":(exclude)$path")
  done
  git diff --quiet "$upstream" "$new" -- "${upstream_owned[@]}" ||
    die "upstream's part of .github changed: $(git diff --name-only "$upstream" "$new" -- "${upstream_owned[@]}" | tr '\n' ' ')"

  echo "sync: $new is upstream $upstream plus the fork's two commits"
}

gate() {
  cargo fmt --all --check
  cargo clippy --workspace --all-targets -- -D warnings
  cargo test --workspace
  cargo integration-test
}

case ${1:-} in
prepare) prepare "${@:2}" ;;
gate) gate ;;
pick)
  [[ $# -eq 2 ]] || die "usage: sync.sh pick <commit>"
  pick "$2"
  ;;
commit)
  [[ $# -eq 2 ]] || die "usage: sync.sh commit <commit>"
  commit "$2"
  ;;
check)
  [[ $# -ge 3 ]] || die "usage: sync.sh check <old> <upstream> [<new>]"
  check "${@:2}"
  ;;
*) die "usage: sync.sh prepare [<upstream>] | pick <commit> | commit <commit> | check <old> <upstream> [<new>] | gate" ;;
esac
