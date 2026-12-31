#!/usr/bin/env bash
# Clone/update bare mirrors for each submodule in .gitmodules (relay catalog).
# Also mirrors this repo to RELAY_REPO_PATH/relay-master.git when origin is set.
# Run from a relay-master checkout (repo root contains .gitmodules).
#
# Full-history forge mirrors (default): RELAY_CATALOG_CLONE_DEPTH=0 (or unset) uses
#   git clone --bare <url>
# so thin / GitLab-backed catalog repos keep complete ancestry on every node.
#
# Opt-in shallow (free-tier / stub forges only): set RELAY_CATALOG_CLONE_DEPTH=1
#   (or N) for git clone --bare --depth N. Do not use shallow for production thin
#   repos that need merge-base / history — depth-1 is how Relays lost timeline history.
#
# RELAY_CATALOG_FETCH_DEPTH: when the bare is still shallow, pass --depth to fetch
#   (default: same as RELAY_CATALOG_CLONE_DEPTH). 0 / empty = full fetch.
# RELAY_CATALOG_AUTO_DEEPEN: if a shallow mirror lacks relayRootCommit, one
#   fetch --deepen N (default 256).
#
# Mesh-safe sync rules (publish_origin split-brain hardening):
#   * A repo whose catalog/repos/<slug>.json sets publish_origin to ANOTHER node is a replica copy:
#     it is fetched ONLY from git://<publish_origin>:RELAY_GIT_PORT/<slug>.git (fast-forward only) and
#     never from the forge, so a forge that is ahead of / diverged from the publisher cannot fork the mesh.
#     (A brand-new bare is cloned from the publisher first; the forge is only a last-resort fallback.)
#   * The publisher (publish_origin == this node) and repos with no publish_origin fetch the forge with
#     fast-forward-only refspecs — a non-ff ref is reported and skipped, never force-rewound.
#   RELAY_PUBLIC_HOSTNAME / RELAY_NODE_FQDN  this node FQDN (publish_origin comparison)
#   RELAY_GIT_PORT                           git:// daemon port (default 9418)
set -euo pipefail
export GIT_TERMINAL_PROMPT=0

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ ! -f .gitmodules ]]; then
  echo "sync-relay-catalog: no .gitmodules in $ROOT" >&2
  exit 1
fi

RELAY_REPO_PATH="${RELAY_REPO_PATH:-${RELAY_DATA:-/opt/relay/data}}"
SELF_FQDN="${RELAY_PUBLIC_HOSTNAME:-${RELAY_NODE_FQDN:-}}"
GIT_PORT="${RELAY_GIT_PORT:-9418}"
EMIT_YAML=0
WRITE_YAML_PATH=""
RELAY_SERVER_ID=""

usage() {
  echo "Usage:" >&2
  echo "  $0                                    # sync bare mirrors only" >&2
  echo "  $0 --emit-authorized-repos SERVER_ID # full YAML to stdout (relay-master + submodules)" >&2
  echo "  $0 --write-authorized-repos SERVER_ID PATH  # write full YAML to PATH (atomic replace)" >&2
  echo "  RELAY_REPO_PATH   bare repo directory (default: /opt/relay/data)" >&2
  echo "  RELAY_DATA        used if RELAY_REPO_PATH unset" >&2
  echo "  RELAY_MASTER_BRANCH  branch name for relay-master stanza if HEAD detached (default: main)" >&2
  echo "  RELAY_SKIP_RELAY_MASTER_BARE=1  skip mirroring relay-master.git under RELAY_REPO_PATH" >&2
  echo "  RELAY_CATALOG_CLONE_DEPTH   bare clone depth (default: 0 = full history; set 1+ for free-tier stubs)" >&2
  echo "  RELAY_CATALOG_FETCH_DEPTH   fetch depth while bare is shallow (default: clone depth; 0 = full)" >&2
  echo "  RELAY_CATALOG_AUTO_DEEPEN   if shallow mirror lacks relayRootCommit, fetch --deepen (default: 256)" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --emit-authorized-repos)
      EMIT_YAML=1
      shift
      RELAY_SERVER_ID="${1:-}"
      [[ -z "$RELAY_SERVER_ID" ]] && usage
      shift
      ;;
    --write-authorized-repos)
      EMIT_YAML=1
      shift
      RELAY_SERVER_ID="${1:-}"
      WRITE_YAML_PATH="${2:-}"
      [[ -z "$RELAY_SERVER_ID" || -z "$WRITE_YAML_PATH" ]] && usage
      shift 2
      ;;
    -h|--help) usage ;;
    *)
      echo "sync-relay-catalog: unknown option: $1" >&2
      usage
      ;;
  esac
