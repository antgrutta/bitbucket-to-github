#!/usr/bin/env bash
# Mirrors Bitbucket Cloud repos to GitHub, and GitHub back to Bitbucket.
# The destination is forced to match the source, including deletions.
# Run ./mirror.sh --help for usage. See README.md for setup.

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
LOCK_DIR=

# One entry per repo: "<bitbucket endpoint><TAB><github endpoint>".
# An endpoint is "bitbucket:<slug>", "github:<name>", or a full remote URL.
ENTRIES=()
REFSPECS=('+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*')

usage() {
  cat <<'EOF'
Usage:
  mirror.sh to-github     --yes [options]
  mirror.sh to-bitbucket  --yes [options]

Directions:
  to-github, up         Bitbucket -> GitHub
  to-bitbucket, down    GitHub -> Bitbucket

The destination is forced to match the source. Branches and tags that exist
only on the destination are deleted. Run one direction at a time.

Options:
  --yes                 Do the mirror. Without this, a terminal must confirm
                        by typing "mirror". Non-interactive runs must pass --yes.
  --dry-run             Print the repo list and stop before any network call.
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

log() {
  local line
  line="$(date '+%Y-%m-%dT%H:%M:%S') $*"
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

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

valid_slug() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$ && "$1" != *..* ]]
}

valid_branch() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && "$1" != *..* ]]
}

