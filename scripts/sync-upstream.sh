#!/usr/bin/env bash
set -euo pipefail

UPSTREAM_REPO="pingdotgg/t3code"
UPSTREAM_URL="git@github.com:pingdotgg/t3code.git"
STACK_BRANCH="maria/redesign/6-workspace-panes"
STACK_TOP_PR="28845"
UPSTREAM_MAIN="main"
BASE_REF="refs/sync/upstream-base"
SHALLOW_ANCHOR_DATE="2026-11-15T00:00:00Z"

PUSH=false
DRY_RUN=false
FORCE_REBASE=false
TARGET_OVERRIDE=""
LOCAL_BRANCH="main"
EXPLICIT_OLD_BASE=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Sync this fork with Maria's redesign stack ($STACK_BRANCH) on $UPSTREAM_REPO,
or automatically switch to upstream/$UPSTREAM_MAIN once PR #$STACK_TOP_PR is merged.

Options:
  --push              Push the updated branch (and $BASE_REF) to origin after syncing
  --dry-run           Fetch upstream and show the planned sync action without making changes
  --rebase            Replay fork commits onto upstream tip (git rebase --onto) instead of merging
  --target <branch>   Override target upstream branch (e.g. main or $STACK_BRANCH)
  --branch <name>     Local branch to sync (default: main)
  --old-base <sha>    Explicit previous upstream base commit SHA
  -h, --help          Show this help message and exit
EOF
}

die() {
  printf 'error: %s\n' "$1" >&2
  exit 1
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --push)
      PUSH=true
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --rebase)
      FORCE_REBASE=true
      shift
      ;;
    --target)
      [ "$#" -ge 2 ] || die "--target requires a branch name"
      TARGET_OVERRIDE="$2"
      shift 2
      ;;
    --branch)
      [ "$#" -ge 2 ] || die "--branch requires a branch name"
      LOCAL_BRANCH="$2"
      shift 2
      ;;
    --old-base)
      [ "$#" -ge 2 ] || die "--old-base requires a commit SHA"
      EXPLICIT_OLD_BASE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'error: unknown option: %s\n\n' "$1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

GIT_DIR="$(git rev-parse --git-dir)"
if [ -e "$GIT_DIR/MERGE_HEAD" ] || [ -d "$GIT_DIR/rebase-merge" ] || [ -d "$GIT_DIR/rebase-apply" ]; then
  die "an in-progress merge or rebase was detected; finish or abort it first"
fi

if ! git diff --quiet || ! git diff --cached --quiet; then
  die "working tree or index has uncommitted changes; commit or stash them first"
fi

CURRENT_BRANCH="$(git symbolic-ref --short -q HEAD || true)"
if [ "$CURRENT_BRANCH" != "$LOCAL_BRANCH" ]; then
  if [ -n "$CURRENT_BRANCH" ]; then
    die "currently on '$CURRENT_BRANCH', expected '$LOCAL_BRANCH' (run 'git checkout $LOCAL_BRANCH' or pass --branch $CURRENT_BRANCH)"
  else
    die "HEAD is detached; checkout '$LOCAL_BRANCH' first (run 'git checkout $LOCAL_BRANCH')"
  fi
fi

# Self-bootstrap upstream remote and local sync config on fresh clones.
if ! git remote get-url upstream >/dev/null 2>&1; then
  printf 'Configuring upstream remote (%s)...\n' "$UPSTREAM_URL"
  git remote add upstream "$UPSTREAM_URL"
  git remote set-url --push upstream DISABLED
  git config remote.upstream.fetch "+refs/heads/$UPSTREAM_MAIN:refs/remotes/upstream/$UPSTREAM_MAIN"
  git config --add remote.upstream.fetch "+refs/heads/$STACK_BRANCH:refs/remotes/upstream/$STACK_BRANCH"
  git config remote.upstream.tagOpt --no-tags
  git config rerere.enabled true
  git config rerere.autoupdate true
  git config alias.sync-upstream '!scripts/sync-upstream.sh'
