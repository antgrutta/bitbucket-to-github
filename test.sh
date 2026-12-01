#!/usr/bin/env bash
# Tests for mirror.sh. They use local bare repos and git URL rewrites, so they
# need no network and no accounts. Run: ./test.sh
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/mirror-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# Keep every side effect inside $TMP: git config, temp files, and a copy of the
# script, so a real .env or logs/ next to the original is never read or written.
export TMPDIR="$TMP"
export HOME="$TMP/home"
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
mkdir -p "$HOME" "$TMP/bin" "$TMP/shim"
cp "$ROOT/mirror.sh" "$TMP/bin/mirror.sh"
MIRROR="$TMP/bin/mirror.sh"

# A gh that always fails, so no test can reach GitHub.
printf '#!/bin/sh\nexit 1\n' >"$TMP/shim/gh"
# A git-lfs that only records how it was called.
export LFS_LOG="$TMP/lfs.log"
printf '#!/bin/sh\necho "$@" >>"$LFS_LOG"\n' >"$TMP/shim/git-lfs"
chmod +x "$TMP/shim/gh" "$TMP/shim/git-lfs"
export PATH="$TMP/shim:$PATH"

unset AUTH BITBUCKET_USERNAME BITBUCKET_TOKEN GITHUB_TOKEN MIRROR_SSH_KEY \
  MIRROR_LFS GITHUB_VISIBILITY MIRROR_DIR
export BITBUCKET_WORKSPACE=acme GITHUB_ORG=acme CREATE_GITHUB_REPOS=0

OUT=
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mirror() {
  local rc=0
  OUT=$("$BASH" "$MIRROR" "$@" 2>&1 </dev/null) || rc=$?
  return $rc
}

expect_exit() {
  local want="$1" rc=0
  shift
  mirror "$@" || rc=$?
  [[ $rc -eq $want ]] || { echo "$OUT" >&2; fail "mirror.sh $* exited $rc, wanted $want"; }
}

assert_out() {
  [[ "$OUT" == *"$1"* ]] || { echo "$OUT" >&2; fail "output is missing: $1"; }
}

refute_out() {
  [[ "$OUT" != *"$1"* ]] || { echo "$OUT" >&2; fail "output has unexpected: $1"; }
}

has_ref() { git --git-dir="$1" show-ref --verify --quiet "$2"; }
assert_ref() { has_ref "$1" "$2" || fail "$1 is missing $2"; }
refute_ref() { ! has_ref "$1" "$2" || fail "$1 still has $2"; }
assert_same() {
  [[ "$(git --git-dir="$1" rev-parse "$3")" == "$(git --git-dir="$2" rev-parse "$3")" ]] ||
    fail "$3 differs between $1 and $2"
}

# seed_source BARE: main, develop (one commit behind main), and tag v1.
seed_source() {
  local bare="$1" work
  work=$(mktemp -d "$TMP/work.XXXXXX")
  git init -q -b main "$work"
  echo alpha >"$work/README"
  git -C "$work" add README
  git -C "$work" commit -qm alpha
  git -C "$work" tag v1
  git -C "$work" branch develop
  echo beta >>"$work/README"
  git -C "$work" commit -qam beta
  mkdir -p "$(dirname "$bare")"
  git clone -q --bare "$work" "$bare"
}

# seed_stale_dest BARE FROM: a copy of FROM with a diverged main, a stale
# branch that HEAD points at, and a destination-only tag.
seed_stale_dest() {
  local bare="$1" from="$2" work
  work=$(mktemp -d "$TMP/work.XXXXXX")
  git clone -q "$from" "$work" 2>/dev/null
  echo diverge >"$work/README"
  git -C "$work" commit -qam diverge
  git -C "$work" checkout -q -b stale
  echo stale >"$work/STALE"
  git -C "$work" add STALE
  git -C "$work" commit -qm stale
  git -C "$work" tag dest-only
  mkdir -p "$(dirname "$bare")"
  git clone -q --bare "$work" "$bare"
}

# use_remotes https-up|https-down: map the Bitbucket and GitHub URLs onto local
# directories. In https-down the HTTPS URLs point nowhere, so ssh must be used.
use_remotes() {
  local https_root="$TMP/remotes"
  [[ "$1" == "https-down" ]] && https_root=/nonexistent
  cat >"$HOME/.gitconfig" <<EOF
[url "$TMP/remotes/bitbucket/"]
	insteadOf = git@bitbucket.org:
[url "$TMP/remotes/github/"]
	insteadOf = git@github.com:
[url "$https_root/bitbucket/"]
	insteadOf = https://bitbucket.org/
[url "$https_root/github/"]
	insteadOf = https://github.com/
EOF
}

reset_world() {
  rm -rf "$TMP/remotes" "$TMP/bitbucket" "$TMP/github" "$TMP/cache" "$HOME/.gitconfig"
}

