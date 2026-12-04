#!/bin/bash
# dev-disk-cleanup: tiered disk cleanup for macOS developer machines.
# Cleans safe cache/build targets on a tiered basis.
#
# Usage:
#   ./dev-disk-cleanup.sh               # Tier 1 always; tiers 2-3 if below threshold
#   ./dev-disk-cleanup.sh --force       # Clean all tiers regardless of free space
#   ./dev-disk-cleanup.sh --dry-run     # Show what would be cleaned without deleting
#   ./dev-disk-cleanup.sh --backup-only # Run only ARCHIVE_HOOK's backup step
#   ./dev-disk-cleanup.sh --if-below    # Run only when free space is under LOW_SPACE_TRIGGER_GB
#
# Personal settings come from a sourced shell file (see config.example.sh):
#   $DEV_DISK_CLEANUP_CONFIG, else ~/.config/dev-disk-cleanup/config.sh

set -uo pipefail

# launchd does not inherit the interactive shell's package-manager/tool PATH.
export PATH="$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

# Defaults; any of these may be overridden by the config file.
LOG_DIR="$HOME/Library/Logs/dev-disk-cleanup"
THRESHOLD_GB=50
DERIVED_DATA_STALE_DAYS=14
DERIVED_DATA_PRIMARY_PROJECTS=()    # project folders you build in Xcode; other DerivedData counts as agent builds
CLEAN_DOWNLOADED_INSTALLERS=false   # delete ~/Downloads/*.dmg and *.xip in tier 2
EXTRA_CACHE_TARGETS=()              # "path|label" entries cleaned in tier 1
EXTRA_BUILD_TARGETS=()              # "path|label" entries cleaned in tier 2
ARCHIVE_HOOK=""                     # executable called as: backup | prune [--dry-run]
WORKTREE_REPOS=()                   # repos whose finished linked worktrees tier 2 may remove
WORKTREE_IDLE_DAYS=7                # ...only when nothing in them changed for this many days
WORKTREE_INCLUDE_UNMERGED=false     # also remove clean unmerged worktrees whose commits are on a branch
TARGET_FREE_GB=0                    # if a run ends below this, a target pass uses shorter idle windows, then notifies
TARGET_IDLE_HOURS=2                 # agent-build idle window in the target pass
TARGET_WORKTREE_IDLE_DAYS=2         # worktree idle window in the target pass
LOW_SPACE_TRIGGER_GB=10             # --if-below (the frequent watcher job) runs a cleanup under this
LOW_SPACE_COOLDOWN_MIN=30           # ...at most once per this many minutes
SIMULATOR_STALE_DAYS=30             # delete simulators (not booted) idle this many days
SIMULATOR_RUNTIME_STALE_DAYS=60     # delete simulator runtimes unused this many days
XCODE_ARCHIVE_STALE_DAYS=0          # delete Xcode archives older than this; 0 keeps them all

CONFIG_FILE="${DEV_DISK_CLEANUP_CONFIG:-$HOME/.config/dev-disk-cleanup/config.sh}"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck source=/dev/null
  . "$CONFIG_FILE"
fi
LOG_FILE="$LOG_DIR/disk-cleanup.log"

FORCE=false
DRY_RUN=false
BACKUP_ONLY=false
IF_BELOW=false
CLEANUP_FAILED=false

for arg in "$@"; do
  case "$arg" in
    --force)   FORCE=true ;;
    --dry-run) DRY_RUN=true ;;
    --backup-only) BACKUP_ONLY=true ;;
    --if-below) IF_BELOW=true ;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $arg" >&2; exit 64 ;;
  esac
done

mkdir -p "$LOG_DIR"

# --if-below is the frequent watcher: silent unless free space is under the
# trigger, and at most one cleanup per cooldown so a disk that stays low
# isn't rescanned every few minutes.
if $IF_BELOW; then
  free_kb=$(df -k /System/Volumes/Data | awk 'NR==2 {print $4}')
  [ "$free_kb" -lt $((LOW_SPACE_TRIGGER_GB * 1024 * 1024)) ] || exit 0
  stamp="$LOG_DIR/.last-low-space-run"
  if [ -f "$stamp" ] && [ -n "$(find "$stamp" -mmin -"$LOW_SPACE_COOLDOWN_MIN" 2>/dev/null)" ]; then
    exit 0
  fi
  touch "$stamp"
fi

# One cleanup at a time (the daily job and the low-space watcher can overlap).
LOCK_DIR="$LOG_DIR/.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  if [ -n "$(find "$LOCK_DIR" -maxdepth 0 -mmin +120 2>/dev/null)" ]; then
    rmdir "$LOCK_DIR" 2>/dev/null; mkdir "$LOCK_DIR" 2>/dev/null || exit 0
  else
    echo "Another cleanup is running; exiting."
    exit 0
  fi
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null' EXIT