fi

if ! git rev-parse --verify --quiet "$BASE_REF" >/dev/null 2>&1; then
  git fetch origin "$BASE_REF:$BASE_REF" >/dev/null 2>&1 || true
fi

if [ -n "$TARGET_OVERRIDE" ]; then
  TARGET_BRANCH="$TARGET_OVERRIDE"
else
  STACK_LS="$(git ls-remote --heads upstream "$STACK_BRANCH")"
  if [ -z "$STACK_LS" ]; then
    printf 'Upstream branch %s is no longer present; switching target to upstream/%s.\n' "$STACK_BRANCH" "$UPSTREAM_MAIN"
    TARGET_BRANCH="$UPSTREAM_MAIN"
  else
    PR_STATE=""
    if command -v gh >/dev/null 2>&1; then
      PR_STATE="$(gh pr view "$STACK_TOP_PR" --repo "$UPSTREAM_REPO" --json state --jq .state 2>/dev/null || true)"
    fi
    if [ "$PR_STATE" = "MERGED" ]; then
      printf 'Upstream PR #%s has merged into %s; switching target to upstream/%s.\n' "$STACK_TOP_PR" "$UPSTREAM_MAIN" "$UPSTREAM_MAIN"
      TARGET_BRANCH="$UPSTREAM_MAIN"
    else
      TARGET_BRANCH="$STACK_BRANCH"
    fi
  fi
fi

MAIN_REFSPEC="+refs/heads/$UPSTREAM_MAIN:refs/remotes/upstream/$UPSTREAM_MAIN"
TARGET_REFSPEC="+refs/heads/$TARGET_BRANCH:refs/remotes/upstream/$TARGET_BRANCH"

printf 'Fetching upstream/%s...\n' "$TARGET_BRANCH"
if [ "$TARGET_BRANCH" = "$UPSTREAM_MAIN" ]; then
  git fetch --no-tags upstream "$MAIN_REFSPEC"
else
  git fetch --no-tags upstream "$MAIN_REFSPEC" "$TARGET_REFSPEC"
fi

SAVED_BASE=""
if [ -z "$EXPLICIT_OLD_BASE" ]; then
  SAVED_BASE="$(git rev-parse --verify --quiet "${BASE_REF}^{commit}" || true)"
fi

if [ -f "$GIT_DIR/shallow" ]; then
  NEED_SHALLOW_FIX=false
  if ! git merge-base HEAD "refs/remotes/upstream/$TARGET_BRANCH" >/dev/null 2>&1; then
    if [ -n "$EXPLICIT_OLD_BASE" ]; then
      if ! git merge-base --is-ancestor "$EXPLICIT_OLD_BASE" HEAD 2>/dev/null; then
        NEED_SHALLOW_FIX=true
      fi
    elif [ -z "$SAVED_BASE" ] || ! git merge-base --is-ancestor "$SAVED_BASE" HEAD 2>/dev/null; then
      NEED_SHALLOW_FIX=true
    fi
  fi

  if [ "$NEED_SHALLOW_FIX" = "true" ]; then
    printf 'Shallow clone detected without common history; deepening origin and fetching upstream since %s...\n' "$SHALLOW_ANCHOR_DATE"
    git fetch --deepen=50 origin "$LOCAL_BRANCH" 2>/dev/null || true
    if [ "$TARGET_BRANCH" = "$UPSTREAM_MAIN" ]; then
      git fetch --no-tags --shallow-since="$SHALLOW_ANCHOR_DATE" upstream "$MAIN_REFSPEC"
    else
      git fetch --no-tags --shallow-since="$SHALLOW_ANCHOR_DATE" upstream "$MAIN_REFSPEC" "$TARGET_REFSPEC"
    fi
  fi
fi

