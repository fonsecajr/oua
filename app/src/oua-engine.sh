#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# oua-engine.sh — OUA (Offload Unused Apps) for macOS
# Embedded engine inside OUA.app/Contents/Resources/oua-engine.sh
#
# Offloads eligible macOS apps to iCloud Drive, replacing each .app in
# /Applications with a lightweight clickable placeholder (< 200 KB) preserving
# the original icon and name. Clicking the placeholder downloads, restores
# (with code signatures preserved via ditto), and launches the app on demand.
# ==============================================================================

STATE_DIR="$HOME/Library/Application Support/OUA"
REGISTRY="$STATE_DIR/archived-registry.tsv"
ELIGIBLE_LIST="$STATE_DIR/eligible-apps.txt"
SETTINGS_FILE="$STATE_DIR/settings.env"
NEEDS_APPROVAL_FILE="$STATE_DIR/needs-approval.txt"
PLIST_BUDDY="/usr/libexec/PlistBuddy"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
ENGINE_DIR="$(cd "$(dirname "$0")" && pwd)"
ICON_MAKER="$ENGINE_DIR/oua-icon-maker"
CLOUD_OVERLAY="$ENGINE_DIR/oua-cloud-overlay.png"

mkdir -p "$STATE_DIR"
touch "$REGISTRY" "$ELIGIBLE_LIST" "$SETTINGS_FILE"

