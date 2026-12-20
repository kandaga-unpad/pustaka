#!/bin/bash
# git_upstream.sh — Sync pustaka with upstream voile
#
# Strategy: pustaka follows upstream/main exactly, plus a small set of fork
# delta commits (currently: the voile_locker_luggage dependency from hex.pm
# instead of the dev path dep used in the origin repo).
#
# Instead of merging (which breaks whenever upstream rewrites history and
# produces self-vs-self conflicts), this script:
#   1. Fetches upstream/main
#   2. Saves the fork's delta commits (upstream/main..main) as patches
#   3. Resets main to upstream/main (a backup branch keeps it recoverable)
#   4. Re-applies the delta commits with git am
#      - mix.lock conflicts are auto-resolved to upstream's lock + mix deps.get
#   5. Force-pushes to origin
#
# Usage: bash scripts/git_upstream.sh
#        Set DRY_RUN=1 to preview without touching anything.

set -euo pipefail

UPSTREAM_REMOTE="upstream"
UPSTREAM_BRANCH="main"
ORIGIN_REMOTE="origin"
LOCAL_BRANCH="main"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()    { echo -e "${GREEN}[INFO]${NC}  $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
error()   { echo -e "${RED}[ERROR]${NC} $1"; }
section() { echo -e "\n${CYAN}==> $1${NC}"; }

DRY_RUN="${DRY_RUN:-0}"
run() {
  if [ "$DRY_RUN" = "1" ]; then
    info "[dry-run] $*"
  else
    "$@"
  fi
}

# ── 0. Ensure we are in the repo root ───────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$(dirname "$SCRIPT_DIR")"

section "Preflight checks"

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [ "$CURRENT_BRANCH" != "$LOCAL_BRANCH" ]; then
  error "Expected branch '$LOCAL_BRANCH', currently on '$CURRENT_BRANCH'."
  error "Switch to main first: git checkout main"
  exit 1
fi
info "On branch: $LOCAL_BRANCH ✓"

if ! git diff --quiet || ! git diff --cached --quiet; then
  error "Working tree has uncommitted changes. Commit or stash them first."
  git status --short
  exit 1
fi
info "Working tree is clean ✓"

if ! git remote get-url "$UPSTREAM_REMOTE" > /dev/null 2>&1; then
  error "Remote '$UPSTREAM_REMOTE' not found."
  error "Add it with: git remote add upstream git@github.com:curatorian/voile.git"
  exit 1
fi
info "Remote '$UPSTREAM_REMOTE' exists ✓"

# ── 1. Fetch upstream ────────────────────────────────────────────────────────
section "Fetching upstream (voile)"

OLD_UPSTREAM="$(git rev-parse "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH" 2>/dev/null || echo '')"
git fetch "$UPSTREAM_REMOTE"
NEW_UPSTREAM="$(git rev-parse "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH")"

if [ -n "$OLD_UPSTREAM" ] && [ "$OLD_UPSTREAM" != "$NEW_UPSTREAM" ] \
   && ! git merge-base --is-ancestor "$OLD_UPSTREAM" "$NEW_UPSTREAM" 2>/dev/null; then
  warn "upstream/main was FORCE-UPDATED ($OLD_UPSTREAM → $NEW_UPSTREAM)."
  warn "History was rewritten upstream — merge-based syncs would produce"
  warn "self-vs-self conflicts. This script resets instead, so that's fine."
fi

NEW_COMMITS=$(git rev-list --count "$LOCAL_BRANCH..$NEW_UPSTREAM")
if [ "$NEW_COMMITS" -eq 0 ]; then
  info "Already up to date with upstream. Nothing to do."
  exit 0
fi
info "$NEW_COMMITS new upstream commit(s) not in main:"
git log --oneline "$LOCAL_BRANCH..$NEW_UPSTREAM"

# ── 2. Save the fork's delta commits as patches ─────────────────────────────
section "Saving fork delta commits"

DELTA_COUNT=$(git rev-list --count "$NEW_UPSTREAM..$LOCAL_BRANCH")
if [ "$DELTA_COUNT" -eq 0 ]; then
  error "No delta commits found ($UPSTREAM_REMOTE/$UPSTREAM_BRANCH..$LOCAL_BRANCH is empty)."
  error "Nothing to preserve — this would make main identical to upstream."
  error "If that's intentional, run: git reset --hard $UPSTREAM_REMOTE/$UPSTREAM_BRANCH"
  exit 1
fi
info "$DELTA_COUNT fork delta commit(s) to preserve:"
git log --oneline "$NEW_UPSTREAM..$LOCAL_BRANCH"

PATCH_DIR="$(mktemp -d)"
trap 'rm -rf "$PATCH_DIR"' EXIT
git format-patch "$NEW_UPSTREAM..$LOCAL_BRANCH" -o "$PATCH_DIR" > /dev/null
info "Patches saved to $PATCH_DIR (auto-removed on exit)"

# ── 3. Reset to upstream ────────────────────────────────────────────────────
section "Resetting main to $UPSTREAM_REMOTE/$UPSTREAM_BRANCH"

BACKUP_BRANCH="main-backup-$(date +%Y%m%d-%H%M%S)"
run git branch "$BACKUP_BRANCH"
info "Backup branch created: $BACKUP_BRANCH"

run git reset --hard "$NEW_UPSTREAM"
info "main is now at $(git log --oneline -1)"

# ── 4. Re-apply delta commits ───────────────────────────────────────────────
section "Re-applying fork delta commits"

AM_FAILED=0
if [ "$DRY_RUN" != "1" ]; then
  if ! git am -3 "$PATCH_DIR"/*.patch > /dev/null 2>&1; then
    CONFLICTS=$(git diff --name-only --diff-filter=U || true)
    warn "git am conflicted on: $CONFLICTS"

    if [ -n "$CONFLICTS" ] && [ -z "$(echo "$CONFLICTS" | grep -v '^mix\.lock$')" ]; then
      # mix.lock only — take upstream's lock and regenerate the missing entry
      warn "Resolving mix.lock to upstream and regenerating with mix deps.get…"
      git checkout --theirs mix.lock 2>/dev/null || git checkout "$NEW_UPSTREAM" -- mix.lock
      git add mix.lock
      git am --continue --no-edit > /dev/null 2>&1 || git -c core.editor=true am --continue > /dev/null
      info "Delta re-applied with mix.lock resolved to upstream + mix deps.get."
      mix deps.get > /dev/null 2>&1 || warn "mix deps.get failed — run it manually to reconcile mix.lock."
      if ! git diff --quiet -- mix.lock; then
        git add mix.lock
        git commit --amend --no-edit > /dev/null
      fi
    else
      error "Unresolvable conflicts outside mix.lock: $CONFLICTS"
      error "Restoring main from backup branch $BACKUP_BRANCH…"
      git am --abort 2>/dev/null || true
      git reset --hard "$BACKUP_BRANCH"
      error "Nothing changed. Resolve the delta manually, then re-run."
      exit 1
    fi
  fi
fi
info "Delta re-applied: $(git log --oneline "$NEW_UPSTREAM..$LOCAL_BRANCH" | head -5)"

# ── 5. Push to origin ───────────────────────────────────────────────────────
section "Pushing to origin (pustaka)"

run git fetch "$ORIGIN_REMOTE"
run git push --force-with-lease "$ORIGIN_REMOTE" "$LOCAL_BRANCH"
info "Pushed to $ORIGIN_REMOTE/$LOCAL_BRANCH (force-with-lease) ✓"

section "Done"
info "pustaka = upstream voile + $DELTA_COUNT fork delta commit(s)."
info "Backup branch kept: $BACKUP_BRANCH — delete it once you're confident:"
info "  git branch -D $BACKUP_BRANCH"

# Prod servers track origin/main; a force-push rewrites history there too.
# The Podman update scripts do a plain 'git pull', so on the server run:
#   git fetch origin && git reset --hard origin/main
# before ./scripts/update_full.sh (documented in docs/deployment/ci-deploy.md).