NEW_TIP="$(git rev-parse "refs/remotes/upstream/$TARGET_BRANCH")"
OLD_BASE=""

if [ -n "$EXPLICIT_OLD_BASE" ]; then
  OLD_BASE="$(git rev-parse --verify "${EXPLICIT_OLD_BASE}^{commit}")" || die "invalid --old-base commit: $EXPLICIT_OLD_BASE"
elif [ -n "$SAVED_BASE" ] && git merge-base --is-ancestor "$SAVED_BASE" HEAD 2>/dev/null; then
  OLD_BASE="$SAVED_BASE"
else
  OLD_BASE="$(git merge-base HEAD "$NEW_TIP" 2>/dev/null || true)"
fi

HEAD_SHA="$(git rev-parse HEAD)"
HEAD_SHORT="$(git rev-parse --short HEAD)"
NEW_TIP_SHORT="$(git rev-parse --short "$NEW_TIP")"
OLD_BASE_SHORT="none"
if [ -n "$OLD_BASE" ]; then
  OLD_BASE_SHORT="$(git rev-parse --short "$OLD_BASE")"
fi

printf 'Local branch : %s (%s)\n' "$LOCAL_BRANCH" "$HEAD_SHORT"
printf 'Upstream ref : upstream/%s (%s)\n' "$TARGET_BRANCH" "$NEW_TIP_SHORT"
if [ "$TARGET_BRANCH" = "$STACK_BRANCH" ] && git rev-parse --verify --quiet "refs/remotes/upstream/$UPSTREAM_MAIN" >/dev/null 2>&1; then
  UPSTREAM_MAIN_TIP="$(git rev-parse "refs/remotes/upstream/$UPSTREAM_MAIN")"
  if git merge-base "$NEW_TIP" "$UPSTREAM_MAIN_TIP" >/dev/null 2>&1; then
    BEHIND_MAIN="$(git rev-list --count "$NEW_TIP..$UPSTREAM_MAIN_TIP")"
    printf 'Stack status : %s commit(s) behind upstream/%s\n' "$BEHIND_MAIN" "$UPSTREAM_MAIN"
  fi
fi

if git merge-base --is-ancestor "$NEW_TIP" HEAD 2>/dev/null; then
  printf 'Already up to date with upstream/%s (%s).\n' "$TARGET_BRANCH" "$NEW_TIP_SHORT"
  if [ "$DRY_RUN" = "false" ]; then
    if [ -z "$SAVED_BASE" ] || { [ "$SAVED_BASE" != "$NEW_TIP" ] && git merge-base --is-ancestor "$SAVED_BASE" "$NEW_TIP" 2>/dev/null; }; then
      git update-ref "$BASE_REF" "$NEW_TIP"
    fi
    if [ "$PUSH" = "true" ]; then
      if git rev-parse --verify --quiet "refs/remotes/origin/$LOCAL_BRANCH" >/dev/null 2>&1; then
        if ! git merge-base --is-ancestor "refs/remotes/origin/$LOCAL_BRANCH" HEAD 2>/dev/null; then
          printf "Note: %s has diverged from origin/%s; push manually with 'git push --force-with-lease origin %s'.\n" "$LOCAL_BRANCH" "$LOCAL_BRANCH" "$LOCAL_BRANCH"
        else
          AHEAD_ORIGIN="$(git rev-list --count "refs/remotes/origin/$LOCAL_BRANCH..HEAD")"
          if [ "$AHEAD_ORIGIN" -gt 0 ]; then
            git push origin "$LOCAL_BRANCH"
            git push --force origin "$BASE_REF:$BASE_REF" >/dev/null 2>&1 || true
          fi
        fi
      else
        git push origin "$LOCAL_BRANCH"
        git push --force origin "$BASE_REF:$BASE_REF" >/dev/null 2>&1 || true
      fi
    fi
  fi
  exit 0
fi

MODE=""
NEEDS_FORCE_PUSH=false
FORK_COMMITS=0