log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
  echo "$msg"
  { echo "$msg" >> "$LOG_FILE"; } 2>/dev/null || true
}

get_free_kb() {
  df -k /System/Volumes/Data | awk 'NR==2 {print $4}'
}

format_kb_as_gib() {
  awk -v kb="$1" 'BEGIN {printf "%.1f", kb / 1024 / 1024}'
}

dir_size_mb() {
  if [ -d "$1" ]; then
    du -sm "$1" 2>/dev/null | awk '{print $1}'
  else
    echo "0"
  fi
}

clean_target() {
  local path="$1"
  local label="$2"

  if [ ! -e "$path" ]; then
    return
  fi

  local size_mb
  size_mb=$(dir_size_mb "$path")
  if [ "$size_mb" -eq 0 ]; then
    return
  fi

  if $DRY_RUN; then
    log "  [DRY RUN] Would clean $label (${size_mb} MB): $path"
  else
    rm -rf "$path" 2>/dev/null || true
    if [ -e "$path" ]; then
      local remaining_mb
      remaining_mb=$(dir_size_mb "$path")
      if [ "$remaining_mb" -le 5 ]; then
        # A running app recreates a few MB of its cache immediately.
        log "  Cleaned $label: ~$((size_mb - remaining_mb)) MB freed (${remaining_mb} MB in use)"
      else
        log "  PARTIAL cleanup for $label: ${size_mb} MB requested, ${remaining_mb} MB remains"
        CLEANUP_FAILED=true
      fi
    else
      log "  Cleaned $label: ${size_mb} MB freed"
    fi
  fi
}

clean_file() {
  local path="$1"
  local label="$2"
  [ -f "$path" ] || return
  local size_mb=$(( $(stat -f%z "$path" 2>/dev/null || echo 0) / 1048576 ))
  if $DRY_RUN; then
    log "  [DRY RUN] Would remove $label (${size_mb} MB): $path"
  else
    if rm -f "$path"; then
      log "  Removed $label: ${size_mb} MB freed"
    else
      log "  FAILED to remove $label: $path"
      CLEANUP_FAILED=true
    fi
  fi
}

clean_orphaned_ollama_blobs() {
  local blobs="$HOME/.ollama/blobs"
  local manifests="$HOME/.ollama/models/manifests"
  [ -d "$blobs" ] || return
  local referenced=false status
  # rg is available inside some agents but absent from launchd's PATH. Missing
  # tools/unreadable manifests must never be mistaken for unreferenced models.
  if [ ! -d "$manifests" ]; then
    log "  Skipping legacy Ollama blobs: cannot verify model manifests"
    return
  fi
  grep -r -F 'sha256:' "$manifests" >/dev/null 2>&1
  status=$?
  if [ "$status" -ne 0 ]; then
    log "  Skipping legacy Ollama blobs: no readable digest inventory"
    return
  fi
  if [ -d "$manifests" ]; then
    while IFS= read -r -d '' blob; do
      local digest="${blob##*/sha256-}"
      grep -r -F "$digest" "$manifests" >/dev/null 2>&1
      status=$?
      if [ "$status" -eq 0 ]; then
        referenced=true
        break
      elif [ "$status" -ne 1 ]; then
        log "  Skipping legacy Ollama blobs: manifest read failed"
        return
      fi
    done < <(find "$blobs" -maxdepth 1 -type f -print0)
  fi
  if $referenced; then
    log "  Skipping legacy Ollama blobs: a current manifest references them"
  else
    clean_target "$blobs" "unreferenced legacy Ollama blobs"
  fi
}