done

mkdir -p "$RELAY_REPO_PATH"

# Validate catalog/permissions.json (single source of user grants + inbox assignments).
validate_permissions() {
  local f="${ROOT}/catalog/permissions.json"
  [[ -f "$f" ]] || return 0
  if ! command -v jq >/dev/null 2>&1; then
    echo "sync-relay-catalog: jq missing; skipping permissions.json validation" >&2
    return 0
  fi
  if ! jq -e '.schema == "relay.permissions.v1" and (.users | type == "object")' "$f" >/dev/null; then
    echo "sync-relay-catalog: invalid catalog/permissions.json (schema/users)" >&2
    exit 1
  fi
  local dup
  dup="$(jq -r '.users | keys[] | ascii_downcase' "$f" | sort | uniq -d)"
  if [[ -n "$dup" ]]; then
    echo "sync-relay-catalog: duplicate accounts in permissions.json: $dup" >&2
    exit 1
  fi
  local bad
  bad="$(jq -r '.users | to_entries[] | select((.value.grants // []) | type != "array") | .key' "$f")"
  if [[ -n "$bad" ]]; then
    echo "sync-relay-catalog: grants must be an array for: $bad" >&2
    exit 1
  fi
  local addr_dup
  addr_dup="$(jq -r '[.users[] | (.inboxes // [])[] | (.addresses // [])[] | ascii_downcase] | group_by(.) | map(select(length > 1) | .[0]) | .[]' "$f")"
  if [[ -n "$addr_dup" ]]; then
    echo "sync-relay-catalog: inbox address assigned to multiple accounts: $addr_dup" >&2
    exit 1
  fi
}
validate_permissions