if [ "$FORCE_REBASE" = "false" ] && [ -n "$OLD_BASE" ] && git merge-base --is-ancestor "$OLD_BASE" "$NEW_TIP" 2>/dev/null; then
  FORK_COMMITS="$(git rev-list --no-merges --count "$OLD_BASE..HEAD")"
  if [ "$HEAD_SHA" = "$OLD_BASE" ]; then
    MODE="ff-only"
  else
    MODE="merge"
  fi
else
  if [ -z "$OLD_BASE" ]; then
    die "could not determine previous upstream base; re-run with --old-base <sha>"
  fi
  FORK_COMMITS="$(git rev-list --no-merges --count "$OLD_BASE..HEAD")"
  if [ "$FORK_COMMITS" = "0" ]; then
    MODE="reset"
  else
    MODE="rebase"
  fi
  NEEDS_FORCE_PUSH=true
fi

printf 'Planned mode : %s (old base: %s -> new tip: %s, fork commits: %s, force-push: %s)\n' \
  "$MODE" "$OLD_BASE_SHORT" "$NEW_TIP_SHORT" "$FORK_COMMITS" "$NEEDS_FORCE_PUSH"

if [ "$DRY_RUN" = "true" ]; then
  printf '[dry-run] No changes made.\n'
  exit 0
fi

BEFORE_HEAD="$HEAD_SHA"

case "$MODE" in
  ff-only)
    git merge --ff-only "$NEW_TIP"
    ;;
  merge)
    if ! git merge --no-edit -m "Merge upstream/$TARGET_BRANCH into $LOCAL_BRANCH" "$NEW_TIP"; then
      printf '\nMerge conflicts occurred. Resolve them, then run:\n' >&2
      printf '  git add <resolved-files>\n' >&2
      printf '  git merge --continue\n' >&2
      printf '  git update-ref %s %s\n' "$BASE_REF" "$NEW_TIP" >&2
      printf 'Or abort with:\n' >&2
      printf '  git merge --abort\n' >&2
      exit 1
    fi
    ;;
  reset)
    git reset --hard "$NEW_TIP"
    ;;
  rebase)
    if ! git rebase --onto "$NEW_TIP" "$OLD_BASE"; then
      printf '\nRebase conflicts occurred. Resolve them, then run:\n' >&2
      printf '  git add <resolved-files>\n' >&2
      printf '  git rebase --continue\n' >&2
      printf '  git update-ref %s %s\n' "$BASE_REF" "$NEW_TIP" >&2
      printf 'Or abort with:\n' >&2
      printf '  git rebase --abort\n' >&2
      exit 1
    fi
    ;;
esac

git update-ref "$BASE_REF" "$NEW_TIP"

if ! git diff --quiet "$BEFORE_HEAD" HEAD -- pnpm-lock.yaml pnpm-workspace.yaml patches 2>/dev/null; then
  printf "\nNote: dependencies or patches changed — run 'vp i' (or 'pnpm install') before building or running tests.\n"
fi

if [ "$PUSH" = "true" ]; then
  if [ "$NEEDS_FORCE_PUSH" = "true" ]; then
    git push --force-with-lease origin "$LOCAL_BRANCH"
  else
    git push origin "$LOCAL_BRANCH"
  fi
  if ! git push --force origin "$BASE_REF:$BASE_REF" >/dev/null 2>&1; then
    printf 'Warning: could not push %s to origin (local tracking ref is still updated).\n' "$BASE_REF"
  fi
else
  printf '\nTo push these updates to origin, run:\n'
  if [ "$NEEDS_FORCE_PUSH" = "true" ]; then
    printf '  git push --force-with-lease origin %s\n' "$LOCAL_BRANCH"
  else
    printf '  git push origin %s\n' "$LOCAL_BRANCH"
  fi
  printf '  git push --force origin %s:%s\n' "$BASE_REF" "$BASE_REF"
fi