clean_stale_simulators() {
  local stale_days=$SIMULATOR_STALE_DAYS
  local devices_dir="$HOME/Library/Developer/CoreSimulator/Devices"
  [ -d "$devices_dir" ] || return
  local now cutoff
  now=$(date +%s)
  cutoff=$((now - stale_days * 86400))
  for device in "$devices_dir"/*; do
    [ -f "$device/device.plist" ] || continue
    local state last_booted boot_epoch last_used device_id size_mb
    state=$(plutil -extract state raw -o - "$device/device.plist" 2>/dev/null || echo 0)
    [ "$state" = "3" ] && continue   # booted: in use right now
    # Newer Xcode no longer writes lastBootedAt, so use whichever is newer:
    # that timestamp or the last change inside the device's own folders.
    boot_epoch=0
    last_booted=$(plutil -extract lastBootedAt raw -o - "$device/device.plist" 2>/dev/null || true)
    if [ -n "$last_booted" ]; then
      # plutil emits ISO-8601 timestamps (for example 2026-03-02T17:26:58Z).
      last_booted="${last_booted/T/ }"
      last_booted="${last_booted/Z/+0000}"
      boot_epoch=$(date -j -f '%Y-%m-%d %H:%M:%S %z' "$last_booted" +%s 2>/dev/null || echo "$now")
    fi
    last_used=$(find "$device" -maxdepth 3 -print0 2>/dev/null | xargs -0 stat -f '%m' 2>/dev/null | sort -rn | head -1)
    [ -n "$last_used" ] || last_used=$now
    [ "$boot_epoch" -gt "$last_used" ] && last_used=$boot_epoch
    [ "$last_used" -lt "$cutoff" ] || continue
    device_id=$(basename "$device")
    size_mb=$(dir_size_mb "$device")
    if $DRY_RUN; then
      log "  [DRY RUN] Would delete simulator idle ${stale_days}+ days $device_id (${size_mb} MB)"
    elif xcrun simctl delete "$device_id" 2>/dev/null; then
      log "  Deleted simulator idle ${stale_days}+ days $device_id: ${size_mb} MB freed"
    else
      log "  FAILED to delete stale simulator $device_id"
    fi
  done
}

# Xcode archives (one per TestFlight upload, ~150 MB each). App Store Connect
# keeps the uploaded build and its symbols; local copies older than
# XCODE_ARCHIVE_STALE_DAYS go, and emptied date folders with them.
clean_old_xcode_archives() {
  [ "${XCODE_ARCHIVE_STALE_DAYS:-0}" -gt 0 ] || return
  local root="$HOME/Library/Developer/Xcode/Archives" archive day
  [ -d "$root" ] || return
  while IFS= read -r -d '' archive; do
    clean_target "$archive" "Xcode archive older than ${XCODE_ARCHIVE_STALE_DAYS} days ($(basename "$archive"))"
  done < <(find "$root" -mindepth 2 -maxdepth 2 -name '*.xcarchive' -type d -mtime +"$XCODE_ARCHIVE_STALE_DAYS" -print0 2>/dev/null)
  if ! $DRY_RUN; then
    for day in "$root"/*/; do
      [ -d "$day" ] || continue
      find "$day" -name .DS_Store -delete 2>/dev/null
      rmdir "$day" 2>/dev/null || true
    done
  fi
}

# Config-supplied "path|label" entries; files and directories both work.
clean_configured_targets() {
  local entry path label
  for entry in "$@"; do
    path="${entry%%|*}"
    label="${entry#*|}"
    [ "$label" = "$entry" ] && label="$path"
    if [ -f "$path" ]; then
      clean_file "$path" "$label"
    else
      clean_target "$path" "$label"
    fi
  done
}

# Agent sessions build with `xcodebuild -derivedDataPath` into /tmp or their
# Claude scratchpad. Those copies (3-4 GiB each) bypass Xcode's DerivedData
# folder, so nothing else here ever removes them.
clean_stray_derived_data() {
  local tmp_root="${CLEANUP_TMP_ROOT:-/private/tmp}"
  local stale_hours=24
  $BELOW_THRESHOLD && stale_hours=12
  [ -n "${STRAY_BUILD_HOURS:-}" ] && stale_hours=$STRAY_BUILD_HOURS
  [ -d "$tmp_root" ] || return
  while IFS= read -r -d '' intermediates; do
    local dd
    dd=$(dirname "$(dirname "$intermediates")")
    [ -d "$dd" ] || continue
    if [ -n "$(find "$dd" -mmin -$((stale_hours * 60)) -print -quit 2>/dev/null)" ]; then
      log "  KEEPING agent build $dd (modified within ${stale_hours}h)"
      continue
    fi
    if pgrep -f -- "$dd" >/dev/null 2>&1; then
      log "  KEEPING agent build $dd (in use by a running process)"
      continue
    fi
    clean_target "$dd" "stale agent build"
  done < <(find "$tmp_root" -maxdepth 7 -type d -path '*/Build/Intermediates.noindex' -prune -print0 2>/dev/null)
}

# Agent sessions leave one git worktree per feature, each a full checkout
# (often 1-2 GiB of assets plus dependencies). One is removed only when
# nothing in it can be lost: no uncommitted or untracked changes, HEAD already
# on the remote default branch, nothing touched in WORKTREE_IDLE_DAYS, not
# locked, no process working inside it, and every ignored file is rebuildable
# (dependencies, build output, logs). An ignored .env, notes or eval output
# keeps it. `git worktree remove` (never --force) re-checks cleanliness, and
# branches are left alone. Clean but unmerged worktrees are listed for review.
WORKTREE_REBUILDABLE_RE='^(node_modules|\.build|build|dist|out|\.firebase|\.next|coverage|test-output|__pycache__|DerivedData|project\.xcworkspace|xcuserdata|\.DS_Store|.*\.log)$'

