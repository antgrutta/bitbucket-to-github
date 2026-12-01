#!/usr/bin/env bash
# Mirror Bitbucket Cloud git repos to GitHub, or mirror GitHub back to Bitbucket.
#
#   ./mirror.sh to-github     --yes [--dry-run] [--repos FILE] [--only SLUG]
#   ./mirror.sh to-bitbucket  --yes [--dry-run] [--repos FILE] [--only SLUG]
#   ./mirror.sh self-test
#
# to-github (alias: up) copies Bitbucket onto GitHub.
# to-bitbucket (alias: down) copies GitHub back onto Bitbucket.
#
# The destination is forced to match the source. Branches and tags that exist
# only on the destination are deleted. Run one direction at a time. While
# people still commit to Bitbucket, run to-github. After writers move to
# GitHub, run to-bitbucket.
#
# Pull requests, issues, wikis, pipelines, and permissions are not copied.
# Git LFS objects are copied when a branch tip declares filter=lfs, or when
# MIRROR_LFS=always.
#
# Copy .env.example to .env and repos.txt.example to repos.txt.
# Slug entries use HTTPS by default and fall back to SSH. See AUTH in .env.example.

set -euo pipefail
umask 077
export LC_ALL=C
export GIT_TERMINAL_PROMPT=0
export GIT_LFS_SKIP_SMUDGE=1

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

DIRECTION=
DRY_RUN=0
ASSUME_YES=0
REPOS_FILE=
ONLY=
MIRROR_DIR_FLAG=
LOG_FILE=
ASKPASS=
LOCK_HELD=0
LOCK_DIR=
MIRROR_DIR=

BB_REPOS=()
GH_REPOS=()
DIRECT=()

usage() {
  cat <<'EOF'
Usage:
  mirror.sh to-github     --yes [options]
  mirror.sh to-bitbucket  --yes [options]
  mirror.sh self-test

Directions:
  to-github, up         Bitbucket -> GitHub
  to-bitbucket, down    GitHub -> Bitbucket

Options:
  --yes                 Do the mirror. Without this, a terminal must confirm
                        by typing "mirror". Non-interactive runs must pass --yes.
  --dry-run             Print the repo list and stop before any git write.
  --repos FILE          Repo list. Default: repos.txt next to this script.
  --only SLUG           Mirror one slug or GitHub name from the list.
  --mirror-dir DIR      Bare cache directory. Default: ./mirrors or $MIRROR_DIR.
  -h, --help            Show this help.

Setup:
  cp .env.example .env
  cp repos.txt.example repos.txt
  chmod 600 .env

Slug lines use BITBUCKET_WORKSPACE and GITHUB_ORG from the environment or .env.
Two-field URL lines name the remotes themselves and must not contain passwords.

Auth:
  AUTH=https (default) tries https://bitbucket.org and https://github.com
  first, then falls back to git@bitbucket.org and git@github.com over ssh
  when https cannot reach the repo.
  AUTH=ssh uses ssh only.
  HTTPS uses BITBUCKET_USERNAME plus BITBUCKET_TOKEN when set, and GITHUB_TOKEN
  when set. Otherwise git uses its own credential helper. Tokens stay in the
  askpass environment. They are not written into the bare repo config.

The destination host must allow non-fast-forward updates and branch deletion
for every mirrored ref. GitHub branch protection and Bitbucket branch
permissions will reject the push until they allow it.

Git LFS:
  MIRROR_LFS=auto|always|never   (default auto)

Exit status:
  0  every repo mirrored
  1  usage or configuration error
  2  one or more repos failed
EOF
}

timestamp() {
  date '+%Y-%m-%dT%H:%M:%S'
}

log() {
  local line
  line="$(timestamp) $*"
  if [[ -n "$LOG_FILE" ]]; then
    printf '%s\n' "$line" | tee -a "$LOG_FILE" >&2
  else
    printf '%s\n' "$line" >&2
  fi
}

