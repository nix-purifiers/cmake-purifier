#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# The flake check `sparse-checkout`: the git shim of a build from the
# lockfile (pkgs/build-cmake-project/git-shim.sh) leaves the files that
# real git leaves, for clones that check out by themselves and for
# `git sparse-checkout` in cone mode.
#
#   bash sparse-checkout.sh <dir of git-shim.sh>
#
# The script makes a repository, and a copy of its files without .git in
# place of the store path of a locked checkout. Each case runs the same
# git commands with real git in one directory and with the shim in
# another, and compares the two trees, the output of
# `git sparse-checkout list`, and whether each command fails.
set -euo pipefail

lib=$(cd "$1" && pwd)
work=$PWD
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
export GIT_CONFIG_NOSYSTEM=1 HOME=$work

repo=$work/repo
git init -q -b main "$repo"
mkdir -p "$repo/a/b/c" "$repo/a/d" "$repo/e"
for file in top .hidden a/x a/b/y a/b/c/z a/d/w e/v; do
  echo "$file" > "$repo/$file"
done
ln -s a "$repo/link"
git -C "$repo" add -A
git -C "$repo" commit -q -m init
rev=$(git -C "$repo" rev-parse HEAD)
url=file://$repo

locked=$work/locked
cp -R "$repo" "$locked"
rm -rf "$locked/.git"
chmod -R a-w "$locked"
printf '%s\t%s\t%s\t%s\n' "$url" main "$rev" "$locked" > "$work/table.tsv"

shim() {
  CMAKE_PURIFIER_GIT_TABLE=$work/table.tsv CMAKE_PURIFIER_REAL_GIT=$(command -v git) \
    CMAKE_PURIFIER_PRUNE=$lib/prune-submodules.sh bash "$lib/git-shim.sh" "$@"
}

: > "$work/stdin"
failures=0
fail() {
  echo "sparse-checkout: $*" >&2
  failures=$((failures + 1))
}

# Runs `git <args>` with real git in $work/real and with the shim in
# $work/shim, each with $work/stdin as its input, and compares what each
# prints on stdout, whether each fails, and the trees after it.
step() {
  local real_out shim_out real_status=0 shim_status=0
  real_out=$(cd "$work/real" && git "$@" 2> /dev/null < "$work/stdin") || real_status=$?
  shim_out=$(cd "$work/shim" && shim "$@" 2> /dev/null < "$work/stdin") || shim_status=$?
  [ "$real_out" = "$shim_out" ] || fail "git $*: git printed '$real_out', the shim '$shim_out'"
  { [ "$real_status" -eq 0 ] && [ "$shim_status" -eq 0 ]; } || { [ "$real_status" -ne 0 ] && [ "$shim_status" -ne 0 ]; } ||
    fail "git $*: git exited with $real_status, the shim with $shim_status"
  diff -r --no-dereference --exclude=.git --exclude=.cmake-purifier-checkout "$work/real" "$work/shim" > "$work/diff" ||
    fail "git $*: the trees differ:$(printf '\n'; cat "$work/diff")"
}

# Starts a case: empty directories for both.
start() {
  rm -rf "$work/real" "$work/shim"
  mkdir "$work/real" "$work/shim"
}

# Runs `git -C <dir> <args>` for the checkout in <dir> of each.
in_checkout() {
  local name=$1
  shift
  step -C "$name" "$@"
}

# A clone of a branch that checks out by itself, the way TheRock's
# profiler-hub takes the schema files of rocprofiler-sdk.
start
step clone -q --depth 1 --filter=blob:none --sparse --branch main "$url" sparse
in_checkout sparse sparse-checkout list
in_checkout sparse sparse-checkout set a/b/c
in_checkout sparse sparse-checkout list
in_checkout sparse sparse-checkout set a/b a/b/c e/ a/d/
in_checkout sparse sparse-checkout list
in_checkout sparse sparse-checkout set ./a/b missing
in_checkout sparse sparse-checkout add a//b/c a/d
in_checkout sparse sparse-checkout list
in_checkout sparse sparse-checkout set
in_checkout sparse sparse-checkout list
in_checkout sparse sparse-checkout set /e
in_checkout sparse sparse-checkout set 'a*'
in_checkout sparse sparse-checkout set link
in_checkout sparse sparse-checkout set top
in_checkout sparse sparse-checkout set --skip-checks link e
in_checkout sparse sparse-checkout list
in_checkout sparse sparse-checkout reapply
in_checkout sparse sparse-checkout disable
in_checkout sparse sparse-checkout list
in_checkout sparse sparse-checkout add a
in_checkout sparse sparse-checkout init
in_checkout sparse sparse-checkout list
in_checkout sparse sparse-checkout disable
printf 'a/d\ne\n' > "$work/stdin"
in_checkout sparse sparse-checkout set --stdin
: > "$work/stdin"
in_checkout sparse sparse-checkout list
in_checkout sparse rev-parse HEAD

# A full clone without a branch, the only checkout of its URL in the table,
# made sparse by `init` and then by `set`.
start
step clone -q "$url"
in_checkout repo sparse-checkout init
in_checkout repo sparse-checkout list
in_checkout repo sparse-checkout set --cone e
in_checkout repo sparse-checkout list

# A clone that leaves the checkout to `git checkout`, as ExternalProject's
# clones do, made sparse before the checkout.
start
step clone -q --no-checkout --sparse "$url" later
in_checkout later sparse-checkout set a/d
in_checkout later checkout -q main --
in_checkout later sparse-checkout list
in_checkout later sparse-checkout add e
in_checkout later sparse-checkout disable

# Non-cone patterns fail with a message that names them.
start
step clone -q --sparse "$url" patterns
if (cd "$work/shim/patterns" && shim sparse-checkout set --no-cone '/*.h' 2> "$work/no-cone.log"); then
  fail "the shim accepted --no-cone"
fi
grep -q -- '--no-cone is not supported' "$work/no-cone.log" || fail "the message of --no-cone: $(cat "$work/no-cone.log")"

[ "$failures" -eq 0 ] || exit 1
echo "sparse-checkout: passed"