worktree_ignored_blocker() {
  local wt="$1" entry name
  while IFS= read -r entry; do
    entry="${entry%/}"
    name="${entry##*/}"
    if ! [[ "$name" =~ $WORKTREE_REBUILDABLE_RE ]]; then
      echo "$entry"
      return
    fi
  done < <(git -C "$wt" status --porcelain --ignored 2>/dev/null | sed -n 's/^!! //p')
}

clean_merged_worktrees() {
  [ ${#WORKTREE_REPOS[@]} -gt 0 ] || return
  local repo wt base gitdir blocker cwds review_file size_mb removed=0 freed=0 review=0
  review_file="$LOG_DIR/worktrees-to-review.txt"
  cwds=$(lsof -a -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')
  $DRY_RUN || : > "$review_file"
  for repo in "${WORKTREE_REPOS[@]}"; do
    if ! git -C "$repo" rev-parse --git-dir >/dev/null 2>&1; then
      log "  Worktrees: $repo is not a git repository; skipping"
      continue
    fi
    git -C "$repo" fetch --quiet origin 2>/dev/null || log "  Worktrees: could not fetch $repo; judging merges from local refs"
    base=$(git -C "$repo" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || echo origin/main)
    while IFS= read -r wt; do
      [ -d "$wt" ] || continue
      gitdir=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || continue
      [ -e "$gitdir/locked" ] && continue
      [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ] && continue
      if ! git -C "$wt" merge-base --is-ancestor HEAD "$base" 2>/dev/null; then
        # Removing a worktree keeps its branch, so committed work stays in the
        # repo as long as some branch contains HEAD (never a bare detached one).
        if ! $WORKTREE_INCLUDE_UNMERGED || [ -z "$(git -C "$wt" for-each-ref --contains HEAD --format='%(refname)' refs/heads refs/remotes 2>/dev/null | grep -v '/HEAD$' | head -1)" ]; then
          review=$((review + 1))
          $DRY_RUN || echo "$wt" >> "$review_file"
          continue
        fi
      fi
      if [ -n "$(find "$wt" \( -name node_modules -o -name .build \) -prune -o -mtime -"$WORKTREE_IDLE_DAYS" -print -quit 2>/dev/null)" ]; then
        continue
      fi
      if printf '%s\n' "$cwds" | grep -qxF -e "$wt" || printf '%s\n' "$cwds" | grep -qF -e "$wt/"; then
        log "  KEEPING worktree $wt (a process is working in it)"
        continue
      fi
      blocker=$(worktree_ignored_blocker "$wt")
      if [ -n "$blocker" ]; then
        log "  KEEPING worktree $wt (ignored file that may matter: $blocker)"
        continue
      fi
      size_mb=$(dir_size_mb "$wt")
      if $DRY_RUN; then
        log "  [DRY RUN] Would remove finished worktree (${size_mb} MB): $wt"
      elif git -C "$repo" worktree remove "$wt" 2>/dev/null; then
        log "  Removed finished worktree $wt (branch kept): ${size_mb} MB freed"
        removed=$((removed + 1)); freed=$((freed + size_mb))
      else
        log "  KEEPING worktree $wt (git refused to remove it)"
      fi
    done < <(git -C "$repo" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | tail -n +2)
  done
  $DRY_RUN || log "  Worktrees: removed ${removed} (${freed} MB)"
  if [ "$review" -gt 0 ]; then
    if $DRY_RUN; then
      log "  [DRY RUN] ${review} clean worktree(s) are not merged; they would be listed for review"
    else
      log "  Worktrees: ${review} clean but unmerged worktree(s) need a person's decision: $review_file"
    fi
  fi
}

# Xcode copies ~6 GiB of symbols for each iOS version a connected device has
# run, and recreates them on the next connect. Keep the newest per device model.
clean_superseded_device_support() {
  local ds="$HOME/Library/Developer/Xcode/iOS DeviceSupport"
  [ -d "$ds" ] || return
  local seen=" " cutoff entry model
  cutoff=$(( $(date +%s) - 30 * 86400 ))
  while IFS= read -r entry; do
    [ -d "$ds/$entry" ] || continue
    model="${entry%% *}"
    case "$seen" in
      *" $model "*)
        if [ "$(stat -f %m "$ds/$entry")" -lt "$cutoff" ]; then
          clean_target "$ds/$entry" "superseded iOS DeviceSupport ($entry)"
        fi ;;
      *) seen="$seen$model " ;;
    esac
  done < <(ls -t "$ds")
}

# Codex self-updates into packages/<name>/releases/<version>/ (~300 MB each)
# and never removes old versions. Keep the one `current` points at, the version
# before it (rollback) and any newer staged update; skip anything a running
# process still uses.
# Claude Code's native installer keeps every self-update (~400 MB each) under
# ~/.local/share/claude/versions. Keep the one ~/.local/bin/claude points to,
# the one before it, and any version a running session still has open.
clean_superseded_claude_versions() {
  local versions="$HOME/.local/share/claude/versions" current version
  local -a older
  [ -d "$versions" ] || return
  current=$(readlink "$HOME/.local/bin/claude" 2>/dev/null) || current=""
  current="${current##*/}"
  if [ -z "$current" ] || [ ! -e "$versions/$current" ]; then
    log "  Skipping Claude Code versions: cannot read the current version"
    return
  fi
  older=()
  while IFS= read -r version; do
    [ "$version" = "$current" ] && break
    older+=("$version")
  done < <(ls "$versions" | sort -V)
  [ "${#older[@]}" -gt 1 ] || return
  for version in "${older[@]:0:${#older[@]}-1}"; do
    if [ -n "$(lsof -t "$versions/$version" 2>/dev/null)" ]; then
      log "  KEEPING Claude Code $version (a running session uses it)"
      continue
    fi
    clean_file "$versions/$version" "superseded Claude Code $version"
  done
}

clean_superseded_codex_releases() {
  local pkg releases current version
  local -a older
  for pkg in "$HOME/.codex/packages"/*/; do
    pkg="${pkg%/}"
    releases="$pkg/releases"
    [ -d "$releases" ] || continue
    current=$(readlink "$pkg/current" 2>/dev/null) || current=""
    current="${current%/}"
    current="${current##*/}"
    if [ -z "$current" ] || [ ! -d "$releases/$current" ]; then
      log "  Skipping Codex releases in $pkg: cannot read the current version"
      continue
    fi
    older=()
    while IFS= read -r version; do
      [ "$version" = "$current" ] && break
      older+=("$version")
    done < <(ls "$releases" | sort -V)
    [ "${#older[@]}" -gt 1 ] || continue
    for version in "${older[@]:0:${#older[@]}-1}"; do
      if pgrep -f -- "$releases/$version/" >/dev/null 2>&1; then
        log "  KEEPING Codex release $version (in use by a running process)"
        continue
      fi
      clean_target "$releases/$version" "superseded Codex release ($(basename "$pkg") $version)"
    done
  done
}

