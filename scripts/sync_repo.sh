#!/bin/bash
# sync_repo.sh — safely sync this checkout to origin/<branch>.
#
# Replaces plain 'git pull' in the update scripts. The fork sync
# (scripts/git_upstream.sh) rewrites origin/main on every update, so a pull
# can never fast-forward and would either fail or try to merge divergent
# histories. This helper instead:
#   1. Refuses to run on a dirty working tree — no silent destruction of
#      server-local edits
#   2. Records the pre-sync commit in a recovery ref (refs/voile-preupdate/*)
#   3. Hard-resets to origin/<branch>
#
# Configuration (env): SYNC_ORIGIN (default: origin), SYNC_BRANCH (default: main)
# Usage: called from update_simple.sh / update_full.sh, or directly:
#        bash scripts/sync_repo.sh

set -euo pipefail

ORIGIN="${SYNC_ORIGIN:-origin}"
BRANCH="${SYNC_BRANCH:-main}"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()    { echo -e "${GREEN}[SYNC]${NC}  $1"; }
warn()    { echo -e "${YELLOW}[SYNC]${NC}  $1"; }
error()   { echo -e "${RED}[SYNC]${NC}  $1"; }

# ── Sanity checks ────────────────────────────────────────────────────────────
if ! git rev-parse --is-inside-work-tree > /dev/null 2>&1; then
  error "Not inside a git repository."
  exit 1
fi

# Tracked-file modifications/staged changes must not be discarded silently.
# Untracked files (e.g. .env.prod on the server) are fine — reset --hard
# leaves them alone.
if ! git diff --quiet || ! git diff --cached --quiet; then
  error "Working tree has uncommitted TRACKED changes. Sync refuses to discard them."
  error "Commit or remove them first. Offending files:"
  git status --short | grep -v '^??'
  exit 1
fi

UNTRACKED="$(git ls-files --others --exclude-standard)"
if [ -n "$UNTRACKED" ]; then
  warn "Untracked files present (left untouched by the reset):"
  echo "$UNTRACKED" | head -10 | sed 's/^/[SYNC]  /'
fi

# ── Fetch and resolve target ────────────────────────────────────────────────
info "Fetching from '$ORIGIN'…"
if ! git fetch "$ORIGIN"; then
  error "git fetch failed — check network/SSH access to '$ORIGIN'."
  exit 1
fi

if ! TARGET="$(git rev-parse --verify "$ORIGIN/$BRANCH")"; then
  error "Remote branch '$ORIGIN/$BRANCH' not found."
  exit 1
fi

CURRENT="$(git rev-parse HEAD)"

if [ "$CURRENT" = "$TARGET" ]; then
  info "Checkout already at $ORIGIN/$BRANCH ($(git log --oneline -1)). Nothing to do."
  exit 0
fi

# ── Record recovery point, then reset ───────────────────────────────────────
RECOVERY_REF="refs/voile-preupdate/$(date +%Y%m%d-%H%M%S)"
git update-ref "$RECOVERY_REF" "$CURRENT"
info "Pre-sync commit recorded in: $RECOVERY_REF ($CURRENT)"

if git merge-base --is-ancestor "$CURRENT" "$TARGET" 2>/dev/null; then
  info "Fast-forward update $(git rev-parse --short "$CURRENT") → $(git rev-parse --short "$TARGET")"
else
  warn "origin/$BRANCH history was REWRITTEN (expected after scripts/git_upstream.sh)."
  warn "$(git rev-parse --short "$CURRENT") → $(git rev-parse --short "$TARGET")"
fi

git reset --hard "$TARGET"
info "Now at $(git log --oneline -1)"

# Keep only the 5 most recent recovery refs
git for-each-ref --format='%(refname)' refs/voile-preupdate | \
  head -n -5 | xargs -r -n1 git update-ref -d

info "Recovery refs kept: git for-each-ref refs/voile-preupdate"