die() {
  log "ERROR: $*"
  exit 1
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

git_at_least() {
  local need="$1" have oldest
  have=$(git version | awk '{print $3}')
  oldest=$(printf '%s\n%s\n' "$need" "$have" | sort -t. -k1,1n -k2,2n -k3,3n | head -n 1)
  [[ "$oldest" == "$need" ]]
}

valid_slug() {
  local s="$1"
  [[ "$s" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$ ]] || return 1
  [[ "$s" == *..* ]] && return 1
  return 0
}

valid_branch() {
  local s="$1"
  [[ "$s" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || return 1
  [[ "$s" == *..* ]] && return 1
  return 0
}

is_direct_remote() {
  case "$1" in
    /* | git@* | ssh://* | https://* | http://*) return 0 ;;
    *) return 1 ;;
  esac
}

reject_embedded_credentials() {
  local url="$1"
  case "$url" in
    *"://"*":"*"@"*)
      die "URL embeds a password. Put tokens in .env instead: $url"
      ;;
  esac
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

cleanup() {
  # Command substitutions and pipelines are subshells. An EXIT trap is
  # inherited, and letting it run there would delete the lock mid-mirror.
  [[ "${BASH_SUBSHELL:-0}" -eq 0 ]] || return 0
  if [[ -n "$ASKPASS" && -f "$ASKPASS" ]]; then
    rm -f "$ASKPASS"
  fi
  if [[ "$LOCK_HELD" -eq 1 && -n "$LOCK_DIR" ]]; then
    rm -rf "$LOCK_DIR"
  fi
}
trap cleanup EXIT

ensure_askpass() {
  if [[ -n "$ASKPASS" && -x "$ASKPASS" ]]; then
    return 0
  fi
  ASKPASS=$(mktemp "${TMPDIR:-/tmp}/mirror-askpass.XXXXXX")
  cat >"$ASKPASS" <<'EOF'
#!/bin/sh
case "$1" in
  Username*) printf '%s\n' "${GIT_ASKUSER-}" ;;
  *) printf '%s\n' "${GIT_ASKPASS_SECRET-}" ;;
esac
EOF
  chmod 700 "$ASKPASS"
}

run_git() {
  local auth_url="$1"
  shift
  case "$auth_url" in
    https://github.com/* | http://github.com/*)
      if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        ensure_askpass
        GIT_ASKUSER=x-access-token \
          GIT_ASKPASS_SECRET="$GITHUB_TOKEN" \
          GIT_ASKPASS="$ASKPASS" \
          git -c credential.helper= "$@"
        return
      fi
      ;;
    https://bitbucket.org/* | http://bitbucket.org/*)
      if [[ -z "${BITBUCKET_USERNAME:-}" || -z "${BITBUCKET_TOKEN:-}" ]]; then
        die "HTTPS Bitbucket requires BITBUCKET_USERNAME and BITBUCKET_TOKEN"
      fi
      ensure_askpass
      GIT_ASKUSER="$BITBUCKET_USERNAME" \
        GIT_ASKPASS_SECRET="$BITBUCKET_TOKEN" \
        GIT_ASKPASS="$ASKPASS" \
        git -c credential.helper= "$@"
      return
      ;;
  esac
  git "$@"
}

acquire_lock() {
  local pid
  mkdir -p "$MIRROR_DIR"
  LOCK_DIR="${MIRROR_DIR%/}/.lock"
  [[ "$LOCK_DIR" == */.lock ]] || die "refusing unsafe lock path: $LOCK_DIR"
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    printf '%s\n' "$$" >"$LOCK_DIR/pid"
    LOCK_HELD=1
    return 0
  fi
  pid=
  if [[ -f "$LOCK_DIR/pid" ]]; then
    pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
  fi
  if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
    log "removing stale lock from pid $pid"
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR"
    printf '%s\n' "$$" >"$LOCK_DIR/pid"
    LOCK_HELD=1
    return 0
  fi
  die "another mirror is running (pid ${pid:-unknown}). If that process is gone, remove $LOCK_DIR"
}

cache_dir_for() {
  local key="$1" base sum
  if is_direct_remote "$key"; then
    base=$(basename "${key%.git}")
    sum=$(printf '%s' "$key" | cksum | awk '{print $1}')
    printf '%s/%s-%s.git' "$MIRROR_DIR" "$base" "$sum"
  else
    printf '%s/%s.git' "$MIRROR_DIR" "$key"
  fi
}

# slug_url HOST REPO SCHEME   (SCHEME is https or ssh)
slug_url() {
  local host="$1" repo="$2" scheme="$3"
  case "$host:$scheme" in
    bitbucket:https) printf 'https://bitbucket.org/%s/%s.git' "$BITBUCKET_WORKSPACE" "$repo" ;;
    bitbucket:ssh) printf 'git@bitbucket.org:%s/%s.git' "$BITBUCKET_WORKSPACE" "$repo" ;;
    github:https) printf 'https://github.com/%s/%s.git' "$GITHUB_ORG" "$repo" ;;
    github:ssh) printf 'git@github.com:%s/%s.git' "$GITHUB_ORG" "$repo" ;;
    *) die "unknown host or scheme: $host $scheme" ;;
  esac
}

# Prints the first URL for HOST/REPO that answers ls-remote. HTTPS is tried
# first. SSH is the fallback. Bitbucket HTTPS is skipped without credentials,
# because run_git would abort there.
resolve_slug_url() {
  local host="$1" repo="$2" url
  if [[ "$AUTH" == "https" ]]; then
    if [[ "$host" == "bitbucket" && ( -z "${BITBUCKET_USERNAME:-}" || -z "${BITBUCKET_TOKEN:-}" ) ]]; then
      log "  no Bitbucket HTTPS credentials, using ssh for $repo"
    else
      url=$(slug_url "$host" "$repo" https)
      if run_git "$url" ls-remote "$url" >/dev/null 2>&1; then
        printf '%s' "$url"
        return 0
      fi
      log "  https unreachable for $host:$repo, trying ssh"
    fi
  fi
  url=$(slug_url "$host" "$repo" ssh)
  if run_git "$url" ls-remote "$url" >/dev/null 2>&1; then
    printf '%s' "$url"
    return 0
  fi
  log "ERROR: neither https nor ssh can reach $host:$repo"
  return 1
}