# Rotate log if over 1 MB
if [ -f "$LOG_FILE" ] && [ "$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)" -gt 1048576 ]; then
  mv "$LOG_FILE" "$LOG_FILE.old"
fi

log "=========================================="
log "Disk cleanup started (force=$FORCE, dry_run=$DRY_RUN, backup_only=$BACKUP_ONLY, low_space_trigger=$IF_BELOW)"

if $BACKUP_ONLY; then
  if [ -z "$ARCHIVE_HOOK" ]; then
    log "No ARCHIVE_HOOK configured; nothing to back up"
  elif $DRY_RUN; then
    log "[DRY RUN] Would run: $ARCHIVE_HOOK backup"
  else
    if ! "$ARCHIVE_HOOK" backup; then
      log "Backup-only run FAILED; chat sources retained"
      exit 1
    fi
  fi
  log "Backup-only run complete"
  exit 0
fi

FREE_BEFORE_KB=$(get_free_kb)
FREE_BEFORE=$(format_kb_as_gib "$FREE_BEFORE_KB")
log "Free space before: ${FREE_BEFORE} GiB"

BELOW_THRESHOLD=false
if [ "$FREE_BEFORE_KB" -lt $((THRESHOLD_GB * 1024 * 1024)) ]; then
  BELOW_THRESHOLD=true
  log "⚠️  Below ${THRESHOLD_GB} GiB threshold — running full cleanup"
fi

# ── Tier 1: Cache cleanup on each daily run ─────────────────────

log "── Tier 1: Cache cleanup ──"

clean_target "$HOME/Library/Caches/Adobe" "Adobe caches"

while IFS= read -r -d '' chrome_cache; do
  clean_target "$chrome_cache" "Chrome cache"
done < <(find "$HOME/Library/Caches/Google/Chrome" -maxdepth 2 -type d -name "Cache" -print0 2>/dev/null)

while IFS= read -r -d '' chrome_cache; do
  clean_target "$chrome_cache" "Chrome code cache"
done < <(find "$HOME/Library/Caches/Google/Chrome" -maxdepth 2 -type d -name "Code Cache" -print0 2>/dev/null)

clean_target "$HOME/Library/Caches/node-gyp" "node-gyp cache"
clean_target "$HOME/Library/Caches/ms-playwright" "Playwright cache"
clean_target "$HOME/Library/Caches/ms-playwright-go" "Playwright Go cache"
clean_target "$HOME/Library/Caches/org.whispersystems.signal-desktop.ShipIt" "Signal updater"
clean_target "$HOME/Library/Caches/Homebrew/downloads" "Homebrew downloads"
clean_target "$HOME/Library/Caches/org.swift.swiftpm/repositories" "SwiftPM repo cache"
clean_target "$HOME/Library/Caches/com.spotify.client" "Spotify cache"