# A shared route can serve multiple scopes. An alias must resolve to one canonical resource.
if [[ -f catalog/mcp-services.json ]] && command -v jq >/dev/null 2>&1; then
  jq -e '
    .schema == "relay.mcp-services.v1" and (.services | type == "object")
    and all(.services[];
      (.authority | type == "string") and (.authentication | type == "string")
      and (.endpoint | strings | startswith("https://"))
      and all((.aliases // [])[]; strings | startswith("https://")))
    and ([.services[] as $row | ($row.aliases // [])[] | {alias: ., endpoint: $row.endpoint}]
      | group_by(.alias) | all(.[]; (map(.endpoint) | unique | length) == 1))
  ' catalog/mcp-services.json >/dev/null || {
    echo "sync-relay-catalog: invalid MCP service directory" >&2
    exit 1
  }
fi

list_submodule_names() {
  git config --file .gitmodules --name-only --get-regexp '^submodule\..*\.path$' \
    | sed -n 's/^submodule\.\(.*\)\.path$/\1/p' | sort -u
}

# publish_origin FQDN (port stripped) for a catalog slug, or empty.
publish_origin_for() {
  local f="${ROOT}/catalog/repos/$1.json"
  [[ -f "$f" ]] && command -v jq >/dev/null 2>&1 || return 0
  jq -r '.publish_origin // empty' "$f" | sed 's/:.*$//'
}

bare_is_shallow() {
  local bare_git_dir=$1
  [[ "$(git --git-dir="$bare_git_dir" rev-parse --is-shallow-repository 2>/dev/null || echo false)" == "true" ]]
}

ensure_bare_symbolic_head() {
  local bare_git_dir=$1
  local branch=$2
  local ref="refs/heads/${branch}"
  if ! git --git-dir="$bare_git_dir" rev-parse --verify "$ref" >/dev/null 2>&1; then
    return 0
  fi
  local current=""
  current="$(git --git-dir="$bare_git_dir" symbolic-ref -q HEAD 2>/dev/null || true)"
  if [[ "$current" != "$ref" ]]; then
    echo "sync-relay-catalog: symbolic-ref HEAD -> $ref ($bare_git_dir)"
    git --git-dir="$bare_git_dir" symbolic-ref HEAD "$ref"
  fi
}

verify_root() {
  local bare_git_dir=$1
  local root_commit=$2
  local branch=$3
  local ref="refs/heads/${branch}"
  if ! git --git-dir="$bare_git_dir" rev-parse --verify "$ref" >/dev/null 2>&1; then
    echo "sync-relay-catalog: missing $ref in $bare_git_dir" >&2
    return 1
  fi
  if ! git --git-dir="$bare_git_dir" cat-file -e "${root_commit}^{commit}" 2>/dev/null; then
    echo "sync-relay-catalog: relayRootCommit $root_commit not present in shallow mirror $bare_git_dir" >&2
    echo "sync-relay-catalog: increase RELAY_CATALOG_CLONE_DEPTH / RELAY_CATALOG_FETCH_DEPTH or unshallow the forge branch" >&2
    return 1
  fi
  if ! git --git-dir="$bare_git_dir" merge-base --is-ancestor "$root_commit" "$ref"; then
    echo "sync-relay-catalog: relayRootCommit $root_commit not ancestor of $ref (reject unrelated history)" >&2
    return 1
  fi
}

relay_master_branch_name() {
  local b
  b="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
  if [[ "$b" == "HEAD" ]]; then
    echo "${RELAY_MASTER_BRANCH:-main}"
  else
    echo "$b"
  fi
}

sync_relay_master_mirror() {
  [[ "${RELAY_SKIP_RELAY_MASTER_BARE:-}" == "1" ]] && return 0
  local url dest
  url=$(git -C "$ROOT" remote get-url origin 2>/dev/null || true)
  if [[ -z "$url" ]]; then
    echo "sync-relay-catalog: no remote.origin on catalog checkout; skipping relay-master.git mirror" >&2
    return 0
  fi
  dest="${RELAY_REPO_PATH}/relay-master.git"
  if [[ ! -d "$dest" ]]; then
    echo "sync-relay-catalog: mirroring relay-master -> $dest"
    git clone --mirror "$url" "$dest"
  else
    echo "sync-relay-catalog: fetching relay-master mirror"
    if git --git-dir="$dest" remote get-url origin >/dev/null 2>&1; then
      git --git-dir="$dest" remote set-url origin "$url"
    else
      git --git-dir="$dest" remote add origin "$url"
    fi
    if ! git --git-dir="$dest" fetch origin "+refs/*:refs/*" --prune; then
      echo "sync-relay-catalog: WARN: relay-master.git fetch failed (keeping existing mirror)" >&2
    fi
  fi
  ensure_bare_symbolic_head "$dest" "$(relay_master_branch_name)"
}

# A strict repository is fetched into a private bare before any served ref moves.
sync_signed_history() (
  local slug="$1" branch="$2" root="$3" source="$4" bare="$5" record="$6"
  local checker="${RELAY_BRANCH_POLICY_CHECK:-/opt/relay/bin/relay-branch-policy-check}"
  local stage candidate next old
  [[ -x "$checker" ]] || { echo "sync-relay-catalog: signed history requires $checker" >&2; exit 1; }
  jq -e --arg branch "$branch" --arg root "$root" \
    '.publish_branch == $branch and .relay_root_commit == $root' "$record" >/dev/null || {
      echo "sync-relay-catalog: signed catalog policy disagrees with submodule pin: $slug" >&2
      exit 1
    }
  stage=$(mktemp -d "${RELAY_REPO_PATH}/.signed-${slug}.XXXXXX") || exit 1
  trap 'rm -rf -- "$stage"' EXIT
  candidate="$stage/candidate.git"
  timeout "${RELAY_PEER_FETCH_TIMEOUT_SECS:-30}s" \
    git clone --quiet --bare --single-branch --branch "$branch" --no-tags "$source" "$candidate" || exit 1
  "$checker" admit "$candidate" "$ROOT" "$slug" || exit 1
  next=$(git --git-dir="$candidate" rev-parse "refs/heads/$branch") || exit 1
  if [[ ! -e "$bare" ]]; then
    mv -T --no-clobber "$candidate" "$bare" || exit 1
    [[ ! -e "$candidate" ]] || { echo "sync-relay-catalog: $slug appeared during admission" >&2; exit 1; }
  else
    old=$(git --git-dir="$bare" rev-parse --verify "refs/heads/$branch" 2>/dev/null || true)
    if [[ -n "$old" ]]; then
      git --git-dir="$candidate" merge-base --is-ancestor "$old" "$next" || {
        echo "sync-relay-catalog: $slug needs an explicit signed-root cutover" >&2
        exit 1
      }
    else
      old=0000000000000000000000000000000000000000
    fi
    "$checker" admit "$bare" "$ROOT" "$slug" || exit 1
    if [[ "$old" != "$next" ]]; then
      git --git-dir="$bare" fetch --quiet --no-tags "$candidate" "refs/heads/$branch" || exit 1
      git --git-dir="$bare" update-ref "refs/heads/$branch" "$next" "$old" || exit 1
    fi
    ensure_bare_symbolic_head "$bare" "$branch" || exit 1
  fi
  echo "sync-relay-catalog: admitted signed $slug at $next"
)

emit_catalog_repo_stanzas() {
  local repos_dir="${ROOT}/catalog/repos"
  [[ -d "$repos_dir" ]] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  local f name root branch
  for f in "$repos_dir"/*.json; do
    [[ -f "$f" ]] || continue
    name="$(basename "$f" .json)"
    root="$(jq -r '.relay_root_commit // empty' "$f")"
    branch="$(jq -r '.publish_branch // .branch // "main"' "$f")"
    [[ -z "$root" || ${#root} -ne 40 ]] && continue
    echo "  ${name}:"
    echo "    anchor_commit: \"${root}\""
    echo "    branch: ${branch}"
  done
  return 0
}

emit_full_authorized_repos() {
  local master_head master_branch bare
  master_head=$(git -C "$ROOT" rev-parse HEAD)
  master_branch=$(relay_master_branch_name)
  bare="${RELAY_REPO_PATH}/relay-master.git"

  echo "relay_server_id: ${RELAY_SERVER_ID}"
  echo "repos:"
  echo "  relay-master:"
  echo "    anchor_commit: \"${master_head}\""
  echo "    branch: ${master_branch}"

  if [[ -d "$bare" ]]; then
    if ! git --git-dir="$bare" rev-parse --verify "${master_head}^{commit}" >/dev/null 2>&1; then
      echo "sync-relay-catalog: warning: relay-master.git mirror missing commit ${master_head}" >&2
    elif ! git --git-dir="$bare" merge-base --is-ancestor "$master_head" "refs/heads/${master_branch}" 2>/dev/null; then
      echo "sync-relay-catalog: warning: ${master_head} not ancestor of refs/heads/${master_branch} on mirror" >&2
    fi
  fi

  if emit_catalog_repo_stanzas; then
    return 0
  fi

  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    path=$(git config --file .gitmodules --get "submodule.${name}.path")
    root=$(git config --file .gitmodules --get "submodule.${name}.relayRootCommit" 2>/dev/null || true)
    branch=$(git config --file .gitmodules --get "submodule.${name}.branch" 2>/dev/null || echo "main")
    [[ -z "$path" || -z "$root" ]] && continue
    echo "  ${name}:"
    echo "    anchor_commit: \"${root}\""
    echo "    branch: ${branch}"
  done < <(list_submodule_names)
}

sync_relay_master_mirror

while IFS= read -r name; do
  [[ -z "$name" ]] && continue
  path=$(git config --file .gitmodules --get "submodule.${name}.path")
  url=$(git config --file .gitmodules --get "submodule.${name}.url")
  root=$(git config --file .gitmodules --get "submodule.${name}.relayRootCommit" 2>/dev/null || true)
  branch=$(git config --file .gitmodules --get "submodule.${name}.branch" 2>/dev/null || echo "main")

  if [[ -z "$path" || -z "$url" ]]; then
    echo "sync-relay-catalog: submodule '$name' missing path or url" >&2
    exit 1
  fi
  if [[ -z "$root" || ${#root} -ne 40 ]]; then
    echo "sync-relay-catalog: submodule '$name' needs submodule.${name}.relayRootCommit (40 hex chars)" >&2
    exit 1
  fi

  # Submodule names may be "repos/foo"; bare mirrors live at RELAY_REPO_PATH/foo.git.
  slug="$(basename "$path")"
  # Nodes typically have no GitLab deploy key.
  if [[ "$url" == git@gitlab.com:* ]]; then
    url="https://gitlab.com/${url#git@gitlab.com:}"
  fi

  bare="${RELAY_REPO_PATH}/${slug}.git"
  clone_depth="${RELAY_CATALOG_CLONE_DEPTH:-0}"
  fetch_depth="${RELAY_CATALOG_FETCH_DEPTH:-${RELAY_CATALOG_CLONE_DEPTH:-0}}"
  existed=0
  [[ -d "$bare" ]] && existed=1

  origin="$(publish_origin_for "$slug")"
  replica_of=""
  if [[ -n "$origin" && -n "$SELF_FQDN" && "${origin,,}" != "${SELF_FQDN,,}" ]]; then
    replica_of="$origin"
  fi
  peer_url=""
  [[ -n "$replica_of" ]] && peer_url="git://${replica_of}:${GIT_PORT}/${slug}.git"

  repo_record="${ROOT}/catalog/repos/${slug}.json"
  if [[ -f "$repo_record" ]]; then
    signed_flag=$(jq -er 'if .require_signed_history == true then "yes" elif
      .require_signed_history == null or .require_signed_history == false then "no"
      else error("invalid require_signed_history") end' "$repo_record")
    if [[ "$signed_flag" == yes ]]; then
      sync_signed_history "$slug" "$branch" "$root" "${peer_url:-$url}" "$bare" "$repo_record"
      continue
    fi
  fi

  if [[ ! -d "$bare" ]]; then
    if [[ -n "$peer_url" ]] && git clone --bare "$peer_url" "$bare" 2>/dev/null; then
      echo "sync-relay-catalog: cloned $slug from publisher $replica_of"
    else
      [[ -n "$peer_url" ]] && echo "sync-relay-catalog: WARN: publisher clone of $slug failed; falling back to forge" >&2
      echo "sync-relay-catalog: cloning $slug -> $bare (depth=${clone_depth})"
      if [[ -n "$clone_depth" && "$clone_depth" != "0" ]]; then
        git clone --bare --depth "$clone_depth" "$url" "$bare"
      else
        git clone --bare "$url" "$bare"
      fi
    fi
  elif [[ -n "$replica_of" ]]; then
    # Replica of another node's publish_origin: publisher is the single source of truth (ff-only).
    echo "sync-relay-catalog: fetching $slug from publisher $replica_of (ff-only; forge skipped)"
    if ! timeout "${RELAY_PEER_FETCH_TIMEOUT_SECS:-30}s" git --git-dir="$bare" fetch "$peer_url" 'refs/heads/*:refs/heads/*' --prune; then
      echo "sync-relay-catalog: WARN: fetch $slug from $replica_of failed or non-ff (keeping existing bare)" >&2
    fi
  else
    echo "sync-relay-catalog: fetching $slug (forge, ff-only)"
    if git --git-dir="$bare" remote get-url origin >/dev/null 2>&1; then
      git --git-dir="$bare" remote set-url origin "$url"
    else
      git --git-dir="$bare" remote add origin "$url"
    fi
    if bare_is_shallow "$bare" && [[ -n "$fetch_depth" && "$fetch_depth" != "0" ]]; then
      if ! git --git-dir="$bare" fetch origin "refs/heads/*:refs/heads/*" --prune --depth "$fetch_depth"; then
        echo "sync-relay-catalog: WARN: fetch $slug failed or non-ff (keeping existing bare; peer fetch may fill)" >&2
      fi
    else
      if ! git --git-dir="$bare" fetch origin "refs/heads/*:refs/heads/*" --prune; then
        echo "sync-relay-catalog: WARN: fetch $slug failed or non-ff (keeping existing bare; peer fetch may fill)" >&2
      fi
    fi
  fi

  if ! verify_root "$bare" "$root" "$branch"; then
    if bare_is_shallow "$bare"; then
      echo "sync-relay-catalog: deepening shallow mirror for $slug (reach relayRootCommit)..." >&2
      deepen="${RELAY_CATALOG_AUTO_DEEPEN:-256}"
      if [[ -n "$replica_of" ]]; then
        git --git-dir="$bare" fetch "$peer_url" "refs/heads/*:refs/heads/*" --prune --deepen="$deepen" || true
      else
        git --git-dir="$bare" fetch origin "refs/heads/*:refs/heads/*" --prune --deepen="$deepen" || true
      fi
    fi
    if ! verify_root "$bare" "$root" "$branch"; then
      if [[ "$existed" == "1" ]]; then
        echo "sync-relay-catalog: WARN: verify_root $slug failed (keeping existing bare; peer fetch may fill)" >&2
      else
        echo "sync-relay-catalog: verify_root failed for newly cloned $slug" >&2
        exit 1
      fi
    fi
  fi
  ensure_bare_symbolic_head "$bare" "$branch"
done < <(list_submodule_names)

if [[ "$EMIT_YAML" -eq 1 ]]; then
  tmp=""
  if [[ -n "$WRITE_YAML_PATH" ]]; then
    tmp=$(mktemp)
    emit_full_authorized_repos > "$tmp"
    install -m 0644 "$tmp" "$WRITE_YAML_PATH"
    rm -f "$tmp"
    echo "sync-relay-catalog: wrote $WRITE_YAML_PATH" >&2
  else
    emit_full_authorized_repos
  fi
fi

echo "sync-relay-catalog: done (${RELAY_REPO_PATH})"