is_remote_url() {
  case "$1" in
    /* | git@* | ssh://* | https://* | http://*) return 0 ;;
    *) return 1 ;;
  esac
}

is_slug_endpoint() {
  case "$1" in
    bitbucket:* | github:*) return 0 ;;
    *) return 1 ;;
  esac
}

reject_embedded_credentials() {
  case "$1" in
    *"://"*":"*"@"*) die "URL embeds a password. Put tokens in .env instead: $1" ;;
  esac
}

cleanup() {
  [[ -z "$ASKPASS" ]] || rm -f "$ASKPASS"
  [[ -z "$LOCK_DIR" ]] || rm -rf "$LOCK_DIR"
}
trap cleanup EXIT

# Creates the askpass helper git calls for HTTPS credentials. Call it from the
# main shell, not a subshell, so cleanup can remove the file.
make_askpass() {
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

# run_git URL GIT_ARGS...  Runs git, supplying the token that matches URL's host.
run_git() {
  local url="$1"
  shift
  case "$url" in
    https://github.com/* | http://github.com/*)
      if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        GIT_ASKUSER=x-access-token GIT_ASKPASS_SECRET="$GITHUB_TOKEN" GIT_ASKPASS="$ASKPASS" \
          git -c credential.helper= "$@"
        return
      fi
      ;;
    https://bitbucket.org/* | http://bitbucket.org/*)
      if [[ -z "${BITBUCKET_USERNAME:-}" || -z "${BITBUCKET_TOKEN:-}" ]]; then
        die "HTTPS Bitbucket requires BITBUCKET_USERNAME and BITBUCKET_TOKEN"
      fi
      GIT_ASKUSER="$BITBUCKET_USERNAME" GIT_ASKPASS_SECRET="$BITBUCKET_TOKEN" GIT_ASKPASS="$ASKPASS" \
        git -c credential.helper= "$@"
      return
      ;;
  esac
  git "$@"
}

acquire_lock() {
  local lock="$MIRROR_DIR/.lock" pid
  mkdir -p "$MIRROR_DIR"
  if ! mkdir "$lock" 2>/dev/null; then
    pid=$(cat "$lock/pid" 2>/dev/null || true)
    if [[ -z "$pid" ]] || kill -0 "$pid" 2>/dev/null; then
      die "another mirror is running (pid ${pid:-unknown}). If that process is gone, remove $lock"
    fi
    log "removing stale lock from pid $pid"
    rm -rf "$lock"
    mkdir "$lock" || die "cannot take $lock"
  fi
  printf '%s\n' "$$" >"$lock/pid"
  LOCK_DIR=$lock
}

# endpoint_url ENDPOINT SCHEME  Prints the URL for ENDPOINT. SCHEME is https or ssh.
endpoint_url() {
  local ep="$1" scheme="$2"
  case "$ep:$scheme" in
    bitbucket:*:https) printf 'https://bitbucket.org/%s/%s.git' "$BITBUCKET_WORKSPACE" "${ep#bitbucket:}" ;;
    bitbucket:*:ssh) printf 'git@bitbucket.org:%s/%s.git' "$BITBUCKET_WORKSPACE" "${ep#bitbucket:}" ;;
    github:*:https) printf 'https://github.com/%s/%s.git' "$GITHUB_ORG" "${ep#github:}" ;;
    github:*:ssh) printf 'git@github.com:%s/%s.git' "$GITHUB_ORG" "${ep#github:}" ;;
    *) printf '%s' "$ep" ;;
  esac
}

# resolve_endpoint ENDPOINT  Prints the first URL that answers ls-remote.
# HTTPS is tried first, then ssh. Bitbucket HTTPS is skipped without credentials,
# because run_git would abort there.
resolve_endpoint() {
  local ep="$1" scheme url schemes=ssh
  if ! is_slug_endpoint "$ep"; then
    printf '%s' "$ep"
    return 0
  fi
  if [[ "$AUTH" == "https" ]]; then
    schemes="https ssh"
  fi
  for scheme in $schemes; do
    if [[ "$scheme" == https && "$ep" == bitbucket:* && ( -z "${BITBUCKET_USERNAME:-}" || -z "${BITBUCKET_TOKEN:-}" ) ]]; then
      log "  no Bitbucket HTTPS credentials, skipping https for $ep"
      continue
    fi
    url=$(endpoint_url "$ep" "$scheme")
    if run_git "$url" ls-remote "$url" >/dev/null 2>&1; then
      printf '%s' "$url"
      return 0
    fi
    log "  $scheme cannot reach $ep"
  done
  log "ERROR: cannot reach $ep"
  return 1
}

# repo_path_from_url HOST URL  Prints OWNER/REPO when URL is a remote on HOST.
repo_path_from_url() {
  local host="$1" url="$2" path
  case "$url" in
    git@"$host":*) path=${url#git@"$host":} ;;
    ssh://git@"$host"/*) path=${url#ssh://git@"$host"/} ;;
    http://"$host"/* | https://"$host"/*) path=${url#*://"$host"/} ;;
    *) return 1 ;;
  esac
  path=${path%.git}
  path=${path%/}
  [[ "$path" == */* && "$path" != */*/* ]] || return 1
  printf '%s' "$path"
}

# github_repo_of ENDPOINT  Prints OWNER/REPO when ENDPOINT is a GitHub repo.
github_repo_of() {
  case "$1" in
    github:*) printf '%s/%s' "$GITHUB_ORG" "${1#github:}" ;;
    *) repo_path_from_url github.com "$1" ;;
  esac
}

load_repo_file() {
  local line lineno=0 bb gh extra
  [[ -f "$REPOS_FILE" ]] || die "repo list not found: $REPOS_FILE (copy repos.txt.example to repos.txt)"
  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    read -r bb gh extra <<<"$line"
    [[ -z "$bb" || "$bb" == \#* ]] && continue
    [[ -z "$extra" ]] || die "$REPOS_FILE:$lineno: expected 'bitbucket-slug [github-name]' or two URLs"
    if is_remote_url "$bb" || is_remote_url "$gh"; then
      is_remote_url "$bb" && is_remote_url "$gh" || die "$REPOS_FILE:$lineno: URL entries need two remote URLs"
      reject_embedded_credentials "$bb"
      reject_embedded_credentials "$gh"
    else
      gh=${gh:-$bb}
      valid_slug "$bb" || die "$REPOS_FILE:$lineno: invalid Bitbucket slug: $bb"
      valid_slug "$gh" || die "$REPOS_FILE:$lineno: invalid GitHub repo name: $gh"
      bb="bitbucket:$bb"
      gh="github:$gh"
    fi
    if [[ -n "$ONLY" && "${bb#bitbucket:}" != "$ONLY" && "${gh#github:}" != "$ONLY" ]]; then
      continue
    fi
    ENTRIES+=("$bb"$'\t'"$gh")
  done <"$REPOS_FILE"
  if [[ ${#ENTRIES[@]} -eq 0 ]]; then
    [[ -z "$ONLY" ]] || die "no repo matched --only $ONLY"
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
Repos:     ${#ENTRIES[@]}
List:      $REPOS_FILE

Type 'mirror' to continue:
EOF
  IFS= read -r answer || die "aborted"
  [[ "$answer" == "mirror" ]] || die "aborted"
}

# cache_dir_for BITBUCKET_ENDPOINT  Prints the bare cache path for one repo.
cache_dir_for() {
  case "$1" in
    bitbucket:*) printf '%s/%s.git' "$MIRROR_DIR" "${1#bitbucket:}" ;;
    *) printf '%s/%s-%s.git' "$MIRROR_DIR" "$(basename "${1%.git}")" "$(printf '%s' "$1" | cksum | awk '{print $1}')" ;;
  esac
}

set_remote() {
  local cache="$1" name="$2" url="$3"
  if git -C "$cache" remote get-url "$name" >/dev/null 2>&1; then
    git -C "$cache" remote set-url "$name" "$url"
  else
    git -C "$cache" remote add "$name" "$url"
  fi
}

prepare_cache() {
  local cache="$1" src_url="$2" dst_url="$3"
  if [[ ! -d "$cache" ]]; then
    git init -q --bare "$cache" || return 1
  elif [[ "$(git -C "$cache" rev-parse --is-bare-repository 2>/dev/null)" != true ]]; then
    log "ERROR: cache exists and is not a bare repo: $cache"
    return 1
  fi
  set_remote "$cache" source "$src_url" && set_remote "$cache" dest "$dst_url"
}

repo_uses_lfs() {
  local cache="$1" ref
  for ref in $(git -C "$cache" for-each-ref --format='%(refname)' refs/heads); do
    if [[ "$(git -C "$cache" show "$ref:.gitattributes" 2>/dev/null)" == *filter=lfs* ]]; then
      return 0
    fi
  done
  return 1
}

sync_lfs() {
  local cache="$1" src_url="$2" dst_url="$3"
  [[ "$MIRROR_LFS" != never ]] || return 0
  if [[ "$MIRROR_LFS" == auto ]] && ! repo_uses_lfs "$cache"; then
    return 0
  fi
  if ! command -v git-lfs >/dev/null 2>&1; then
    log "ERROR: this repo uses Git LFS (or MIRROR_LFS=always) and git-lfs is not installed"
    return 1
  fi
  log "  syncing Git LFS objects"
  run_git "$src_url" -C "$cache" lfs fetch --all source || { log "ERROR: git lfs fetch failed"; return 1; }
  run_git "$dst_url" -C "$cache" lfs push --all dest || { log "ERROR: git lfs push failed"; return 1; }
}

default_branch_of() {
  local url="$1" ref
  ref=$(run_git "$url" ls-remote --symref "$url" HEAD 2>/dev/null | awk '/^ref:/ {print $2; exit}' || true)
  printf '%s' "${ref#refs/heads/}"
}

# ensure_github_repo OWNER/REPO SOURCE_URL  Creates the GitHub repo when it is missing.
ensure_github_repo() {
  local nwo="$1" source_url="$2" visibility
  require_cmd gh
  if GH_PROMPT_DISABLED=1 gh repo view "$nwo" --json name -q .name >/dev/null 2>&1; then
    log "  GitHub repo exists: $nwo"
    return 0
  fi
  log "  creating GitHub repo $nwo ($GITHUB_VISIBILITY)"
  GH_PROMPT_DISABLED=1 gh repo create "$nwo" "--$GITHUB_VISIBILITY" \
    --description "Git mirror of $source_url" >/dev/null
}

set_github_default_branch() {
  local nwo="$1" branch="$2"
  if ! command -v gh >/dev/null 2>&1 || ! GH_PROMPT_DISABLED=1 gh auth status >/dev/null 2>&1; then
    log "  WARNING: gh is not authenticated; GitHub default branch left unchanged (source default is $branch)"
    return 0
  fi
  if GH_PROMPT_DISABLED=1 gh repo edit "$nwo" --default-branch "$branch" >/dev/null; then
    log "  GitHub default branch set to $branch"
  else
    log "  WARNING: could not set GitHub default branch to $branch"
  fi
}

set_bitbucket_default_branch() {
  local path="$1" branch="$2" netrc
  if [[ -z "${BITBUCKET_USERNAME:-}" || -z "${BITBUCKET_TOKEN:-}" ]]; then
    log "  Bitbucket main branch left unchanged (source default is $branch). Set BITBUCKET_USERNAME and BITBUCKET_TOKEN to update it."
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    log "  WARNING: curl is not installed; Bitbucket main branch left unchanged (source default is $branch)"
    return 0
  fi
  netrc=$(mktemp "${TMPDIR:-/tmp}/mirror-netrc.XXXXXX")
  printf 'machine api.bitbucket.org\nlogin %s\npassword %s\n' "$BITBUCKET_USERNAME" "$BITBUCKET_TOKEN" >"$netrc"
  if curl -sS -f -o /dev/null --netrc-file "$netrc" \
    -H 'content-type: application/json' -X PUT \
    "https://api.bitbucket.org/2.0/repositories/$path" \
    -d "{\"mainbranch\":{\"type\":\"branch\",\"name\":\"$branch\"}}"; then
    log "  Bitbucket main branch set to $branch"
  else
    log "  WARNING: could not set Bitbucket main branch to $branch"
  fi
  rm -f "$netrc"
}

# set_default_branch DST_URL BRANCH  Points the destination's default branch at BRANCH.
set_default_branch() {
  local dst_url="$1" branch="$2" path
  if [[ -z "$branch" ]]; then
    log "  WARNING: source has no default branch; destination HEAD left unchanged"
    return 0
  fi
  if ! valid_branch "$branch"; then
    log "  WARNING: refusing to set unusual default branch name: $branch"
    return 0
  fi
  if [[ "$dst_url" == /* ]]; then
    if git --git-dir="$dst_url" symbolic-ref HEAD "refs/heads/$branch"; then
      log "  default branch set to $branch"
    else
      log "  WARNING: could not set default branch on $dst_url"
    fi
  elif path=$(repo_path_from_url github.com "$dst_url"); then
    set_github_default_branch "$path" "$branch"
  elif path=$(repo_path_from_url bitbucket.org "$dst_url"); then
    set_bitbucket_default_branch "$path" "$branch"
  else
    log "  default branch on this host is left unchanged (source default is $branch)"
  fi
}

# log_ref_delta CACHE DST_REFS  Logs the branches and tags the push adds and deletes.
# DST_REFS is `git ls-remote --heads --tags` output from the destination.
log_ref_delta() {
  local cache="$1" dst_refs="$2" src dst name
  src=$(git -C "$cache" for-each-ref --format='%(refname)' refs/heads refs/tags | sort)
  dst=$(printf '%s\n' "$dst_refs" |
    awk '($2 ~ /^refs\/(heads|tags)\//) && index($2, "^{}") == 0 {print $2}' | sort)
  while IFS= read -r name; do
    [[ -z "$name" ]] || log "  ${name#refs/} is only on the destination and will be deleted"
  done < <(comm -13 <(printf '%s\n' "$src") <(printf '%s\n' "$dst"))
  while IFS= read -r name; do
    [[ -z "$name" ]] || log "  ${name#refs/} will be added to the destination"
  done < <(comm -23 <(printf '%s\n' "$src") <(printf '%s\n' "$dst"))
}

mirror_one() {
  local bb="$1" gh="$2" src dst src_url dst_url cache nwo branch dst_refs
  case "$DIRECTION" in
    to-github) src=$bb dst=$gh ;;
    to-bitbucket) src=$gh dst=$bb ;;
    *) die "unknown direction: $DIRECTION" ;;
  esac
  cache=$(cache_dir_for "$bb")
  log "mirror ${bb#bitbucket:}"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "  source:      $(endpoint_url "$src" "$AUTH")"
    log "  destination: $(endpoint_url "$dst" "$AUTH")"
    log "  dry-run: no fetch or push"
    return 0
  fi

  if [[ "$DIRECTION" == "to-github" && "$CREATE_GITHUB_REPOS" == "1" ]] && nwo=$(github_repo_of "$dst"); then
    ensure_github_repo "$nwo" "$(endpoint_url "$src" https)" || return 1
  fi

  src_url=$(resolve_endpoint "$src") || return 1
  dst_url=$(resolve_endpoint "$dst") || return 1
  log "  source:      $src_url"
  log "  destination: $dst_url"

  dst_refs=$(run_git "$dst_url" ls-remote --heads --tags "$dst_url") || {
    log "ERROR: destination is not readable (missing repo or credentials): $dst_url"
    return 1
  }

  prepare_cache "$cache" "$src_url" "$dst_url" || return 1
  log "  fetching source"
  run_git "$src_url" -C "$cache" fetch --prune --no-tags source "${REFSPECS[@]}" || {
    log "ERROR: fetch from source failed"
    return 1
  }

  log_ref_delta "$cache" "$dst_refs"
  sync_lfs "$cache" "$src_url" "$dst_url" || return 1

  log "  pushing destination (non-fast-forward)"
  run_git "$dst_url" -C "$cache" push dest "${REFSPECS[@]}" || {
    log "ERROR: push to destination failed"
    return 1
  }

  # Move the destination default off any branch the prune will delete. Bare
  # repos and GitHub both refuse to delete the branch HEAD points at.
  branch=$(default_branch_of "$src_url")
  set_default_branch "$dst_url" "$branch"

  run_git "$dst_url" -C "$cache" push --prune dest "${REFSPECS[@]}" || {
    log "ERROR: prune of destination refs failed"
    return 1
  }
  log "  done ${bb#bitbucket:}"
}

load_env_file() {
  local env_file="$SCRIPT_DIR/.env"
  if [[ -f "$env_file" ]]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  fi
}

# require_one_of VARIABLE_NAME VALUE...
require_one_of() {
  local name="$1" value allowed
  value=${!name}
  shift
  for allowed in "$@"; do
    [[ "$value" == "$allowed" ]] && return 0
  done
  die "$name must be one of: $*"
}

validate_config() {
  local entry needs_slug=0
  : "${AUTH:=https}" "${GITHUB_VISIBILITY:=private}" "${CREATE_GITHUB_REPOS:=1}" "${MIRROR_LFS:=auto}"
  require_one_of AUTH https ssh
  require_one_of GITHUB_VISIBILITY private public internal
  require_one_of CREATE_GITHUB_REPOS 0 1
  require_one_of MIRROR_LFS auto always never
  for entry in "${ENTRIES[@]}"; do
    [[ "$entry" == bitbucket:* ]] && needs_slug=1
  done
  if [[ "$needs_slug" -eq 1 ]]; then
    [[ -n "${BITBUCKET_WORKSPACE:-}" ]] || die "BITBUCKET_WORKSPACE is required for slug entries"
    [[ -n "${GITHUB_ORG:-}" ]] || die "GITHUB_ORG is required for slug entries"
    valid_slug "$BITBUCKET_WORKSPACE" || die "invalid BITBUCKET_WORKSPACE"
    valid_slug "$GITHUB_ORG" || die "invalid GITHUB_ORG"
  fi
  if [[ -n "${MIRROR_SSH_KEY:-}" ]]; then
    [[ -f "$MIRROR_SSH_KEY" ]] || die "MIRROR_SSH_KEY not found: $MIRROR_SSH_KEY"
    GIT_SSH_COMMAND=$(printf 'ssh -i %q -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new' "$MIRROR_SSH_KEY")
    export GIT_SSH_COMMAND
  fi
}

set_direction() {
  [[ -z "$DIRECTION" ]] || die "direction given twice"
  DIRECTION=$1
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      to-github | up) set_direction to-github ;;
      to-bitbucket | down) set_direction to-bitbucket ;;
      --dry-run) DRY_RUN=1 ;;
      --yes | -y) ASSUME_YES=1 ;;
      --repos | --only | --mirror-dir)
        [[ $# -ge 2 ]] || die "$1 needs a value"
        case "$1" in
          --repos) REPOS_FILE=$2 ;;
          --only) ONLY=$2 ;;
          --mirror-dir) MIRROR_DIR_FLAG=$2 ;;
        esac
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) die "unknown argument: $1 (try --help)" ;;
    esac
    shift
  done
}

main() {
  local entry bb gh ok=0 fail=0 failed=""
  parse_args "$@"
  [[ -n "$DIRECTION" ]] || {
    usage >&2
    die "direction required: to-github or to-bitbucket"
  }

  mkdir -p "$SCRIPT_DIR/logs"
  LOG_FILE="$SCRIPT_DIR/logs/mirror-$(date '+%Y%m%d-%H%M%S').log"
  require_cmd git

  load_env_file
  MIRROR_DIR=${MIRROR_DIR_FLAG:-${MIRROR_DIR:-$SCRIPT_DIR/mirrors}}
  REPOS_FILE=${REPOS_FILE:-$SCRIPT_DIR/repos.txt}
  load_repo_file
  validate_config
  confirm_or_exit

  log "direction $DIRECTION"
  log "repos ${#ENTRIES[@]} from $REPOS_FILE"
  if [[ "$DRY_RUN" -eq 0 ]]; then
    acquire_lock
    make_askpass
  fi

  for entry in "${ENTRIES[@]}"; do
    IFS=$'\t' read -r bb gh <<<"$entry"
    if mirror_one "$bb" "$gh"; then
      ok=$((ok + 1))
    else
      fail=$((fail + 1))
      failed="$failed ${bb#bitbucket:}"
    fi
  done

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "dry-run finished: ${ok} repos listed, ${fail} failed, nothing was fetched or pushed"
  else
    log "finished: ${ok} mirrored, ${fail} failed"
  fi
  if [[ "$fail" -ne 0 ]]; then
    log "failed:$failed"
    exit 2
  fi
}

main "$@"