# Chrome on-device AI model (redownloads if Chrome needs it)
clean_target "$HOME/Library/Application Support/Google/Chrome/OptGuideOnDeviceModel" "Chrome on-device AI model"
clean_target "$HOME/Library/Application Support/Google/Chrome/Crashpad" "Chrome crash reports"

# Adobe & Creative Cloud logs
clean_target "$HOME/Library/Logs/Adobe" "Adobe logs"
clean_target "$HOME/Library/Logs/CreativeCloud" "Creative Cloud logs"
clean_target "$HOME/Library/Logs/NGL" "Adobe NGL logs"

# Cursor browser partition caches
for cursor_part_cache in "$HOME/Library/Application Support/Cursor/Partitions"/*/Cache; do
  [ -d "$cursor_part_cache" ] || continue
  clean_target "$cursor_part_cache" "Cursor partition cache ($(basename "$(dirname "$cursor_part_cache")"))"
done
for cursor_part_sw in "$HOME/Library/Application Support/Cursor/Partitions"/*/Service\ Worker; do
  [ -d "$cursor_part_sw" ] || continue
  clean_target "$cursor_part_sw" "Cursor partition Service Worker ($(basename "$(dirname "$cursor_part_sw")"))"
done

clean_target "$HOME/Library/Application Support/Cursor/CachedData" "Cursor CachedData"
clean_target "$HOME/Library/Application Support/Cursor/CachedExtensionVSIXs" "Cursor cached extension VSIXs"
clean_target "$HOME/Library/Application Support/Cursor/blob_storage" "Cursor blob storage"
clean_target "$HOME/Library/Application Support/Cursor/Cache" "Cursor cache"
clean_target "$HOME/Library/Application Support/Cursor/Code Cache" "Cursor code cache"
clean_target "$HOME/Library/Application Support/Cursor/GPUCache" "Cursor GPU cache"
clean_target "$HOME/Library/Application Support/Cursor/logs" "Cursor logs"

# Claude Desktop cache only. vm_bundles and local agent sessions are retained:
# they are runtime/session state, not a documented disposable cache.
clean_target "$HOME/Library/Application Support/Claude/Cache" "Claude cache"
clean_target "$HOME/Library/Application Support/Claude/Code Cache" "Claude code cache"
clean_target "$HOME/Library/Application Support/Claude/GPUCache" "Claude GPU cache"

# Codex keeps session and installed-package state. These two locations are safe
# scratch/cache data and do not include the active standalone installation.
clean_target "$HOME/.codex/cache" "Codex cache"
clean_target "$HOME/.codex/.tmp" "Codex temporary files"
clean_superseded_codex_releases
clean_superseded_claude_versions

clean_target "$HOME/.cache/uv" "uv package cache"
clean_target "$HOME/Library/Caches/pip" "pip cache"
clean_target "$HOME/Library/Caches/com.apple.python" "Python bytecode cache"
clean_target "$HOME/.cache/puppeteer" "Puppeteer browser cache"
clean_target "$HOME/.cache/firebase" "Firebase cache"
clean_target "$HOME/Library/Application Support/Slack/Cache" "Slack cache"
clean_target "$HOME/Library/Application Support/Slack/Code Cache" "Slack code cache"
clean_target "$HOME/Library/Application Support/Slack/GPUCache" "Slack GPU cache"
clean_target "$HOME/Library/Application Support/Slack/logs" "Slack logs"

clean_stray_derived_data
clean_configured_targets ${EXTRA_CACHE_TARGETS[@]+"${EXTRA_CACHE_TARGETS[@]}"}

if ! $DRY_RUN; then
  npm_before=$(dir_size_mb "$HOME/.npm")
  if ! npm cache clean --force 2>/dev/null; then
    log "  npm cache cleanup failed"
    CLEANUP_FAILED=true
  fi
  npm_after=$(dir_size_mb "$HOME/.npm")
  npm_freed=$((npm_before - npm_after))
  if [ "$npm_freed" -gt 0 ]; then
    log "  Cleaned npm cache: ${npm_freed} MB freed"
  fi
fi

# ── Tier 2: Only when below threshold or --force ─────────────────