# Load user settings
DEFAULT_AUTO_DAYS=90
ICLOUD_CUSTOM_BASE=""
if [[ -f "$SETTINGS_FILE" ]]; then
  _cfg_days="$(awk -F'=' '/^AUTO_OFFLOAD_DAYS=/{gsub(/[^0-9]/, "", $2); print $2}' "$SETTINGS_FILE" 2>/dev/null | tail -n 1 || true)"
  [[ -n "$_cfg_days" ]] && DEFAULT_AUTO_DAYS="$_cfg_days"
  _cfg_base="$(awk -F'=' '/^ICLOUD_CUSTOM_BASE=/{sub(/^[^=]*=/, ""); gsub(/^["'\'']|["'\'']$/, ""); print}' "$SETTINGS_FILE" 2>/dev/null | tail -n 1 || true)"
  [[ -n "$_cfg_base" ]] && ICLOUD_CUSTOM_BASE="$_cfg_base"
fi

ICLOUD_ROOT="$HOME/Library/Mobile Documents/com~apple~CloudDocs"
if [[ -n "$ICLOUD_CUSTOM_BASE" ]]; then
  ICLOUD_BASE="$ICLOUD_ROOT/$ICLOUD_CUSTOM_BASE"
else
  MAC_NAME="$(scutil --get ComputerName 2>/dev/null || hostname -s 2>/dev/null || echo "My Mac")"
  MAC_NAME="$(printf '%s' "$MAC_NAME" | tr '/:' '--')"
  ICLOUD_BASE="$ICLOUD_ROOT/OUA/$MAC_NAME"
fi
ICLOUD_APP_DIR="$ICLOUD_BASE/APP"

ensure_icloud_ready() {
  if [[ ! -d "$ICLOUD_ROOT" ]]; then
    echo "Error: iCloud Drive is not enabled on this Mac. Enable iCloud Drive in System Settings -> Apple Account -> iCloud." >&2
    return 1
  fi
  mkdir -p "$ICLOUD_APP_DIR"
}

_CLEANUP_FILES=()
cleanup_all() {
  if [[ ${#_CLEANUP_FILES[@]} -gt 0 ]]; then
    local item
    for item in "${_CLEANUP_FILES[@]}"; do
      rm -rf "$item" 2>/dev/null || true
    done
  fi
}
trap cleanup_all EXIT

usage() {
  cat <<'EOF'
Usage: oua-engine.sh <command> [options]

Commands:
  candidates [--days N]           List eligible apps idle for N+ days (read-only)
  auto [--days N] [--dry-run]     Automatically offload eligible apps idle for N+ days
  archive <AppNameOrPath>         Offload a specific app now and create its placeholder
  archive-batch <App1> [App2...]  Offload multiple apps in a queue (at most 1 admin prompt)
  restore <AppName>               Restore an archived app from iCloud Drive
  cleanup-app <BundleID> <Name>   Clean safe recreatable caches after archiving
  list                            List currently archived apps and disk space saved
  evict                           Request iCloud eviction (brctl evict) on synced archives
EOF
}

is_stub() {
  local app_path="$1"
  [[ -f "$app_path/Contents/Resources/archived-meta.env" ]]
}

is_protected_system_app() {
  local app_path="$1"
  local app_name
  app_name="$(basename "$app_path")"
  local lower
  lower="$(printf '%s' "$app_name" | tr '[:upper:]' '[:lower:]')"

  case "$app_path" in
    /System/*|/Applications/Utilities/*)
      return 0
      ;;
  esac

  case "$lower" in
    safari.app|oua.app|app\ store.app|automator.app|books.app|calculator.app|calendar.app|chess.app|clock.app|contacts.app|dictionary.app|facetime.app|findmy.app|font\ book.app|freeform.app|home.app|image\ capture.app|image\ playground.app|journal.app|launchpad.app|mail.app|maps.app|messages.app|mission\ control.app|music.app|news.app|notes.app|passwords.app|photo\ booth.app|photos.app|podcasts.app|preview.app|quicktime\ player.app|reminders.app|shortcuts.app|siri.app|stickies.app|stocks.app|system\ settings.app|textedit.app|time\ machine.app|tips.app|tv.app|voice\ memos.app|weather.app)
      return 0
      ;;
  esac
  return 1
}

is_eligible() {
  local app_name="$1"
  local base_no_ext="${app_name%.app}"
  grep -Fxiq "$app_name" "$ELIGIBLE_LIST" 2>/dev/null || grep -Fxiq "$base_no_ext" "$ELIGIBLE_LIST" 2>/dev/null
}

ensure_eligible_entry() {
  local app_name="$1"
  if ! is_eligible "$app_name"; then
    printf '%s\n' "$app_name" >> "$ELIGIBLE_LIST"
  fi
}

is_running() {
  local app_path="$1"
  pgrep -f "$app_path/Contents/" >/dev/null 2>&1 || pgrep -f "$app_path/WrappedBundle/" >/dev/null 2>&1
}

get_app_info_plist() {
  local app_path="$1"
  if [[ -f "$app_path/Contents/Info.plist" ]]; then
    printf '%s' "$app_path/Contents/Info.plist"
  elif [[ -f "$app_path/WrappedBundle/Info.plist" ]]; then
    printf '%s' "$app_path/WrappedBundle/Info.plist"
  fi
}

get_plist_val() {
  local plist="$1"
  local key="$2"
  [[ -n "$plist" && -f "$plist" ]] || return 0
  "$PLIST_BUDDY" -c "Print :${key}" "$plist" 2>/dev/null || true
}

sanitize_id() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9.-]/-/g'
}

get_last_activity_epoch() {
  local app_path="$1"
  local raw=""
  raw="$(mdls -raw -name kMDItemLastUsedDate "$app_path" 2>/dev/null || true)"
  if [[ -n "$raw" && "$raw" != "(null)" ]]; then
    date -j -f "%Y-%m-%d %H:%M:%S %z" "$raw" "+%s" 2>/dev/null || stat -f "%m" "$app_path"
    return 0
  fi

  local mtime_epoch added_raw added_epoch
  mtime_epoch="$(stat -f "%m" "$app_path")"
  added_raw="$(mdls -raw -name kMDItemDateAdded "$app_path" 2>/dev/null || true)"
  if [[ -n "$added_raw" && "$added_raw" != "(null)" ]]; then
    added_epoch="$(date -j -f "%Y-%m-%d %H:%M:%S %z" "$added_raw" "+%s" 2>/dev/null || echo "$mtime_epoch")"
    if [[ "$added_epoch" -lt "$mtime_epoch" ]]; then
      echo "$added_epoch"
      return 0
    fi
  fi
  echo "$mtime_epoch"
}

get_last_used_label() {
  local app_path="$1"
  local raw=""
  raw="$(mdls -raw -name kMDItemLastUsedDate "$app_path" 2>/dev/null || true)"
  if [[ -n "$raw" && "$raw" != "(null)" ]]; then
    printf 'last used %s' "${raw%% *}"
  else
    printf 'never opened'
  fi
}

register_archived_app() {
  local app_name="$1"
  local bundle_id="$2"
  local cloud_zip="$3"
  local size_mb="$4"
  local now_iso
  now_iso="$(date '+%Y-%m-%dT%H:%M:%S')"

  local tmp_reg
  tmp_reg="$(mktemp /tmp/oua-reg.XXXXXX)"
  awk -F'\t' -v name="$app_name" '$1 != name' "$REGISTRY" > "$tmp_reg" || true
  printf '%s\t%s\t%s\t%s\t%s\n' "$app_name" "$bundle_id" "$cloud_zip" "$size_mb" "$now_iso" >> "$tmp_reg"
  mv "$tmp_reg" "$REGISTRY"
}

unregister_archived_app() {
  local app_name="$1"
  local tmp_reg
  tmp_reg="$(mktemp /tmp/oua-reg.XXXXXX)"
  awk -F'\t' -v name="$app_name" '$1 != name' "$REGISTRY" > "$tmp_reg" || true
  mv "$tmp_reg" "$REGISTRY"
}

# Cleans ONLY safe recreatable caches (never user settings/projects/logins)
clean_safe_app_caches() {
  local bundle_id="$1"
  local app_base="$2"
  local freed_kb=0

  local c
  if [[ -n "$bundle_id" ]]; then
    for c in \
      "$HOME/Library/Caches/$bundle_id" \
      "$HOME/Library/Caches/${bundle_id}.ShipIt" \
      "$HOME/Library/Saved Application State/${bundle_id}.savedState"; do
      if [[ -e "$c" ]]; then
        local kb
        kb="$(du -sk "$c" 2>/dev/null | awk '{print $1}' || echo 0)"
        rm -rf "$c" 2>/dev/null || true
        freed_kb=$((freed_kb + kb))
      fi
    done
  fi

  local sup_dir="$HOME/Library/Application Support/$app_base"
  if [[ -d "$sup_dir" ]]; then
    local sub
    for sub in "Cache" "Cache.noindex" "Code Cache" "GPUCache" "DawnCache" "GraphiteDawnCache" "ShaderCache" "Crashpad/completed"; do
      if [[ -d "$sup_dir/$sub" ]]; then
        local kb
        kb="$(du -sk "$sup_dir/$sub" 2>/dev/null | awk '{print $1}' || echo 0)"
        find "$sup_dir/$sub" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
        freed_kb=$((freed_kb + kb))
      fi
    done
  fi

  if [[ "$freed_kb" -ge 1024 ]]; then
    awk -v k="$freed_kb" 'BEGIN { printf "Caches cleaned: %.1f MB\n", k/1024 }'
  elif [[ "$freed_kb" -gt 0 ]]; then
    printf 'Caches cleaned: %d KB\n' "$freed_kb"
  fi
}

build_placeholder_stub() {
  local orig_app="$1"
  local stub_dir="$2"
  local cloud_zip="$3"

  local app_name
  app_name="$(basename "$orig_app")"
  local base_name="${app_name%.app}"
  local orig_plist
  orig_plist="$(get_app_info_plist "$orig_app")"

  local orig_bundle_id orig_display_name orig_icon_file
  orig_bundle_id="$(get_plist_val "$orig_plist" "CFBundleIdentifier")"
  orig_display_name="$(get_plist_val "$orig_plist" "CFBundleDisplayName")"
  [[ -z "$orig_display_name" ]] && orig_display_name="$(get_plist_val "$orig_plist" "CFBundleName")"
  [[ -z "$orig_display_name" ]] && orig_display_name="$base_name"
  orig_icon_file="$(get_plist_val "$orig_plist" "CFBundleIconFile")"

  local stub_bundle_id="com.oua.stub.$(sanitize_id "$base_name")"

  mkdir -p "$stub_dir/Contents/MacOS" "$stub_dir/Contents/Resources"

  local copied_icon=""
  if [[ -x "$ICON_MAKER" && -f "$CLOUD_OVERLAY" ]]; then
    if "$ICON_MAKER" "$orig_app" "$CLOUD_OVERLAY" "$stub_dir/Contents/Resources/PlaceholderIcon.icns" >/dev/null 2>&1; then
      copied_icon="PlaceholderIcon.icns"
      touch "$stub_dir/Contents/Resources/.oua-masked-v1"
    fi
  fi

  if [[ -z "$copied_icon" && -n "$orig_icon_file" ]]; then
    local icon_candidate="$orig_app/Contents/Resources/$orig_icon_file"
    if [[ ! -f "$icon_candidate" && -f "${icon_candidate}.icns" ]]; then
      icon_candidate="${icon_candidate}.icns"
    fi
    if [[ -f "$icon_candidate" ]]; then
      cp "$icon_candidate" "$stub_dir/Contents/Resources/"
      copied_icon="$(basename "$icon_candidate")"
    fi
  fi
  if [[ -z "$copied_icon" ]]; then
    local first_icns=""
    first_icns="$(find "$orig_app/Contents/Resources" -maxdepth 1 -name "*.icns" -type f 2>/dev/null | head -n 1 || true)"
    if [[ -n "$first_icns" ]]; then
      cp "$first_icns" "$stub_dir/Contents/Resources/"
      copied_icon="$(basename "$first_icns")"
    fi
  fi

  cat > "$stub_dir/Contents/Resources/archived-meta.env" <<EOF
APP_NAME=$(printf '%q' "$app_name")
APP_PATH=$(printf '%q' "$orig_app")
ORIG_BUNDLE_ID=$(printf '%q' "$orig_bundle_id")
CLOUD_ZIP=$(printf '%q' "$cloud_zip")
ARCHIVED_AT=$(printf '%q' "$(date '+%Y-%m-%dT%H:%M:%S')")
REGISTRY=$(printf '%q' "$REGISTRY")
EOF

  cat > "$stub_dir/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>launcher</string>
  <key>CFBundleIdentifier</key>
  <string>${stub_bundle_id}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${orig_display_name}</string>
  <key>CFBundleDisplayName</key>
  <string>${orig_display_name}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
EOF
  if [[ -n "$copied_icon" ]]; then
    cat >> "$stub_dir/Contents/Info.plist" <<EOF
  <key>CFBundleIconFile</key>
  <string>${copied_icon}</string>
EOF
  fi
  cat >> "$stub_dir/Contents/Info.plist" <<'EOF'
</dict>
</plist>
EOF

  cat > "$stub_dir/Contents/MacOS/launcher" <<'LAUNCHER'
#!/usr/bin/env bash
set -euo pipefail

SELF_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$SELF_DIR/Resources/archived-meta.env"

notify() {
  local msg="$1"
  /usr/bin/osascript -e "display notification \"$msg\" with title \"OUA — Offload Unused Apps\"" >/dev/null 2>&1 || true
}

alert_error() {
  local msg="$1"
  /usr/bin/osascript -e "display alert \"Failed to restore $APP_NAME\" message \"$msg\" as critical" >/dev/null 2>&1 || true
}

ZIP_DIR="$(dirname "$CLOUD_ZIP")"
ZIP_BASE="$(basename "$CLOUD_ZIP")"
ICLOUD_STUB="$ZIP_DIR/.${ZIP_BASE}.icloud"

if [[ ! -f "$CLOUD_ZIP" && ! -f "$ICLOUD_STUB" ]]; then
  alert_error "Archive not found in iCloud Drive:\n$CLOUD_ZIP\n\nPlease make sure iCloud Drive is synced."
  exit 1
fi

notify "Downloading $APP_NAME from iCloud Drive..."

/usr/bin/brctl download "$CLOUD_ZIP" >/dev/null 2>&1 || true
if [[ -f "$ICLOUD_STUB" ]]; then
  /usr/bin/brctl download "$ICLOUD_STUB" >/dev/null 2>&1 || true
fi

MAX_WAIT=900
ELAPSED=0
while true; do
  if [[ -f "$CLOUD_ZIP" && ! -f "$ICLOUD_STUB" ]]; then
    BLOCKS="$(stat -f '%b' "$CLOUD_ZIP" 2>/dev/null || echo 0)"
    if [[ "$BLOCKS" -gt 0 ]]; then
      break
    fi
  fi
  if [[ "$ELAPSED" -ge "$MAX_WAIT" ]]; then
    alert_error "Timed out waiting for $APP_NAME to download from iCloud Drive. Check your internet connection and try again."
    exit 1
  fi
  sleep 2
  ELAPSED=$((ELAPSED + 2))
done

notify "Restoring $APP_NAME to /Applications..."

TMP_RESTORE="$(mktemp -d /tmp/oua-restore.XXXXXX)"
cleanup() { rm -rf "$TMP_RESTORE"; }
trap cleanup EXIT

if ! /usr/bin/ditto -x -k "$CLOUD_ZIP" "$TMP_RESTORE"; then
  alert_error "Failed to extract $CLOUD_ZIP."
  exit 1
fi

RESTORED_APP="$TMP_RESTORE/$APP_NAME"
if [[ ! -d "$RESTORED_APP" ]]; then
  RESTORED_APP="$(find "$TMP_RESTORE" -maxdepth 2 -name "*.app" -type d | head -n 1 || true)"
fi
if [[ -z "$RESTORED_APP" || ! -d "$RESTORED_APP" ]]; then
  alert_error "No .app bundle found inside the restored archive."
  exit 1
fi

BACKUP_STUB="$TMP_RESTORE/stub-backup.app"
if mv "$APP_PATH" "$BACKUP_STUB" 2>/dev/null && mv "$RESTORED_APP" "$APP_PATH" 2>/dev/null; then
  :
else
  [[ -d "$BACKUP_STUB" && ! -d "$APP_PATH" ]] && mv "$BACKUP_STUB" "$APP_PATH" 2>/dev/null || true
  /usr/bin/osascript -e "do shell script \"rm -rf '$APP_PATH' && mv '$RESTORED_APP' '$APP_PATH'\" with administrator privileges" || {
    alert_error "Administrator permission is required to restore $APP_NAME into /Applications."
    exit 1
  }
fi

if [[ -f "$REGISTRY" ]]; then
  TMP_REG="$(mktemp /tmp/oua-reg.XXXXXX)"
  awk -F'\t' -v name="$APP_NAME" '$1 != name' "$REGISTRY" > "$TMP_REG" || true
  mv "$TMP_REG" "$REGISTRY"
fi

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_PATH" >/dev/null 2>&1 || true
/usr/bin/brctl evict "$CLOUD_ZIP" >/dev/null 2>&1 || true

notify "$APP_NAME restored! Launching..."
/usr/bin/open "$APP_PATH"
LAUNCHER

  chmod +x "$stub_dir/Contents/MacOS/launcher"
  codesign --force --deep --sign - "$stub_dir" >/dev/null 2>&1 || true
}

resolve_app_path() {
  local input="$1"
  if [[ -d "$input" ]]; then
    printf '%s' "${input%/}"
    return 0
  fi
  local candidate="/Applications/${input%.app}.app"
  if [[ -d "$candidate" ]]; then
    printf '%s' "$candidate"
    return 0
  fi
  return 1
}

# Prints the admin command that swaps one app for its placeholder.
# The original is set aside first and only removed after the placeholder is in place.
admin_swap_cmd() {
  printf '{ mv %q %q && mv %q %q; } && { chown -R %q:staff %q; rm -rf %q; } || { [ -d %q ] && [ ! -e %q ] && mv %q %q; }\n' \
    "$1" "$3" "$2" "$1" "$4" "$1" "$3" "$3" "$1" "$3" "$1"
}

# The iCloud copy may be deleted only while the original app is still in place.
discard_zip_if_original_intact() {
  if [[ -d "$1" ]] && ! is_stub "$1"; then
    rm -f "$2" 2>/dev/null || true
  else
    echo "WARNING: kept the iCloud copy because the original is missing: $2" >&2
  fi
}

mark_needs_approval() {
  local app_name="$1"
  touch "$NEEDS_APPROVAL_FILE"
  if ! grep -Fxq "$app_name" "$NEEDS_APPROVAL_FILE" 2>/dev/null; then
    printf '%s\n' "$app_name" >> "$NEEDS_APPROVAL_FILE"
  fi
}

# True when the background pass cannot swap this app without an admin prompt.
# Checked BEFORE compressing, so a blocked app is not zipped and uploaded again every hour.
needs_admin_to_swap() {
  [[ ! -w "$1" ]] || grep -Fxq "$(basename "$1")" "$NEEDS_APPROVAL_FILE" 2>/dev/null
}

clear_needs_approval() {
  local app_name="$1"
  [[ -f "$NEEDS_APPROVAL_FILE" ]] || return 0
  local tmp_na
  tmp_na="$(mktemp /tmp/oua-na.XXXXXX)"
  grep -Fxv "$app_name" "$NEEDS_APPROVAL_FILE" > "$tmp_na" 2>/dev/null || true
  mv -f "$tmp_na" "$NEEDS_APPROVAL_FILE"
}

# Validates archive integrity before moving to iCloud or touching the original app.
# Uses native /usr/bin/unzip -tq, with a Zip64 fallback for >4 GB archives.
verify_zip_archive() {
  local zip_file="$1"
  [[ -s "$zip_file" ]] || return 1
  if /usr/bin/unzip -tq "$zip_file" >/dev/null 2>&1; then
    return 0
  fi
  local zsize
  zsize="$(stat -f '%z' "$zip_file" 2>/dev/null || echo 0)"
  if [[ "$zsize" -ge 4000000000 ]] && command -v /usr/bin/python3 >/dev/null 2>&1; then
    /usr/bin/python3 -c 'import sys, zipfile; z=zipfile.ZipFile(sys.argv[1]); sys.exit(0 if z.testzip() is None else 1)' "$zip_file" >/dev/null 2>&1
    return $?
  fi
  return 1
}

cmd_archive() {
  ensure_icloud_ready || return 1
  local raw_target="$1"
  local allow_admin="${2:-true}"
  local app_path
  if ! app_path="$(resolve_app_path "$raw_target")"; then
    echo "Error: application not found: $raw_target" >&2
    return 1
  fi

  local app_name
  app_name="$(basename "$app_path")"

  if is_protected_system_app "$app_path"; then
    echo "Error: $app_name is a protected System app and cannot be archived." >&2
    return 1
  fi

  if is_stub "$app_path"; then
    echo "Notice: $app_name is already archived."
    return 0
  fi

  if is_running "$app_path"; then
    echo "Error: $app_name is currently running. Please quit the app before archiving." >&2
    return 1
  fi

  if [[ "$allow_admin" != "true" ]] && needs_admin_to_swap "$app_path"; then
    mark_needs_approval "$app_name"
    echo "Notice: skipping $app_name in background mode (requires admin permission)." >&2
    return 1
  fi

  local app_size_mb free_mb
  app_size_mb="$(du -sm "$app_path" | awk '{print $1}')"
  free_mb="$(df -m /System/Volumes/Data | awk 'NR==2 {print $4}')"

  if [[ "$free_mb" -lt $((app_size_mb + 2048)) ]]; then
    echo "Error: insufficient free space (${free_mb} MB available) to archive $app_name (${app_size_mb} MB) with a 2 GB safety buffer." >&2
    return 1
  fi

  local orig_plist orig_bundle_id
  orig_plist="$(get_app_info_plist "$app_path")"
  orig_bundle_id="$(get_plist_val "$orig_plist" "CFBundleIdentifier")"
  local cloud_zip="$ICLOUD_APP_DIR/${app_name}.zip"
  local tmp_zip
  tmp_zip="$(mktemp /tmp/oua-zip.XXXXXX)"
  rm -f "$tmp_zip"
  local tmp_stub_root
  tmp_stub_root="$(mktemp -d /tmp/oua-stub.XXXXXX)"
  _CLEANUP_FILES+=("$tmp_zip" "$tmp_stub_root")

  echo "Archiving $app_name (${app_size_mb} MB)..."
  if ! /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app_path" "$tmp_zip"; then
    rm -f "$tmp_zip"
    echo "Error: failed to compress $app_name." >&2
    return 1
  fi
  if ! verify_zip_archive "$tmp_zip"; then
    rm -f "$tmp_zip"
    echo "Error: archive integrity check failed for $app_name; original untouched." >&2
    return 1
  fi
  mv -f "$tmp_zip" "$cloud_zip"

  local new_stub="$tmp_stub_root/$app_name"
  build_placeholder_stub "$app_path" "$new_stub" "$cloud_zip"

  local orig_backup="$tmp_stub_root/orig-backup.app"
  if mv "$app_path" "$orig_backup" 2>/dev/null && mv "$new_stub" "$app_path" 2>/dev/null; then
    rm -rf "$orig_backup" 2>/dev/null || true
  else
    [[ -d "$orig_backup" && ! -d "$app_path" ]] && mv "$orig_backup" "$app_path" 2>/dev/null || true
    if [[ "$allow_admin" == "true" ]]; then
      echo "Requesting administrator permission for $app_name..."
      local admin_script="$tmp_stub_root/admin-swap.sh"
      admin_swap_cmd "$app_path" "$new_stub" "$tmp_stub_root/admin-backup.app" "$(id -un)" > "$admin_script"
      /usr/bin/osascript -e "do shell script \"/bin/bash '$admin_script'\" with administrator privileges" >/dev/null 2>&1 || true
      if ! is_stub "$app_path"; then
        discard_zip_if_original_intact "$app_path" "$cloud_zip"
        echo "Cancelled or missing permission to replace $app_path." >&2
        return 1
      fi
    else
      discard_zip_if_original_intact "$app_path" "$cloud_zip"
      mark_needs_approval "$app_name"
      echo "Notice: skipping $app_name in background mode (requires admin permission)." >&2
      return 1
    fi
  fi

  clear_needs_approval "$app_name"
  ensure_eligible_entry "$app_name"
  register_archived_app "$app_name" "$orig_bundle_id" "$cloud_zip" "$app_size_mb"
  "$LSREGISTER" -f "$app_path" >/dev/null 2>&1 || true
  clean_safe_app_caches "$orig_bundle_id" "${app_name%.app}" || true
  /usr/bin/brctl evict "$cloud_zip" >/dev/null 2>&1 || true

  echo "Archived successfully: $app_name (~${app_size_mb} MB offloaded)."
}

cmd_archive_batch() {
  ensure_icloud_ready || return 1
  local total="$#"
  local idx=0
  local archived_ok=0
  local skipped=0

  local batch_stage
  batch_stage="$(mktemp -d /tmp/oua-batch.XXXXXX)"
  _CLEANUP_FILES+=("$batch_stage")

  local pending_names=()
  local pending_paths=()
  local pending_stubs=()
  local pending_zips=()
  local pending_bids=()
  local pending_sizes=()

  local raw_target
  for raw_target in "$@"; do
    idx=$((idx + 1))
    local app_path
    if ! app_path="$(resolve_app_path "$raw_target")"; then
      echo "[$idx/$total] Skipped (not found): $raw_target"
      skipped=$((skipped + 1))
      continue
    fi

    local app_name
    app_name="$(basename "$app_path")"

    if is_protected_system_app "$app_path"; then
      echo "[$idx/$total] Skipped (System app): $app_name"
      skipped=$((skipped + 1))
      continue
    fi

    if is_stub "$app_path"; then
      echo "[$idx/$total] Already archived: $app_name"
      continue
    fi

    if is_running "$app_path"; then
      echo "[$idx/$total] Skipped (running): $app_name — quit the app before archiving."
      skipped=$((skipped + 1))
      continue
    fi

    local app_size_mb free_mb
    app_size_mb="$(du -sm "$app_path" | awk '{print $1}')"
    free_mb="$(df -m /System/Volumes/Data | awk 'NR==2 {print $4}')"
    if [[ "$free_mb" -lt $((app_size_mb + 2048)) ]]; then
      echo "[$idx/$total] Skipped (low disk space): $app_name (${app_size_mb} MB)"
      skipped=$((skipped + 1))
      continue
    fi

    echo "[$idx/$total] Archiving $app_name (${app_size_mb} MB)..."
    local orig_plist orig_bundle_id cloud_zip tmp_zip item_stage new_stub orig_backup
    orig_plist="$(get_app_info_plist "$app_path")"
    orig_bundle_id="$(get_plist_val "$orig_plist" "CFBundleIdentifier")"
    cloud_zip="$ICLOUD_APP_DIR/${app_name}.zip"
    tmp_zip="$batch_stage/zip-${idx}.zip"
    item_stage="$batch_stage/item-${idx}"
    mkdir -p "$item_stage"
    new_stub="$item_stage/$app_name"
    orig_backup="$item_stage/orig-backup.app"

    if ! /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app_path" "$tmp_zip"; then
      echo "[$idx/$total] Failed to compress $app_name. Skipping."
      rm -f "$tmp_zip"
      skipped=$((skipped + 1))
      continue
    fi

    if ! verify_zip_archive "$tmp_zip"; then
      echo "[$idx/$total] Archive integrity check failed for $app_name. Skipping."
      rm -f "$tmp_zip"
      skipped=$((skipped + 1))
      continue
    fi

    mv -f "$tmp_zip" "$cloud_zip"
    build_placeholder_stub "$app_path" "$new_stub" "$cloud_zip"

    if mv "$app_path" "$orig_backup" 2>/dev/null && mv "$new_stub" "$app_path" 2>/dev/null; then
      rm -rf "$orig_backup" 2>/dev/null || true
      clear_needs_approval "$app_name"
      ensure_eligible_entry "$app_name"
      register_archived_app "$app_name" "$orig_bundle_id" "$cloud_zip" "$app_size_mb"
      "$LSREGISTER" -f "$app_path" >/dev/null 2>&1 || true
      clean_safe_app_caches "$orig_bundle_id" "${app_name%.app}" >/dev/null 2>&1 || true
      /usr/bin/brctl evict "$cloud_zip" >/dev/null 2>&1 || true
      archived_ok=$((archived_ok + 1))
      echo "[$idx/$total] Archived: $app_name (${app_size_mb} MB)"
    else
      [[ -d "$orig_backup" && ! -d "$app_path" ]] && mv "$orig_backup" "$app_path" 2>/dev/null || true
      echo "[$idx/$total] Queued $app_name for single admin approval..."
      pending_names+=("$app_name")
      pending_paths+=("$app_path")
      pending_stubs+=("$new_stub")
      pending_zips+=("$cloud_zip")
      pending_bids+=("$orig_bundle_id")
      pending_sizes+=("$app_size_mb")
    fi
  done

  if [[ ${#pending_names[@]} -gt 0 ]]; then
    local admin_script="$batch_stage/admin-swap.sh"
    local cur_user
    cur_user="$(id -un)"
    {
      echo "#!/usr/bin/env bash"
      local i
      for i in "${!pending_names[@]}"; do
        admin_swap_cmd "${pending_paths[$i]}" "${pending_stubs[$i]}" "$(dirname "${pending_stubs[$i]}")/admin-backup.app" "$cur_user"
      done
      echo "exit 0"
    } > "$admin_script"
    chmod +x "$admin_script"

    echo "Requesting single administrator approval for ${#pending_names[@]} app(s)..."
    /usr/bin/osascript -e "do shell script \"/bin/bash '$admin_script'\" with administrator privileges" >/dev/null 2>&1 || true

    # Decide per app by what is on disk, never by the exit code of the whole batch.
    local i
    for i in "${!pending_names[@]}"; do
      if is_stub "${pending_paths[$i]}"; then
        clear_needs_approval "${pending_names[$i]}"
        ensure_eligible_entry "${pending_names[$i]}"
        register_archived_app "${pending_names[$i]}" "${pending_bids[$i]}" "${pending_zips[$i]}" "${pending_sizes[$i]}"
        "$LSREGISTER" -f "${pending_paths[$i]}" >/dev/null 2>&1 || true
        clean_safe_app_caches "${pending_bids[$i]}" "${pending_names[$i]%.app}" >/dev/null 2>&1 || true
        /usr/bin/brctl evict "${pending_zips[$i]}" >/dev/null 2>&1 || true
        archived_ok=$((archived_ok + 1))
        echo "  -> Archived: ${pending_names[$i]} (${pending_sizes[$i]} MB)"
      else
        skipped=$((skipped + 1))
        discard_zip_if_original_intact "${pending_paths[$i]}" "${pending_zips[$i]}"
        echo "  -> Not archived: ${pending_names[$i]}"
      fi
    done
  fi

  echo "Batch complete: ${archived_ok} archived, ${skipped} skipped."
}

cmd_restore() {
  local raw_target="$1"
  local app_name="${raw_target%.app}.app"
  local app_path="/Applications/$app_name"

  if is_stub "$app_path"; then
    echo "Restoring via placeholder: $app_path"
    "$app_path/Contents/MacOS/launcher"
    return 0
  fi

  local cloud_zip="$ICLOUD_APP_DIR/${app_name}.zip"
  if [[ -f "$cloud_zip" || -f "$ICLOUD_APP_DIR/.${app_name}.zip.icloud" ]]; then
    echo "Downloading $cloud_zip from iCloud Drive..."
    /usr/bin/brctl download "$cloud_zip" >/dev/null 2>&1 || true
    local tmp_dir
    tmp_dir="$(mktemp -d /tmp/oua-restore-cli.XXXXXX)"
    _CLEANUP_FILES+=("$tmp_dir")
    while [[ ! -f "$cloud_zip" || "$(stat -f '%b' "$cloud_zip" 2>/dev/null || echo 0)" -eq 0 ]]; do
      sleep 2
    done
    /usr/bin/ditto -x -k "$cloud_zip" "$tmp_dir"
    mv "$tmp_dir/$app_name" "$app_path"
    unregister_archived_app "$app_name"
    "$LSREGISTER" -f "$app_path" >/dev/null 2>&1 || true
    /usr/bin/brctl evict "$cloud_zip" >/dev/null 2>&1 || true
    echo "Restored successfully to: $app_path"
  else
    echo "Error: $app_name is not archived in iCloud Drive ($cloud_zip)." >&2
    return 1
  fi
}

cmd_candidates_or_auto() {
  local mode="$1"
  shift
  local days="$DEFAULT_AUTO_DAYS"
  local dry_run=false
  local startup_delay=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --days)
        days="$2"
        shift 2
        ;;
      --dry-run)
        dry_run=true
        shift
        ;;
      --startup-delay)
        startup_delay="$2"
        shift 2
        ;;
      *)
        echo "Unknown option: $1" >&2
        exit 1
        ;;
    esac
  done

  if [[ "$startup_delay" -gt 0 ]]; then
    local boot_sec now_sec uptime_sec
    boot_sec="$(/usr/sbin/sysctl -n kern.boottime 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="sec"){gsub(/[^0-9]/,"",$(i+1)); print $(i+1); exit}}' || echo 0)"
    now_sec="$(date +%s)"
    uptime_sec=$((now_sec - ${boot_sec:-0}))
    if [[ "${boot_sec:-0}" -gt 0 && "$uptime_sec" -lt 180 ]]; then
      sleep "$startup_delay"
    fi
  fi

  ensure_icloud_ready || return 1

  local now_epoch cutoff_epoch
  now_epoch="$(date +%s)"
  cutoff_epoch=$((now_epoch - days * 86400))

  echo "=== Checking eligible apps idle for ${days}+ days in /Applications ==="
  local count=0
  local total_mb=0
  local app_path

  for app_path in /Applications/*.app; do
    [[ -d "$app_path" ]] || continue
    [[ -L "$app_path" ]] && continue
    local app_name
    app_name="$(basename "$app_path")"

    is_stub "$app_path" && continue
    is_protected_system_app "$app_path" && continue
    is_eligible "$app_name" || continue
    is_running "$app_path" && continue

    local last_epoch
    last_epoch="$(get_last_activity_epoch "$app_path")"
    if [[ "$last_epoch" -le "$cutoff_epoch" ]]; then
      local size_mb idle_days label
      size_mb="$(du -sm "$app_path" | awk '{print $1}')"
      idle_days=$(( (now_epoch - last_epoch) / 86400 ))
      label="$(get_last_used_label "$app_path")"
      count=$((count + 1))
      total_mb=$((total_mb + size_mb))
      printf '  - %-28s | %5d MB | %3d days | %s\n' "$app_name" "$size_mb" "$idle_days" "$label"

      if [[ "$mode" == "auto" && "$dry_run" == false ]]; then
        if needs_admin_to_swap "$app_path"; then
          mark_needs_approval "$app_name"
          echo "  -> $app_name needs approval: open OUA and click Offload once."
        else
          cmd_archive "$app_path" "false" || echo "  -> Skipping $app_name and continuing..."
        fi
      fi
    fi
  done

  if [[ "$count" -eq 0 ]]; then
    echo "No eligible apps found with ${days}+ days of inactivity."
  else
    echo "Total: $count app(s), ~${total_mb} MB."
    if [[ "$mode" == "candidates" || "$dry_run" == true ]]; then
      echo "(Dry run — no changes made.)"
    fi
  fi

  # Retry iCloud eviction on every real auto-offload pass so finished uploads actually free SSD space.
  if [[ "$mode" == "auto" && "$dry_run" == false ]]; then
    cmd_evict || true
  fi
}

cmd_list() {
  echo "=== Archived Apps in iCloud Drive ($ICLOUD_APP_DIR) ==="
  if [[ ! -s "$REGISTRY" ]]; then
    echo "No apps archived yet."
    return 0
  fi
  local total_mb=0
  while IFS=$'\t' read -r app_name bundle_id cloud_zip size_mb archived_at; do
    [[ -z "$app_name" ]] && continue
    total_mb=$((total_mb + ${size_mb:-0}))
    printf '  - %-28s | %5s MB | archived %s | %s\n' "$app_name" "$size_mb" "$archived_at" "$bundle_id"
  done < "$REGISTRY"
  echo "Total space offloaded: ~${total_mb} MB."
}

cmd_evict() {
  ensure_icloud_ready || return 1
  local evicted=0
  local still_local=0
  while IFS= read -r -d '' f; do
    local blks
    blks="$(stat -f '%b' "$f" 2>/dev/null || echo 0)"
    [[ "$blks" -eq 0 ]] && continue
    if /usr/bin/brctl evict "$f" >/dev/null 2>&1; then
      evicted=$((evicted + 1))
    else
      still_local=$((still_local + 1))
    fi
  done < <(find "$ICLOUD_APP_DIR" -maxdepth 1 -type f -name "*.zip" -print0 2>/dev/null)
  echo "Eviction pass: $evicted evicted, $still_local still uploading/local."
}

cmd_finder_offload() {
  local notify
  notify() {
    local msg="$1"
    local esc="${msg//\"/\\\"}"
    /usr/bin/osascript -e "display notification \"$esc\" with title \"OUA — Offload Unused Apps\"" >/dev/null 2>&1 || true
  }

  if ! ensure_icloud_ready >/dev/null 2>&1; then
    notify "iCloud Drive is not enabled on this Mac."
    return 1
  fi

  local ready_apps=()
  local skipped_sys=()
  local already_archived=()
  local raw_path

  for raw_path in "$@"; do
    [[ -d "$raw_path" && "$raw_path" == *.app ]] || continue
    local app_name app_dir
    app_name="$(basename "$raw_path")"
    app_dir="$(dirname "$raw_path")"

    if [[ "$app_dir" != "/Applications" ]]; then
      notify "OUA only offloads apps inside /Applications ($app_name skipped)."
      continue
    fi

    if is_protected_system_app "$raw_path"; then
      skipped_sys+=("${app_name%.app}")
      continue
    fi

    if is_stub "$raw_path"; then
      already_archived+=("${app_name%.app}")
      continue
    fi

    if is_running "$raw_path"; then
      local display_n="${app_name%.app}"
      local choice=""
      choice="$(/usr/bin/osascript -e "button returned of (display dialog \"$display_n is currently open. Quit it and offload to iCloud Drive?\" with title \"OUA — Offload Unused Apps\" buttons {\"Skip\", \"Quit & Offload\"} default button \"Quit & Offload\" cancel button \"Skip\")" 2>/dev/null || echo "Skip")"
      if [[ "$choice" != "Quit & Offload" ]]; then
        continue
      fi
      /usr/bin/osascript -e "tell application \"${display_n}\" to quit" >/dev/null 2>&1 || true
      local tries=0
      while is_running "$raw_path" && [[ "$tries" -lt 15 ]]; do
        sleep 0.4
        tries=$((tries + 1))
      done
      if is_running "$raw_path"; then
        notify "Could not quit $display_n. Skipped."
        continue
      fi
    fi

    ready_apps+=("$app_name")
  done

  if [[ "${#ready_apps[@]}" -eq 0 ]]; then
    if [[ "${#already_archived[@]}" -gt 0 ]]; then
      notify "${already_archived[0]} is already offloaded — double-click it anytime to restore."
    elif [[ "${#skipped_sys[@]}" -gt 0 ]]; then
      notify "${skipped_sys[0]} is a protected System app and cannot be offloaded."
    else
      notify "No eligible apps selected to offload."
    fi
    return 0
  fi

  if [[ "${#ready_apps[@]}" -eq 1 ]]; then
    notify "Offloading ${ready_apps[0]%.app} to iCloud Drive..."
  else
    notify "Offloading ${#ready_apps[@]} apps to iCloud Drive..."
  fi

  if cmd_archive_batch "${ready_apps[@]}"; then
    if [[ "${#ready_apps[@]}" -eq 1 ]]; then
      notify "Offloaded ${ready_apps[0]%.app} to iCloud Drive! Click its cloud icon anytime to restore."
    else
      notify "Offloaded ${#ready_apps[@]} apps to iCloud Drive!"
    fi
  else
    notify "Offload finished with warnings. Open OUA to check status."
  fi
}

cmd_refresh_icons() {
  local force=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --force) force=true; shift ;;
      *) shift ;;
    esac
  done

  if [[ ! -x "$ICON_MAKER" || ! -f "$CLOUD_OVERLAY" ]]; then
    echo "Error: oua-icon-maker or oua-cloud-overlay.png not found in $ENGINE_DIR" >&2
    return 1
  fi

  local stage
  stage="$(mktemp -d /tmp/oua-icon-refresh.XXXXXX)"
  _CLEANUP_FILES+=("$stage")

  local updated=0
  local skipped=0
  local admin_cmds=""
  local app_path

  for app_path in /Applications/*.app; do
    [[ -d "$app_path" ]] || continue
    is_stub "$app_path" || continue

    local app_name res_dir marker
    app_name="$(basename "$app_path")"
    res_dir="$app_path/Contents/Resources"
    marker="$res_dir/.oua-masked-v1"

    if [[ -f "$marker" && "$force" == false ]]; then
      skipped=$((skipped + 1))
      continue
    fi

    local src_icon=""
    if [[ -f "$res_dir/OriginalIcon.orig.icns" ]]; then
      src_icon="$res_dir/OriginalIcon.orig.icns"
    elif [[ -f "$res_dir/OriginalIcon.icns.bak" ]]; then
      src_icon="$res_dir/OriginalIcon.icns.bak"
    else
      local plist_icon
      plist_icon="$(get_plist_val "$app_path/Contents/Info.plist" "CFBundleIconFile")"
      if [[ -n "$plist_icon" ]]; then
        local cand="$res_dir/$plist_icon"
        [[ ! -f "$cand" && -f "${cand}.icns" ]] && cand="${cand}.icns"
        [[ -f "$cand" ]] && src_icon="$cand"
      fi
      if [[ -z "$src_icon" ]]; then
        src_icon="$(find "$res_dir" -maxdepth 1 -name "*.icns" ! -name "PlaceholderIcon.icns" -type f 2>/dev/null | head -n 1 || true)"
      fi
      [[ -z "$src_icon" ]] && src_icon="$app_path"
    fi

    local out_icns="$stage/$(sanitize_id "$app_name").icns"
    if ! "$ICON_MAKER" "$src_icon" "$CLOUD_OVERLAY" "$out_icns" >/dev/null 2>&1; then
      echo "Skipped (icon render failed): $app_name"
      skipped=$((skipped + 1))
      continue
    fi

    if [[ -w "$res_dir" && -w "$app_path/Contents/Info.plist" ]]; then
      if [[ -f "$src_icon" && ! -f "$res_dir/OriginalIcon.icns.bak" ]]; then
        cp "$src_icon" "$res_dir/OriginalIcon.icns.bak" 2>/dev/null || true
      fi
      cp "$out_icns" "$res_dir/PlaceholderIcon.icns"
      "$PLIST_BUDDY" -c "Set :CFBundleIconFile PlaceholderIcon.icns" "$app_path/Contents/Info.plist" 2>/dev/null \
        || "$PLIST_BUDDY" -c "Add :CFBundleIconFile string PlaceholderIcon.icns" "$app_path/Contents/Info.plist" 2>/dev/null || true
      touch "$marker"
      /usr/bin/codesign --force --sign - "$app_path" >/dev/null 2>&1 || true
      touch "$app_path"
      "$LSREGISTER" -f "$app_path" >/dev/null 2>&1 || true
      updated=$((updated + 1))
      echo "Updated placeholder icon: $app_name"
    else
      local q_app q_res q_icns q_src q_plist
      q_app="$(printf '%q' "$app_path")"
      q_res="$(printf '%q' "$res_dir")"
      q_icns="$(printf '%q' "$out_icns")"
      q_src="$(printf '%q' "$src_icon")"
      q_plist="$(printf '%q' "$app_path/Contents/Info.plist")"
      admin_cmds+="[ -f $q_src ] && [ ! -f $q_res/OriginalIcon.icns.bak ] && cp $q_src $q_res/OriginalIcon.icns.bak; "
      admin_cmds+="cp $q_icns $q_res/PlaceholderIcon.icns && "
      admin_cmds+="($PLIST_BUDDY -c 'Set :CFBundleIconFile PlaceholderIcon.icns' $q_plist 2>/dev/null || $PLIST_BUDDY -c 'Add :CFBundleIconFile string PlaceholderIcon.icns' $q_plist) && "
      admin_cmds+="touch $q_res/.oua-masked-v1 && /usr/bin/codesign --force --sign - $q_app && touch $q_app; "
      updated=$((updated + 1))
      echo "Queued admin icon update: $app_name"
    fi
  done

  if [[ -n "$admin_cmds" ]]; then
    local escaped_cmd
    escaped_cmd="${admin_cmds//\\/\\\\}"
    escaped_cmd="${escaped_cmd//\"/\\\"}"
    /usr/bin/osascript -e "do shell script \"$escaped_cmd\" with administrator privileges"
    for app_path in /Applications/*.app; do
      [[ -d "$app_path" ]] && is_stub "$app_path" && "$LSREGISTER" -f "$app_path" >/dev/null 2>&1 || true
    done
  fi

  echo "Placeholder icons refreshed: $updated updated, $skipped skipped."
}

if [[ $# -lt 1 ]]; then
  usage
  exit 1
fi

CMD="$1"
shift

case "$CMD" in
  candidates)
    cmd_candidates_or_auto "candidates" "$@"
    ;;
  auto)
    cmd_candidates_or_auto "auto" "$@"
    ;;
  archive)
    [[ $# -lt 1 ]] && { echo "Please specify an app to archive." >&2; exit 1; }
    cmd_archive "$1"
    ;;
  archive-batch)
    [[ $# -lt 1 ]] && { echo "Please specify at least one app to archive." >&2; exit 1; }
    cmd_archive_batch "$@"
    ;;
  restore)
    [[ $# -lt 1 ]] && { echo "Please specify an app to restore." >&2; exit 1; }
    cmd_restore "$1"
    ;;
  list)
    cmd_list
    ;;
  evict)
    cmd_evict
    ;;
  refresh-icons)
    cmd_refresh_icons "$@"
    ;;
  finder-offload)
    [[ $# -lt 1 ]] && { echo "Please specify at least one .app path." >&2; exit 1; }
    cmd_finder_offload "$@"
    ;;
  -h|--help)
    usage
    ;;
  *)
    echo "Unknown command: $CMD" >&2
    usage >&2
    exit 1
    ;;
esac
