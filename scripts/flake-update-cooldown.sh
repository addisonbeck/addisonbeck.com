#!/usr/bin/env bash
# Lock each flake input to the newest revision that has been the tip of its
# tracked branch for at least COOLDOWN_DAYS. Run from the repo root.
#
# Replaces `nix flake update`, which moves every input to its current branch
# tip and bypasses the cooldown. Exits 1 and writes nothing if any input would
# be downgraded, has diverged, or is no longer on its branch. If the final
# lastModified assertion fails, flake.lock has already been written: discard
# it with `git checkout flake.lock`.
#
# Env: COOLDOWN_DAYS (default 7), CUTOFF (ISO-8601 UTC, overrides the
# computed cutoff), GITHUB_TOKEN (optional; raises the API rate limit).
set -euo pipefail
COOLDOWN_DAYS=${COOLDOWN_DAYS:-7}
CUTOFF=${CUTOFF:-$(jq -nr --argjson d "$COOLDOWN_DAYS" 'now - $d*86400 | floor | todate')}
CUTOFF_EPOCH=$(jq -nr --arg c "$CUTOFF" '$c | fromdate')
echo "cooldown cutoff: $CUTOFF"

api() {
  curl -fsSL -H 'Accept: application/vnd.github+json' \
    ${GITHUB_TOKEN:+-H "Authorization: Bearer $GITHUB_TOKEN"} \
    "https://api.github.com/$1"
}

overrides=()
# input:owner/repo:branch (empty branch = repo default branch, which is what
# Nix locks for a ref-less github: URL). Keep in sync with flake.nix.
for spec in nixpkgs:NixOS/nixpkgs:nixos-unstable \
            flake-utils:numtide/flake-utils: \
            rust-overlay:oxalica/rust-overlay: \
            treefmt-nix:numtide/treefmt-nix:; do
  IFS=: read -r input repo branch <<<"$spec"
  [ -n "$branch" ] || branch=$(api "repos/$repo" | jq -r .default_branch)

  # Tip of the branch as of the cutoff: newest ref update recorded at or before it.
  rev=$(api "repos/$repo/activity?ref=refs/heads/$branch&per_page=100" |
    jq -r --arg c "$CUTOFF" '[.[] | select(.timestamp <= $c)][0]
      | if . == null or .activity_type == "branch_deletion" then empty else .after end')
  if [ -z "$rev" ]; then
    echo "$input: no update of $branch at or before $CUTOFF in the last 100 events" >&2; exit 1
  fi

  # Never move backwards silently.
  locked=$(jq -r --arg i "$input" '.nodes[.nodes.root.inputs[$i]].locked.rev' flake.lock)
  case $(api "repos/$repo/compare/$locked...$rev?per_page=1" | jq -r .status) in
    identical) echo "$input: already at $rev"; continue ;;
    ahead) ;;
    behind) echo "$input: newest eligible rev $rev is older than locked $locked." \
              "Locked rev is under ${COOLDOWN_DAYS} days old or the branch was rewritten." \
              "Not downgrading; nothing written." >&2; exit 1 ;;
    *) echo "$input: locked $locked and $rev have diverged; nothing written." >&2; exit 1 ;;
  esac

  # The rev must still be on the branch (catches force-pushed removals).
  case $(api "repos/$repo/compare/$rev...$branch?per_page=1" | jq -r .status) in
    ahead|identical) ;;
    *) echo "$input: $rev is no longer on $branch; nothing written." >&2; exit 1 ;;
  esac

  echo "$input: $locked -> $rev"
  overrides+=(--override-input "$input" "github:$repo/$rev")
done

if [ ${#overrides[@]} -gt 0 ]; then
  nix flake lock "${overrides[@]}"
fi

# Every locked node, transitive ones included, must be older than the cutoff.
too_new=$(jq -r --argjson cut "$CUTOFF_EPOCH" '.nodes | to_entries[]
  | select(.value.locked.lastModified? > $cut)
  | "\(.key) \(.value.locked.rev) \(.value.locked.lastModified | todate)"' flake.lock)
if [ -n "$too_new" ]; then
  printf 'flake.lock nodes newer than %s:\n%s\n' "$CUTOFF" "$too_new" >&2; exit 1
fi
echo "all flake.lock nodes last modified at or before $CUTOFF"