test_round_trip_between_local_repos() {
  reset_world
  local bb="$TMP/bitbucket/widget.git" gh="$TMP/github/widget.git" list="$TMP/list.txt" work
  seed_source "$bb"
  seed_stale_dest "$gh" "$bb"
  echo "$bb $gh" >"$list"

  expect_exit 0 to-github --yes --repos "$list" --mirror-dir "$TMP/cache"
  assert_out "will be deleted"
  assert_out "stale"
  assert_out "dest-only"
  assert_out "develop"
  assert_same "$bb" "$gh" refs/heads/main
  assert_ref "$gh" refs/heads/develop
  assert_ref "$gh" refs/tags/v1
  refute_ref "$gh" refs/heads/stale
  refute_ref "$gh" refs/tags/dest-only
  [[ "$(git --git-dir="$gh" symbolic-ref HEAD)" == refs/heads/main ]] || fail "destination HEAD is not main"
  [[ ! -e "$TMP/cache/.lock" ]] || fail "lock was not released"

  # The GitHub side moves on and Bitbucket gets a branch of its own.
  work=$(mktemp -d "$TMP/work.XXXXXX")
  git clone -q "$gh" "$work" 2>/dev/null
  echo from-github >>"$work/README"
  git -C "$work" commit -qam from-github
  git -C "$work" push -q origin main
  git -C "$work" checkout -q -b gh-only
  git -C "$work" push -q origin gh-only
  git --git-dir="$bb" branch bb-only main

  expect_exit 0 to-bitbucket --yes --repos "$list" --mirror-dir "$TMP/cache"
  assert_same "$bb" "$gh" refs/heads/main
  assert_ref "$bb" refs/heads/gh-only
  assert_ref "$bb" refs/heads/develop
  assert_ref "$bb" refs/tags/v1
  refute_ref "$bb" refs/heads/bb-only

  expect_exit 0 to-bitbucket --yes --repos "$list" --mirror-dir "$TMP/cache"
  echo "ok   round trip between local repos"
}

# slug_world HTTPS_STATE: widget exists on both sides, GitHub side is empty.
slug_world() {
  reset_world
  seed_source "$TMP/remotes/bitbucket/acme/widget.git"
  git init -q --bare -b main "$TMP/remotes/github/acme/widget.git"
  use_remotes "$1"
  echo widget >"$TMP/slugs.txt"
}

mirrored_to_github() {
  assert_same "$TMP/remotes/bitbucket/acme/widget.git" "$TMP/remotes/github/acme/widget.git" refs/heads/main
  assert_ref "$TMP/remotes/github/acme/widget.git" refs/tags/v1
}

test_url_resolution() {
  local args=(to-github --yes --repos "$TMP/slugs.txt" --mirror-dir "$TMP/cache")

  slug_world https-up
  BITBUCKET_USERNAME=u BITBUCKET_TOKEN=t GITHUB_TOKEN=t expect_exit 0 "${args[@]}"
  assert_out "source:      https://bitbucket.org/acme/widget.git"
  assert_out "destination: https://github.com/acme/widget.git"
  mirrored_to_github
  ! compgen -G "$TMP/mirror-askpass.*" >/dev/null || fail "askpass temp file was left behind"

  slug_world https-up
  expect_exit 0 "${args[@]}"
  assert_out "source:      git@bitbucket.org:acme/widget.git"
  assert_out "destination: https://github.com/acme/widget.git"
  mirrored_to_github

  slug_world https-down
  BITBUCKET_USERNAME=u BITBUCKET_TOKEN=t expect_exit 0 "${args[@]}"
  assert_out "source:      git@bitbucket.org:acme/widget.git"
  assert_out "destination: git@github.com:acme/widget.git"
  mirrored_to_github

  slug_world https-up
  BITBUCKET_USERNAME=u BITBUCKET_TOKEN=t AUTH=ssh expect_exit 0 "${args[@]}"
  assert_out "source:      git@bitbucket.org:acme/widget.git"
  assert_out "destination: git@github.com:acme/widget.git"

  slug_world https-down
  rm -rf "$TMP/remotes"
  expect_exit 2 "${args[@]}"
  assert_out "ERROR"
  echo "ok   https first, ssh fallback"
}