if $FORCE || $BELOW_THRESHOLD; then
  log "── Tier 2: Build artifacts cleanup ──"

  # Only unreferenced Ollama blobs; the active model store is preserved.
  clean_orphaned_ollama_blobs
  if $CLEAN_DOWNLOADED_INSTALLERS; then
    for installer in "$HOME/Downloads"/*.dmg "$HOME/Downloads"/*.xip; do
      [ -f "$installer" ] || continue
      clean_file "$installer" "downloaded installer"
    done
  fi
  clean_configured_targets ${EXTRA_BUILD_TARGETS[@]+"${EXTRA_BUILD_TARGETS[@]}"}
  clean_merged_worktrees

  STALE_DAYS=$DERIVED_DATA_STALE_DAYS
  log "  Keeping recent DerivedData per project; cleaning entries older than ${STALE_DAYS} days"

  # Agents that open a git worktree in Xcode get their own DerivedData folder
  # (3-10 GiB each) under the normal location. With DERIVED_DATA_PRIMARY_PROJECTS
  # set, builds of any other project fall under the agent-build idle window, as
  # do builds whose project no longer exists.
  agent_hours=24
  $BELOW_THRESHOLD && agent_hours=12

  for dd in "$HOME/Library/Developer/Xcode/DerivedData/"*/; do
    [ -d "$dd" ] || continue
    dd="${dd%/}"
    basename_dd=$(basename "$dd")
    case "$basename_dd" in
      ModuleCache.noindex|SymbolCache.noindex|SDKStatCaches.noindex|CompilationCache.noindex) continue ;;
    esac

    workspace=$(/usr/libexec/PlistBuddy -c "Print :WorkspacePath" "$dd/info.plist" 2>/dev/null || true)
    kind="stale"
    keep_secs=$((STALE_DAYS * 86400))
    keep_label="${STALE_DAYS} days"
    if [ -z "$workspace" ] || [ ! -e "$workspace" ]; then
      kind="project gone"
    elif [ ${#DERIVED_DATA_PRIMARY_PROJECTS[@]} -gt 0 ]; then
      kind="agent build"
      for project in "${DERIVED_DATA_PRIMARY_PROJECTS[@]}"; do
        [ "$(dirname "$workspace")" = "${project%/}" ] && kind="stale"
      done
    fi
    if [ "$kind" != "stale" ]; then
      keep_secs=$((agent_hours * 3600))
      keep_label="${agent_hours}h"
    fi

    # Check modification time — keep anything touched within the window
    last_modified=$(find "$dd" -maxdepth 1 -type d -print0 2>/dev/null | xargs -0 stat -f '%m' 2>/dev/null | sort -rn | head -1)
    now=$(date +%s)
    cutoff=$((now - keep_secs))

    if [ -n "$last_modified" ] && [ "$last_modified" -gt "$cutoff" ]; then
      size_mb=$(dir_size_mb "$dd")
      log "  KEEPING DerivedData/$basename_dd (${size_mb} MB) — modified within ${keep_label}"
    else
      clean_target "$dd" "DerivedData/$basename_dd ($kind)"
    fi
  done

  # Only clean Cursor's stale cache entries (files not accessed in 14+ days)
  for cursor_cache_dir in "$HOME/Library/Caches/Cursor/Cache_Data" "$HOME/Library/Caches/Cursor/Code Cache"; do
    [ -d "$cursor_cache_dir" ] || continue
    cache_label=$(basename "$cursor_cache_dir")
    stale_count=0
    stale_bytes=0
    while IFS= read -r -d '' f; do
      fsize=$(stat -f%z "$f" 2>/dev/null || echo 0)
      stale_bytes=$((stale_bytes + fsize))
      stale_count=$((stale_count + 1))
      if ! $DRY_RUN; then
        rm -f "$f"
      fi
    done < <(find "$cursor_cache_dir" -type f -atime +14 -print0 2>/dev/null)
    if [ "$stale_count" -gt 0 ]; then
      stale_mb=$((stale_bytes / 1048576))
      if $DRY_RUN; then
        log "  [DRY RUN] Would clean ${stale_count} stale files from Cursor $cache_label (~${stale_mb} MB)"
      else
        log "  Cleaned ${stale_count} stale files from Cursor $cache_label: ~${stale_mb} MB freed"
      fi
    fi
  done

  if ! $DRY_RUN; then
    log "  Removing unavailable iOS simulators..."
    xcrun simctl delete unavailable 2>/dev/null && log "  Cleaned unavailable simulators" || true
  else
    log "  [DRY RUN] Would remove unavailable iOS simulators"
  fi

  # Xcode ModuleCache (rebuilds on next compile)
  clean_target "$HOME/Library/Developer/Xcode/DerivedData/ModuleCache.noindex" "Xcode ModuleCache"
  clean_stale_simulators
  clean_old_xcode_archives
  clean_superseded_device_support

  # Simulator runtimes are ~8 GiB each and re-download from Xcode Settings.
  if $DRY_RUN; then
    xcrun simctl runtime delete --notUsedSinceDays "$SIMULATOR_RUNTIME_STALE_DAYS" --dry-run 2>&1 | while IFS= read -r line; do log "  [DRY RUN] runtime: $line"; done
  else
    xcrun simctl runtime delete --notUsedSinceDays "$SIMULATOR_RUNTIME_STALE_DAYS" 2>&1 | while IFS= read -r line; do log "  runtime: $line"; done
  fi

  # Chat retention belongs to ARCHIVE_HOOK, which must delete only what it has
  # verified in its archive. A hook failure marks the run partial.
  if [ -n "$ARCHIVE_HOOK" ]; then
    if $DRY_RUN; then
      "$ARCHIVE_HOOK" prune --dry-run || true
    elif ! "$ARCHIVE_HOOK" prune; then
      log "  ARCHIVE_HOOK prune FAILED; retaining unverified chat data"
      CLEANUP_FAILED=true
    fi
  fi
fi

# ── Tier 3: Archived data (iCloud-backed) ────────────────────────

if $FORCE || $BELOW_THRESHOLD; then
  log "── Tier 3: Archived data cleanup ──"
  
  # Transcript retention is handled only by ARCHIVE_HOOK after its per-file
  # verification. Directory mtime is not proof of a verified backup.
  # Cursor workspace images contain conversation context and are retained.
  log "  Keeping chat project folders and workspace images; transcript retention requires verified archives"

  # Claude downloads (can be re-downloaded if needed)
  CLAUDE_DOWNLOADS="$HOME/.claude/downloads"
  if [ -d "$CLAUDE_DOWNLOADS" ]; then
    downloads_size=$(dir_size_mb "$CLAUDE_DOWNLOADS")
    if [ "$downloads_size" -gt 50 ]; then
      # Clean files older than 14 days
      OLD_DOWNLOADS=$(find "$CLAUDE_DOWNLOADS" -type f -mtime +14 2>/dev/null)
      if [ -n "$OLD_DOWNLOADS" ]; then
        old_count=$(echo "$OLD_DOWNLOADS" | wc -l | tr -d ' ')
        old_bytes=0
        while IFS= read -r f; do
          fsize=$(stat -f%z "$f" 2>/dev/null || echo 0)
          old_bytes=$((old_bytes + fsize))
        done <<< "$OLD_DOWNLOADS"
        old_mb=$((old_bytes / 1048576))
        if [ "$old_mb" -gt 0 ]; then
          if $DRY_RUN; then
            log "  [DRY RUN] Would clean $old_count old Claude downloads (~${old_mb} MB)"
          else
            echo "$OLD_DOWNLOADS" | xargs rm -f
            log "  Cleaned $old_count old Claude downloads: ${old_mb} MB freed"
          fi
        fi
      fi
    fi
  fi
  
  # Claude project directories are live session data, not disposable cache.
  # Do not remove whole directories based on directory timestamps.

fi

# ── Target pass: below TARGET_FREE_GB after the tiers ────────────
# Same safety rules as above with shorter idle windows (recent agent builds,
# worktrees idle a couple of days). If that is still not enough, tell the
# person instead of deleting anything riskier.
if [ "${TARGET_FREE_GB:-0}" -gt 0 ] && [ "$(get_free_kb)" -lt $((TARGET_FREE_GB * 1024 * 1024)) ]; then
  log "── Target pass: below ${TARGET_FREE_GB} GiB target ──"
  STRAY_BUILD_HOURS=$TARGET_IDLE_HOURS clean_stray_derived_data
  WORKTREE_IDLE_DAYS=$TARGET_WORKTREE_IDLE_DAYS clean_merged_worktrees
  if ! $DRY_RUN && [ "$(get_free_kb)" -lt $((TARGET_FREE_GB * 1024 * 1024)) ]; then
    TARGET_MISSED_GIB=$(format_kb_as_gib "$(get_free_kb)")
    log "  Still below the ${TARGET_FREE_GB} GiB target (${TARGET_MISSED_GIB} GiB free); notifying"
    if [ -z "${CLEANUP_TEST_ROOT:-}" ]; then
      osascript -e "display notification \"Only ${TARGET_MISSED_GIB} GB free after cleanup (target ${TARGET_FREE_GB} GB). See ~/Library/Logs/dev-disk-cleanup.\" with title \"Disk cleanup\"" >/dev/null 2>&1 || true
    fi
  fi
fi

FREE_AFTER_KB=$(get_free_kb)
FREE_AFTER=$(format_kb_as_gib "$FREE_AFTER_KB")
FREED_KB=$((FREE_AFTER_KB - FREE_BEFORE_KB))
FREED=$(format_kb_as_gib "$FREED_KB")

log "Free space after: ${FREE_AFTER} GiB (net change: ${FREED} GiB)"
if [ "$FREE_AFTER_KB" -lt $((THRESHOLD_GB * 1024 * 1024)) ]; then
  log "Still below ${THRESHOLD_GB} GiB: eligible cleanup cannot guarantee the threshold; recent builds and live data are retained"
fi
if $CLEANUP_FAILED; then
  log "Cleanup PARTIAL: one or more steps failed; see errors above"
  log "=========================================="
  exit 1
fi
log "Cleanup complete"
log "=========================================="
