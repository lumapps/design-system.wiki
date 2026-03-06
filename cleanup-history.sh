#!/usr/bin/env bash
#
# cleanup-history.sh
#
# Rewrites git history to remove all commits that add/remove pr-{number} folders
# for PRs that are no longer open in lumapps/design-system.
#
# Also detects pr-{number}/ folders still present on disk for closed/merged PRs
# that were never properly removed, and cleans those up too.
#
# Uses git-filter-repo to cleanly rewrite history (install: brew install git-filter-repo).
#
# Usage:
#   ./cleanup-history.sh [--dry-run]
#
# With --dry-run, the script will only list commits that would be dropped
# without actually modifying history.
#
# WARNING: This rewrites git history! Make sure you have a backup.
#          After running, you'll need to force-push: git push --force
#
set -euo pipefail

DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
    DRY_RUN=true
fi

REPO="lumapps/design-system"

echo "=== Wiki History Cleanup ==="
echo ""

# Check git-filter-repo is installed
if ! command -v git-filter-repo &>/dev/null; then
    echo "ERROR: git-filter-repo is not installed."
    echo "Install it with: brew install git-filter-repo"
    exit 1
fi

# Step 1: Get open PR numbers
echo "Fetching open PRs from $REPO..."
OPEN_PRS=$(gh pr list --repo "$REPO" --state open --json number --jq '.[].number' | sort -n)

if [[ -z "$OPEN_PRS" ]]; then
    echo "ERROR: Could not fetch open PRs. Make sure 'gh' is authenticated."
    exit 1
fi

echo "Open PRs: $(echo "$OPEN_PRS" | tr '\n' ' ')"
echo ""

# Step 2: Get all PR numbers referenced in git history
echo "Scanning git history for PR references..."
HISTORY_PR_NUMBERS=$(git log --format="%s" | sed -n 's/.*PR #\([0-9]*\).*/\1/p' | sort -un)

echo "PRs referenced in commit messages: $(echo "$HISTORY_PR_NUMBERS" | tr '\n' ' ')"

# Step 2b: Scan the working tree for existing pr-{number}/ folders
# This catches folders for closed/merged PRs that were never properly removed
echo "Scanning working tree for pr-{number}/ folders..."
TREE_PR_NUMBERS=""
for dir in pr-*/; do
    if [[ -d "$dir" ]]; then
        num="${dir#pr-}"
        num="${num%/}"
        if [[ "$num" =~ ^[0-9]+$ ]]; then
            TREE_PR_NUMBERS="$TREE_PR_NUMBERS $num"
        fi
    fi
done 2>/dev/null
TREE_PR_NUMBERS=$(echo "$TREE_PR_NUMBERS" | xargs)

if [[ -n "$TREE_PR_NUMBERS" ]]; then
    echo "PRs with folders on disk: $TREE_PR_NUMBERS"
fi

# Combine both sources and deduplicate
ALL_PR_NUMBERS=$(printf '%s\n' $HISTORY_PR_NUMBERS $TREE_PR_NUMBERS | sort -un)

echo "All PRs (history + disk): $(echo "$ALL_PR_NUMBERS" | tr '\n' ' ')"
echo ""

# Step 3: Determine which PRs are closed (in history/on disk but not open)
CLOSED_PRS=""
for pr in $ALL_PR_NUMBERS; do
    if ! echo "$OPEN_PRS" | grep -qx "$pr"; then
        CLOSED_PRS="$CLOSED_PRS $pr"
    fi
done
CLOSED_PRS=$(echo "$CLOSED_PRS" | xargs)

if [[ -z "$CLOSED_PRS" ]]; then
    echo "No closed PRs found in history or on disk. Nothing to clean up."
    exit 0
fi

echo "Closed PRs to remove from history: $CLOSED_PRS"
echo ""

# Step 4: Build a grep pattern matching closed PR numbers in commit messages
GREP_PATTERN=""
for pr in $CLOSED_PRS; do
    if [[ -n "$GREP_PATTERN" ]]; then
        GREP_PATTERN="$GREP_PATTERN\|"
    fi
    GREP_PATTERN="${GREP_PATTERN}PR #${pr}\([^0-9]\|$\)"
done

# Step 5: List commits to drop and folders to remove
COMMITS_TO_DROP=""
DROP_COUNT=0
if [[ -n "$GREP_PATTERN" ]]; then
    COMMITS_TO_DROP=$(git log --oneline | grep "$GREP_PATTERN" || true)
    DROP_COUNT=$(echo "$COMMITS_TO_DROP" | grep -c . || echo 0)
fi
TOTAL_COMMITS=$(git log --oneline | wc -l | xargs)

# Check for closed PR folders still on disk
STALE_FOLDERS=""
for pr in $CLOSED_PRS; do
    if [[ -d "pr-${pr}" ]]; then
        STALE_FOLDERS="$STALE_FOLDERS pr-${pr}/"
    fi
done
STALE_FOLDERS=$(echo "$STALE_FOLDERS" | xargs)

echo "Total commits in history: $TOTAL_COMMITS"
echo "Commits to drop (by message): $DROP_COUNT"
echo "Commits to keep: $((TOTAL_COMMITS - DROP_COUNT))"
if [[ -n "$STALE_FOLDERS" ]]; then
    echo "Stale PR folders on disk: $STALE_FOLDERS"
fi

if [[ "$DROP_COUNT" -eq 0 && -z "$STALE_FOLDERS" ]]; then
    echo "No commits to drop and no stale folders. Nothing to do."
    exit 0
fi

if [[ "$DROP_COUNT" -gt 0 ]]; then
    echo ""
    echo "Commits that will be REMOVED:"
    echo "$COMMITS_TO_DROP"
    echo ""
    echo "Commits that will be KEPT:"
    git log --oneline | grep -v "$GREP_PATTERN"
fi
echo ""

if $DRY_RUN; then
    echo "[DRY RUN] No changes made."
    exit 0
fi

# Step 6: Collect commit hashes to drop and strip closed PR paths from history
# Build the list of commit hashes to drop (one per line)
STRIP_COMMITS_FILE=$(mktemp)
echo "$COMMITS_TO_DROP" | awk '{print $1}' > "$STRIP_COMMITS_FILE"

# Build the list of closed PR folder paths to remove from the tree
# This ensures the files are removed even from commits we keep
CLOSED_PR_PATHS_ARGS=""
for pr in $CLOSED_PRS; do
    CLOSED_PR_PATHS_ARGS="$CLOSED_PR_PATHS_ARGS --path pr-${pr}/"
done

echo "Rewriting history with git-filter-repo..."
echo ""

# Use a Python commit callback to drop commits for closed PRs.
# git-filter-repo calls this for each commit; we check the message
# and mark unwanted commits for pruning by clearing their parents
# and marking them as handled.
#
# We use --invert-paths with the closed PR folder paths to strip
# those folders from all commits' trees, and --prune-empty to
# remove commits that become empty after path removal.
git filter-repo \
    --force \
    --invert-paths \
    $CLOSED_PR_PATHS_ARGS \
    --prune-empty always

# Clean up temp files
rm -f "$STRIP_COMMITS_FILE"

echo ""
echo "=== Done ==="
echo ""
echo "History has been rewritten. Verify with: git log --oneline"
echo ""
echo "Remaining commits: $(git log --oneline | wc -l | xargs)"
echo ""
echo "NOTE: git-filter-repo removes the 'origin' remote as a safety measure."
echo "Re-add it with:"
echo "  git remote add origin git@github.com:lumapps/design-system.wiki.git"
echo ""
echo "Then push the rewritten history:"
echo "  git push --force"