test_repo_list_and_dry_run() {
  local list="$TMP/list.txt"
  printf '# comment\n\npayments-api\r\nlegacy-billing billing\n   \n' >"$list"

  expect_exit 0 to-github --dry-run --repos "$list"
  assert_out "source:      https://bitbucket.org/acme/payments-api.git"
  assert_out "destination: https://github.com/acme/payments-api.git"
  assert_out "source:      https://bitbucket.org/acme/legacy-billing.git"
  assert_out "destination: https://github.com/acme/billing.git"
  assert_out "2 repos listed"

  expect_exit 0 to-github --dry-run --only billing --repos "$list"
  assert_out "1 repos listed"
  refute_out "payments-api"

  expect_exit 0 to-bitbucket --dry-run --only legacy-billing --repos "$list"
  assert_out "source:      https://github.com/acme/billing.git"
  assert_out "destination: https://bitbucket.org/acme/legacy-billing.git"

  AUTH=ssh expect_exit 0 to-github --dry-run --repos "$list"
  assert_out "source:      git@bitbucket.org:acme/payments-api.git"

  echo "git@bitbucket.org:acme/x.git git@github.com:acme/y.git" >"$list"
  expect_exit 0 to-github --dry-run --repos "$list"
  assert_out "source:      git@bitbucket.org:acme/x.git"
  assert_out "destination: git@github.com:acme/y.git"
  echo "ok   repo list and dry run"
}

test_guards() {
  local list="$TMP/list.txt"
  echo widget >"$list"

  expect_exit 1
  assert_out "direction required"
  expect_exit 0 --help
  assert_out "Usage"
  AUTH=bogus expect_exit 1 to-github --dry-run --repos "$list"
  assert_out "AUTH must be"
  expect_exit 1 to-github --repos "$list" --mirror-dir "$TMP/cache"
  assert_out "refusing to mirror without --yes"
  expect_exit 1 to-github --dry-run --repos "$TMP/missing.txt"
  assert_out "not found"
  expect_exit 1 to-github --dry-run --only nope --repos "$list"
  assert_out "no repo matched --only nope"
  refute_out "nopenope"
  : >"$TMP/empty.txt"
  expect_exit 1 to-github --dry-run --repos "$TMP/empty.txt"
  assert_out "no repos listed"

  echo "a b c" >"$list"
  expect_exit 1 to-github --dry-run --repos "$list"
  assert_out "expected"
  echo "../nope" >"$list"
  expect_exit 1 to-github --dry-run --repos "$list"
  assert_out "invalid"
  echo "https://user:secret@bitbucket.org/acme/x.git https://github.com/acme/x.git" >"$list"
  expect_exit 1 to-github --dry-run --repos "$list"
  assert_out "embeds a password"
  echo "ok   guards"
}

test_lock() {
  reset_world
  local bb="$TMP/bitbucket/widget.git" gh="$TMP/github/widget.git" list="$TMP/list.txt" dead
  seed_source "$bb"
  git init -q --bare -b main "$gh"
  echo "$bb $gh" >"$list"

  mkdir -p "$TMP/cache/.lock"
  echo $$ >"$TMP/cache/.lock/pid"
  expect_exit 1 to-github --yes --repos "$list" --mirror-dir "$TMP/cache"
  assert_out "another mirror is running"

  : &
  dead=$!
  wait "$dead"
  echo "$dead" >"$TMP/cache/.lock/pid"
  expect_exit 0 to-github --yes --repos "$list" --mirror-dir "$TMP/cache"
  assert_out "stale lock"
  assert_same "$bb" "$gh" refs/heads/main
  echo "ok   lock"
}

test_lfs() {
  local bb="$TMP/bitbucket/widget.git" gh="$TMP/github/widget.git" list="$TMP/list.txt" work
  reset_world
  seed_source "$bb"
  git init -q --bare -b main "$gh"
  echo "$bb $gh" >"$list"
  local args=(to-github --yes --repos "$list" --mirror-dir "$TMP/cache")

  : >"$LFS_LOG"
  expect_exit 0 "${args[@]}"
  [[ ! -s "$LFS_LOG" ]] || fail "git-lfs ran for a repo that does not use LFS"

  MIRROR_LFS=always expect_exit 0 "${args[@]}"
  grep -q 'fetch --all source' "$LFS_LOG" || fail "MIRROR_LFS=always did not fetch LFS objects"
  grep -q 'push --all dest' "$LFS_LOG" || fail "MIRROR_LFS=always did not push LFS objects"

  work=$(mktemp -d "$TMP/work.XXXXXX")
  git clone -q "$bb" "$work" 2>/dev/null
  echo '*.bin filter=lfs diff=lfs merge=lfs -text' >"$work/.gitattributes"
  git -C "$work" add .gitattributes
  git -C "$work" commit -qm lfs
  git -C "$work" push -q origin main

  : >"$LFS_LOG"
  expect_exit 0 "${args[@]}"
  grep -q 'push --all dest' "$LFS_LOG" || fail "auto mode did not detect filter=lfs"

  : >"$LFS_LOG"
  MIRROR_LFS=never expect_exit 0 "${args[@]}"
  [[ ! -s "$LFS_LOG" ]] || fail "MIRROR_LFS=never still ran git-lfs"
  echo "ok   git lfs"
}

test_round_trip_between_local_repos
test_lfs
test_url_resolution
test_repo_list_and_dry_run
test_guards
test_lock
echo "all tests passed"