github_nwo_from_url() {
  local url="$1" path
  case "$url" in
    git@github.com:*) path=${url#git@github.com:} ;;
    ssh://git@github.com/*) path=${url#ssh://git@github.com/} ;;
    https://github.com/*) path=${url#https://github.com/} ;;
    http://github.com/*) path=${url#http://github.com/} ;;
    *) return 1 ;;
  esac
  path=${path%.git}
  path=${path%/}
  [[ "$path" == */* && "$path" != */*/* ]] || return 1
  printf '%s' "$path"
}

bitbucket_repo_from_url() {
  local url="$1" path
  case "$url" in
    git@bitbucket.org:*) path=${url#git@bitbucket.org:} ;;
    ssh://git@bitbucket.org/*) path=${url#ssh://git@bitbucket.org/} ;;
    https://bitbucket.org/*) path=${url#https://bitbucket.org/} ;;
    http://bitbucket.org/*) path=${url#http://bitbucket.org/} ;;
    *) return 1 ;;
  esac
  path=${path%.git}
  path=${path%/}
  [[ "$path" == */* && "$path" != */*/* ]] || return 1
  printf '%s' "$path"
}

load_repo_file() {
  local line lineno=0 bb gh direct
  [[ -f "$REPOS_FILE" ]] || die "repo list not found: $REPOS_FILE (copy repos.txt.example to repos.txt)"
  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    line=$(trim "$line")
    [[ -z "$line" || "$line" == \#* ]] && continue
    # Split on whitespace without globbing.
    set -f
    # shellcheck disable=SC2086
    set -- $line
    set +f
    if [[ $# -lt 1 || $# -gt 2 ]]; then
      die "$REPOS_FILE:$lineno: expected 'bitbucket-slug [github-name]' or two URLs"
    fi
    bb=$1
    gh=${2:-}
    if is_direct_remote "$bb" || is_direct_remote "${gh:-}"; then
      [[ -n "$gh" ]] || die "$REPOS_FILE:$lineno: URL entries need both remotes"
      is_direct_remote "$bb" || die "$REPOS_FILE:$lineno: first field is not a remote URL"
      is_direct_remote "$gh" || die "$REPOS_FILE:$lineno: second field is not a remote URL"
      reject_embedded_credentials "$bb"
      reject_embedded_credentials "$gh"
      direct=1
    else
      valid_slug "$bb" || die "$REPOS_FILE:$lineno: invalid Bitbucket slug: $bb"
      if [[ -z "$gh" ]]; then
        gh=$bb
      fi
      valid_slug "$gh" || die "$REPOS_FILE:$lineno: invalid GitHub repo name: $gh"
      direct=0
    fi
    if [[ -n "$ONLY" && "$bb" != "$ONLY" && "$gh" != "$ONLY" ]]; then
      continue
    fi
    BB_REPOS[${#BB_REPOS[@]}]=$bb
    GH_REPOS[${#GH_REPOS[@]}]=$gh
    DIRECT[${#DIRECT[@]}]=$direct
  done <"$REPOS_FILE"
  if [[ ${#BB_REPOS[@]} -eq 0 ]]; then
    if [[ -n "$ONLY" ]]; then
      die "no repo matched --only $ONLY"
    fi
    die "no repos listed in $REPOS_FILE"
  fi
}

confirm_or_exit() {
  local answer
  if [[ "$DRY_RUN" -eq 1 || "$ASSUME_YES" -eq 1 ]]; then
    return 0
  fi
  if [[ ! -t 0 ]]; then
    die "refusing to mirror without --yes. Destination branches and tags that are not on the source are deleted."
  fi
  cat >&2 <<EOF
This forces the destination to match the source.
Branches and tags that exist only on the destination are deleted.

Direction: $DIRECTION
Repos:     ${#BB_REPOS[@]}
List:      $REPOS_FILE

Type 'mirror' to continue:
EOF
  IFS= read -r answer || die "aborted"
  [[ "$answer" == "mirror" ]] || die "aborted"
}

ensure_remote() {
  local cache="$1" name="$2" url="$3"
  shift 3
  if git -C "$cache" remote get-url "$name" >/dev/null 2>&1; then
    git -C "$cache" remote set-url "$name" "$url"
  else
    git -C "$cache" remote add "$name" "$url"
  fi
  git -C "$cache" config --unset-all "remote.${name}.fetch" >/dev/null 2>&1 || true
  local spec
  for spec in "$@"; do
    git -C "$cache" config --add "remote.${name}.fetch" "$spec"
  done
  git -C "$cache" config "remote.${name}.tagOpt" "--no-tags"
  git -C "$cache" config "remote.${name}.mirror" "false"
}

prepare_cache() {
  local cache="$1"
  local bare
  if [[ -d "$cache" ]]; then
    bare=$(git -C "$cache" rev-parse --is-bare-repository 2>/dev/null || printf 'false')
    [[ "$bare" == "true" ]] || die "cache exists and is not a bare repo: $cache"
  else
    mkdir -p "$MIRROR_DIR"
    git init --bare "$cache" >/dev/null
  fi
}

repo_uses_lfs() {
  local cache="$1" ref blob
  while IFS= read -r ref; do
    blob=$(git -C "$cache" rev-parse -q --verify "${ref}:.gitattributes" 2>/dev/null || true)
    if [[ -n "$blob" ]] && git -C "$cache" cat-file -p "$blob" | grep -q 'filter=lfs'; then
      return 0
    fi
  done < <(git -C "$cache" for-each-ref --format='%(refname)' refs/heads)
  return 1
}

default_branch_of() {
  local url="$1" line
  line=$(run_git "$url" ls-remote --symref "$url" HEAD 2>/dev/null | awk '/^ref:/ {print $2; exit}' || true)
  line=${line#refs/heads/}
  printf '%s' "$line"
}

ensure_github_repo() {
  local nwo="$1" bb_label="$2" flag
  require_cmd gh
  if GH_PROMPT_DISABLED=1 gh repo view "$nwo" --json name -q .name >/dev/null 2>&1; then
    log "  GitHub repo exists: $nwo"
    return 0
  fi
  case "$GITHUB_VISIBILITY" in
    private) flag=--private ;;
    public) flag=--public ;;
    internal) flag=--internal ;;
    *) die "GITHUB_VISIBILITY must be private, public, or internal" ;;
  esac
  log "  creating GitHub repo $nwo ($GITHUB_VISIBILITY)"
  GH_PROMPT_DISABLED=1 gh repo create "$nwo" "$flag" \
    --description "Git mirror of $bb_label" \
    >/dev/null
}

set_destination_default_branch() {
  local dst_url="$1" branch="$2" nwo path
  if [[ -z "$branch" ]]; then
    log "  WARNING: source has no default branch; destination HEAD left unchanged"
    return 0
  fi
  valid_branch "$branch" || {
    log "  WARNING: refusing to set unusual default branch name: $branch"
    return 0
  }
  case "$dst_url" in
    /*)
      if git --git-dir="$dst_url" symbolic-ref HEAD "refs/heads/$branch"; then
        log "  default branch set to $branch"
      else
        log "  WARNING: could not set default branch on $dst_url"
      fi
      ;;
    git@github.com:* | ssh://git@github.com/* | https://github.com/* | http://github.com/*)
      if ! command -v gh >/dev/null 2>&1 || ! GH_PROMPT_DISABLED=1 gh auth status >/dev/null 2>&1; then
        log "  WARNING: gh is not authenticated; GitHub default branch left unchanged (source default is $branch)"
        return 0
      fi
      nwo=$(github_nwo_from_url "$dst_url") || {
        log "  WARNING: could not parse GitHub repo from $dst_url"
        return 0
      }
      if GH_PROMPT_DISABLED=1 gh repo edit "$nwo" --default-branch "$branch" >/dev/null; then
        log "  GitHub default branch set to $branch"
      else
        log "  WARNING: could not set GitHub default branch to $branch"
      fi
      ;;
    git@bitbucket.org:* | ssh://git@bitbucket.org/* | https://bitbucket.org/* | http://bitbucket.org/*)
      if [[ -z "${BITBUCKET_USERNAME:-}" || -z "${BITBUCKET_TOKEN:-}" ]]; then
        log "  Bitbucket main branch left unchanged (source default is $branch). Set BITBUCKET_USERNAME and BITBUCKET_TOKEN to update it."
        return 0
      fi
      if ! command -v curl >/dev/null 2>&1; then
        log "  WARNING: curl is not installed; Bitbucket main branch left unchanged (source default is $branch)"
        return 0
      fi
      path=$(bitbucket_repo_from_url "$dst_url") || {
        log "  WARNING: could not parse Bitbucket repo from $dst_url"
        return 0
      }
      local netrc
      netrc=$(mktemp "${TMPDIR:-/tmp}/mirror-netrc.XXXXXX")
      chmod 600 "$netrc"
      cat >"$netrc" <<EOF
machine api.bitbucket.org
login ${BITBUCKET_USERNAME}
password ${BITBUCKET_TOKEN}
EOF
      if curl -sS -f -o /dev/null --netrc-file "$netrc" \
        -H 'content-type: application/json' \
        -X PUT \
        "https://api.bitbucket.org/2.0/repositories/${path}" \
        -d "{\"mainbranch\":{\"type\":\"branch\",\"name\":\"${branch}\"}}"; then
        log "  Bitbucket main branch set to $branch"
      else
        log "  WARNING: could not set Bitbucket main branch to $branch"
      fi
      rm -f "$netrc"
      ;;
    *)
      log "  default branch on this host is left unchanged (source default is $branch)"
      ;;
  esac
}

preview_names() {
  local cache="$1" kind="$2" which="$3"
  if [[ "$which" == "dest" ]]; then
    git -C "$cache" for-each-ref --format='%(refname:strip=3)' "refs/mirror-preview/${kind}" | sort
  else
    git -C "$cache" for-each-ref --format='%(refname:strip=2)' "refs/${kind}" | sort
  fi
}

log_ref_delta() {
  local cache="$1" kind="$2" label="$3" deleted added name
  deleted=$(comm -13 <(preview_names "$cache" "$kind" source) <(preview_names "$cache" "$kind" dest)) || true
  added=$(comm -23 <(preview_names "$cache" "$kind" source) <(preview_names "$cache" "$kind" dest)) || true
  if [[ -n "$deleted" ]]; then
    log "  destination ${label} not on source (will be deleted):"
    while IFS= read -r name; do
      [[ -n "$name" ]] && log "    - $name"
    done <<EOF
$deleted
EOF
  fi
  if [[ -n "$added" ]]; then
    log "  source ${label} missing on destination (will be added):"
    while IFS= read -r name; do
      [[ -n "$name" ]] && log "    + $name"
    done <<EOF
$added
EOF
  fi
}

delete_extra_refs() {
  local cache="$1" dst_url="$2" kind="$3" prefix="$4" name
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    log "  deleting destination ${kind} ${name}"
    run_git "$dst_url" -C "$cache" push dest ":${prefix}/${name}" || return 1
  done < <(comm -13 <(preview_names "$cache" "$kind" source) <(preview_names "$cache" "$kind" dest))
}

clear_preview() {
  local cache="$1" ref
  while IFS= read -r ref; do
    [[ -n "$ref" ]] || continue
    git -C "$cache" update-ref -d "$ref"
  done < <(git -C "$cache" for-each-ref --format='%(refname)' refs/mirror-preview)
}

sync_lfs() {
  local cache="$1" src_url="$2" dst_url="$3" mode
  mode=${MIRROR_LFS:-auto}
  case "$mode" in
    never) return 0 ;;
    always | auto) ;;
    *) die "MIRROR_LFS must be auto, always, or never" ;;
  esac
  if [[ "$mode" == "auto" ]] && ! repo_uses_lfs "$cache"; then
    return 0
  fi
  if ! command -v git-lfs >/dev/null 2>&1; then
    log "ERROR: this repo uses Git LFS (or MIRROR_LFS=always) and git-lfs is not installed"
    return 1
  fi
  log "  syncing Git LFS objects"
  run_git "$src_url" -C "$cache" lfs fetch --all source || {
    log "ERROR: git lfs fetch failed"
    return 1
  }
  run_git "$dst_url" -C "$cache" lfs push --all dest || {
    log "ERROR: git lfs push failed"
    return 1
  }
}

mirror_one() {
  local bb="$1" gh="$2" direct="$3"
  local src_url dst_url src_host src_repo dst_host dst_repo cache label bb_label nwo branch
  if [[ "$direct" == "1" ]]; then
    case "$DIRECTION" in
      to-github)
        src_url=$bb
        dst_url=$gh
        ;;
      to-bitbucket)
        src_url=$gh
        dst_url=$bb
        ;;
      *) die "unknown direction: $DIRECTION" ;;
    esac
    label=$(basename "${bb%.git}")
    bb_label=$bb
  else
    case "$DIRECTION" in
      to-github)
        src_host=bitbucket src_repo=$bb
        dst_host=github dst_repo=$gh
        ;;
      to-bitbucket)
        src_host=github src_repo=$gh
        dst_host=bitbucket dst_repo=$bb
        ;;
      *) die "unknown direction: $DIRECTION" ;;
    esac
    # Preview only. The real URLs are resolved after any repo creation.
    src_url=$(slug_url "$src_host" "$src_repo" "$AUTH")
    dst_url=$(slug_url "$dst_host" "$dst_repo" "$AUTH")
    label=$bb
    bb_label="https://bitbucket.org/${BITBUCKET_WORKSPACE}/${bb}"
  fi

  cache=$(cache_dir_for "$bb")
  log "mirror $label"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "  source:      $src_url"
    log "  destination: $dst_url"
    log "  dry-run: no fetch or push (https first, ssh fallback)"
    return 0
  fi

  if [[ "$DIRECTION" == "to-github" && "$CREATE_GITHUB_REPOS" == "1" ]]; then
    if nwo=$(github_nwo_from_url "$dst_url"); then
      ensure_github_repo "$nwo" "$bb_label" || return 1
    fi
  fi

  if [[ "$direct" == "0" ]]; then
    src_url=$(resolve_slug_url "$src_host" "$src_repo") || return 1
    dst_url=$(resolve_slug_url "$dst_host" "$dst_repo") || return 1
  fi
  log "  source:      $src_url"
  log "  destination: $dst_url"

  if [[ "$dst_url" == /* ]]; then
    local bare
    bare=$(git --git-dir="$dst_url" rev-parse --is-bare-repository 2>/dev/null || printf 'false')
    [[ "$bare" == "true" ]] || {
      log "ERROR: local destination must be a bare repo: $dst_url"
      return 1
    }
  fi

  if ! run_git "$dst_url" ls-remote --heads "$dst_url" >/dev/null; then
    log "ERROR: destination is not readable (missing repo or credentials): $dst_url"
    return 1
  fi

  prepare_cache "$cache" || return 1
  ensure_remote "$cache" source "$src_url" \
    '+refs/heads/*:refs/heads/*' \
    '+refs/tags/*:refs/tags/*' || return 1
  ensure_remote "$cache" dest "$dst_url" \
    '+refs/heads/*:refs/heads/*' \
    '+refs/tags/*:refs/tags/*' || return 1
  ensure_remote "$cache" destpeek "$dst_url" \
    '+refs/heads/*:refs/mirror-preview/heads/*' \
    '+refs/tags/*:refs/mirror-preview/tags/*' || return 1

  log "  fetching source"
  if ! run_git "$src_url" -C "$cache" fetch --prune source; then
    log "ERROR: fetch from source failed"
    return 1
  fi

  local preview_ok=0
  if run_git "$dst_url" -C "$cache" fetch --prune destpeek >/dev/null 2>&1; then
    preview_ok=1
    log_ref_delta "$cache" heads branches
    log_ref_delta "$cache" tags tags
  else
    log "  could not preview destination refs; push will prune from the fetched source"
  fi

  sync_lfs "$cache" "$src_url" "$dst_url" || return 1

  log "  pushing destination (non-fast-forward)"
  if ! run_git "$dst_url" -C "$cache" push dest \
    '+refs/heads/*:refs/heads/*' \
    '+refs/tags/*:refs/tags/*'; then
    log "ERROR: push to destination failed"
    clear_preview "$cache" || true
    return 1
  fi

  branch=$(default_branch_of "$src_url")
  if [[ -n "$branch" ]]; then
    local sha
    sha=$(git -C "$cache" rev-parse --verify "refs/heads/$branch" 2>/dev/null || true)
    if [[ -n "$sha" ]]; then
      log "  $branch is $sha"
    fi
  fi
  # Move the destination default before deleting branches. Bare repos and
  # GitHub both refuse to delete the branch HEAD still points at.
  set_destination_default_branch "$dst_url" "$branch"

  if [[ "$preview_ok" -eq 1 ]]; then
    delete_extra_refs "$cache" "$dst_url" heads refs/heads || {
      clear_preview "$cache" || true
      return 1
    }
    delete_extra_refs "$cache" "$dst_url" tags refs/tags || {
      clear_preview "$cache" || true
      return 1
    }
  elif ! run_git "$dst_url" -C "$cache" push --prune dest \
    '+refs/heads/*:refs/heads/*' \
    '+refs/tags/*:refs/tags/*'; then
    log "ERROR: prune of destination refs failed"
    clear_preview "$cache" || true
    return 1
  fi
  clear_preview "$cache" || true

  log "  done $label"
  return 0
}

newline_in() {
  case "$1" in
    *$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}

load_env_file() {
  local env_file="$SCRIPT_DIR/.env"
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1091
    . "$env_file"
    set +a
  fi
}

validate_config() {
  local i needs_slug=0
  AUTH=${AUTH:-https}
  GITHUB_VISIBILITY=${GITHUB_VISIBILITY:-private}
  CREATE_GITHUB_REPOS=${CREATE_GITHUB_REPOS:-1}
  MIRROR_LFS=${MIRROR_LFS:-auto}
  case "$AUTH" in
    ssh | https) ;;
    *) die "AUTH must be https or ssh" ;;
  esac
  case "$GITHUB_VISIBILITY" in
    private | public | internal) ;;
    *) die "GITHUB_VISIBILITY must be private, public, or internal" ;;
  esac
  case "$CREATE_GITHUB_REPOS" in
    0 | 1) ;;
    *) die "CREATE_GITHUB_REPOS must be 0 or 1" ;;
  esac
  case "$MIRROR_LFS" in
    auto | always | never) ;;
    *) die "MIRROR_LFS must be auto, always, or never" ;;
  esac
  if [[ -z "$MIRROR_DIR" || "$MIRROR_DIR" == "/" ]]; then
    die "MIRROR_DIR is empty or unsafe"
  fi
  i=0
  while [[ $i -lt ${#BB_REPOS[@]} ]]; do
    if [[ "${DIRECT[$i]}" == "0" ]]; then
      needs_slug=1
    fi
    i=$((i + 1))
  done
  if [[ "$needs_slug" -eq 1 ]]; then
    [[ -n "${BITBUCKET_WORKSPACE:-}" ]] || die "BITBUCKET_WORKSPACE is required for slug entries"
    [[ -n "${GITHUB_ORG:-}" ]] || die "GITHUB_ORG is required for slug entries"
    valid_slug "$BITBUCKET_WORKSPACE" || die "invalid BITBUCKET_WORKSPACE"
    valid_slug "$GITHUB_ORG" || die "invalid GITHUB_ORG"
  fi
  if [[ -n "${BITBUCKET_USERNAME:-}" ]] && newline_in "$BITBUCKET_USERNAME"; then
    die "BITBUCKET_USERNAME must not contain a newline"
  fi
  if [[ -n "${BITBUCKET_TOKEN:-}" ]] && newline_in "$BITBUCKET_TOKEN"; then
    die "BITBUCKET_TOKEN must not contain a newline"
  fi
  if [[ -n "${GITHUB_TOKEN:-}" ]] && newline_in "$GITHUB_TOKEN"; then
    die "GITHUB_TOKEN must not contain a newline"
  fi
  if [[ -n "${MIRROR_SSH_KEY:-}" ]]; then
    [[ -f "$MIRROR_SSH_KEY" ]] || die "MIRROR_SSH_KEY not found: $MIRROR_SSH_KEY"
    GIT_SSH_COMMAND=$(printf 'ssh -i %q -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new' "$MIRROR_SSH_KEY")
    export GIT_SSH_COMMAND
  fi
}

run_self_test() {
  local tmp src dst work repos gh_work sha_src sha_dst
  require_cmd git
  git_at_least 2.30 || die "git 2.30 or newer is required"
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/mirror-self-test.XXXXXX")
  src="$tmp/bitbucket/widget.git"
  dst="$tmp/github/widget.git"
  work="$tmp/work"
  repos="$tmp/repos.txt"
  log "self-test directory $tmp"
  mkdir -p "$tmp/bitbucket" "$tmp/github"

  git init "$work" >/dev/null
  git -C "$work" symbolic-ref HEAD refs/heads/main
  git -C "$work" config user.email "mirror-self-test@example.com"
  git -C "$work" config user.name "Mirror Self Test"
  git -C "$work" config commit.gpgsign false
  git -C "$work" config tag.gpgsign false
  printf 'alpha\n' >"$work/README"
  git -C "$work" add README
  git -C "$work" commit -m "alpha" >/dev/null
  git -C "$work" tag v1
  git -C "$work" checkout -b develop >/dev/null 2>&1
  printf 'beta\n' >>"$work/README"
  git -C "$work" commit -am "beta" >/dev/null
  git clone --bare "$work" "$src" >/dev/null 2>&1
  # clone --bare keeps whatever branch the work tree had checked out.
  git --git-dir="$src" symbolic-ref HEAD refs/heads/main

  git clone "$src" "$tmp/dest-work" >/dev/null 2>&1
  git -C "$tmp/dest-work" config user.email "mirror-self-test@example.com"
  git -C "$tmp/dest-work" config user.name "Mirror Self Test"
  git -C "$tmp/dest-work" config commit.gpgsign false
  git -C "$tmp/dest-work" config tag.gpgsign false
  git -C "$tmp/dest-work" checkout main >/dev/null 2>&1
  printf 'diverge\n' >"$tmp/dest-work/README"
  git -C "$tmp/dest-work" commit -am "diverge" >/dev/null
  git -C "$tmp/dest-work" checkout -b stale >/dev/null 2>&1
  printf 'stale\n' >"$tmp/dest-work/STALE"
  git -C "$tmp/dest-work" add STALE
  git -C "$tmp/dest-work" commit -m "stale" >/dev/null
  git -C "$tmp/dest-work" tag dest-only
  git clone --bare "$tmp/dest-work" "$dst" >/dev/null 2>&1

  printf '%s %s\n' "$src" "$dst" >"$repos"
  "$BASH" "$0" to-github --yes --repos "$repos" --mirror-dir "$tmp/cache"

  sha_src=$(git --git-dir="$src" rev-parse refs/heads/main)
  sha_dst=$(git --git-dir="$dst" rev-parse refs/heads/main)
  [[ "$sha_src" == "$sha_dst" ]] || die "self-test: main was not overwritten on the destination"
  git --git-dir="$dst" show-ref --verify --quiet refs/heads/develop || die "self-test: develop missing on destination"
  git --git-dir="$dst" show-ref --verify --quiet refs/tags/v1 || die "self-test: tag v1 missing on destination"
  if git --git-dir="$dst" show-ref --verify --quiet refs/heads/stale; then
    die "self-test: destination-only branch stale was not deleted"
  fi
  if git --git-dir="$dst" show-ref --verify --quiet refs/tags/dest-only; then
    die "self-test: destination-only tag dest-only was not deleted"
  fi
  [[ "$(git --git-dir="$dst" symbolic-ref --short HEAD)" == "main" ]] || die "self-test: destination HEAD is not main"

  git --git-dir="$src" branch bb-only main
  gh_work="$tmp/gh-work"
  git clone "$dst" "$gh_work" >/dev/null 2>&1
  git -C "$gh_work" config user.email "mirror-self-test@example.com"
  git -C "$gh_work" config user.name "Mirror Self Test"
  git -C "$gh_work" config commit.gpgsign false
  git -C "$gh_work" config tag.gpgsign false
  git -C "$gh_work" checkout main >/dev/null 2>&1
  printf 'from-github\n' >>"$gh_work/README"
  git -C "$gh_work" commit -am "from github" >/dev/null
  git -C "$gh_work" push origin main >/dev/null 2>&1
  git -C "$gh_work" checkout -b gh-only >/dev/null 2>&1
  printf 'gh\n' >"$gh_work/GH"
  git -C "$gh_work" add GH
  git -C "$gh_work" commit -m "gh only" >/dev/null
  git -C "$gh_work" push -u origin gh-only >/dev/null 2>&1

  "$BASH" "$0" to-bitbucket --yes --repos "$repos" --mirror-dir "$tmp/cache"
  sha_src=$(git --git-dir="$src" rev-parse refs/heads/main)
  sha_dst=$(git --git-dir="$dst" rev-parse refs/heads/main)
  [[ "$sha_src" == "$sha_dst" ]] || die "self-test: reverse mirror did not update Bitbucket main"
  git --git-dir="$src" show-ref --verify --quiet refs/heads/gh-only || die "self-test: gh-only missing after reverse mirror"
  if git --git-dir="$src" show-ref --verify --quiet refs/heads/bb-only; then
    die "self-test: Bitbucket-only branch survived the reverse mirror"
  fi
  git --git-dir="$src" show-ref --verify --quiet refs/tags/v1 || die "self-test: tag v1 missing after reverse mirror"

  rm -rf "$tmp"
  log "self-test passed"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      to-github | up)
        [[ -z "$DIRECTION" ]] || die "direction given twice"
        DIRECTION=to-github
        ;;
      to-bitbucket | down)
        [[ -z "$DIRECTION" ]] || die "direction given twice"
        DIRECTION=to-bitbucket
        ;;
      self-test)
        [[ -z "$DIRECTION" ]] || die "direction given twice"
        DIRECTION=self-test
        ;;
      --dry-run)
        DRY_RUN=1
        ;;
      --yes | -y)
        ASSUME_YES=1
        ;;
      --repos)
        [[ $# -ge 2 ]] || die "--repos needs a file"
        REPOS_FILE=$2
        shift
        ;;
      --only)
        [[ $# -ge 2 ]] || die "--only needs a slug"
        ONLY=$2
        shift
        ;;
      --mirror-dir)
        [[ $# -ge 2 ]] || die "--mirror-dir needs a directory"
        MIRROR_DIR_FLAG=$2
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        die "unknown argument: $1 (try --help)"
        ;;
    esac
    shift
  done
}

main() {
  parse_args "$@"
  [[ -n "$DIRECTION" ]] || {
    usage >&2
    die "direction required: to-github, to-bitbucket, or self-test"
  }

  mkdir -p "$SCRIPT_DIR/logs"
  LOG_FILE="$SCRIPT_DIR/logs/mirror-$(date '+%Y%m%d-%H%M%S').log"

  if [[ "$DIRECTION" == "self-test" ]]; then
    run_self_test
    exit 0
  fi

  require_cmd git
  git_at_least 2.30 || die "git 2.30 or newer is required ($(git version))"
  require_cmd awk
  require_cmd comm

  load_env_file
  if [[ -n "$MIRROR_DIR_FLAG" ]]; then
    MIRROR_DIR=$MIRROR_DIR_FLAG
  fi
  MIRROR_DIR=${MIRROR_DIR:-$SCRIPT_DIR/mirrors}
  REPOS_FILE=${REPOS_FILE:-$SCRIPT_DIR/repos.txt}

  load_repo_file
  validate_config
  confirm_or_exit

  log "direction $DIRECTION"
  log "repos ${#BB_REPOS[@]} from $REPOS_FILE"
  if [[ "$DRY_RUN" -eq 0 ]]; then
    acquire_lock
  fi

  local i ok=0 fail=0 failed_labels=""
  i=0
  while [[ $i -lt ${#BB_REPOS[@]} ]]; do
    if mirror_one "${BB_REPOS[$i]}" "${GH_REPOS[$i]}" "${DIRECT[$i]}"; then
      ok=$((ok + 1))
    else
      fail=$((fail + 1))
      failed_labels="${failed_labels} ${BB_REPOS[$i]}"
    fi
    i=$((i + 1))
  done

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run finished: ${ok} repos listed, ${fail} failed, nothing was fetched or pushed"
  else
    log "finished: ${ok} mirrored, ${fail} failed"
  fi
  if [[ "$fail" -ne 0 ]]; then
    log "failed:${failed_labels}"
    exit 2
  fi
}

main "$@"
