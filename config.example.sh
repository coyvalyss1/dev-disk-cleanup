# Example dev-disk-cleanup settings. Copy to ~/.config/dev-disk-cleanup/config.sh
# (or point DEV_DISK_CLEANUP_CONFIG at your own file). Every setting is optional.

# Run tiers 2-3 when free space drops below this many GiB.
THRESHOLD_GB=50

# Keep Xcode DerivedData touched within this many days.
DERIVED_DATA_STALE_DAYS=14

# Project folders you build in Xcode yourself. When set, DerivedData for any
# other project (e.g. an agent's git worktree) is removed after 24h idle, 12h
# below the threshold. DerivedData whose project no longer exists always is.
DERIVED_DATA_PRIMARY_PROJECTS=(
  # "$HOME/code/MyApp"
)

# Delete ~/Downloads/*.dmg and *.xip during tier 2.
CLEAN_DOWNLOADED_INSTALLERS=false

# Extra "path|label" entries. Tier 1 runs every time; tier 2 only below threshold.
EXTRA_CACHE_TARGETS=(
  # "$HOME/Library/Caches/com.example.app|Example app cache"
)
EXTRA_BUILD_TARGETS=(
  # "$HOME/code/my-app/dist|my-app build output"
)

# Git repos whose finished linked worktrees tier 2 may remove: clean, already on
# the remote default branch, untouched for WORKTREE_IDLE_DAYS, not in use, and
# holding only rebuildable ignored files. Clean but unmerged ones are listed in
# $LOG_DIR/worktrees-to-review.txt for you to decide.
WORKTREE_REPOS=(
  # "$HOME/code/my-app"
)
# WORKTREE_IDLE_DAYS=7
# Also remove clean worktrees that are NOT merged, when a branch holds their
# commits (removing a worktree never deletes its branch).
# WORKTREE_INCLUDE_UNMERGED=false

# Free-space goal for every run. Below it after the tiers, a target pass
# removes agent builds idle TARGET_IDLE_HOURS and worktrees idle
# TARGET_WORKTREE_IDLE_DAYS (same safety checks), then shows a notification
# if the goal is still missed. 0 turns it off.
# TARGET_FREE_GB=20

# Simulators (not booted) idle this many days, judged by the last change in
# their folder; unused runtimes (~8 GiB, re-download from Xcode Settings);
# Xcode archives older than this many days (0 keeps every archive).
# SIMULATOR_STALE_DAYS=30
# SIMULATOR_RUNTIME_STALE_DAYS=60
# XCODE_ARCHIVE_STALE_DAYS=0

# Where the log goes.
# LOG_DIR="$HOME/Library/Logs/dev-disk-cleanup"

# Optional executable for AI chat retention, called as `backup` or `prune [--dry-run]`.
# It must delete only chats it has verified in its own archive; a nonzero exit
# marks the run partial.
# ARCHIVE_HOOK="$HOME/bin/my-chat-archive-hook.sh"
