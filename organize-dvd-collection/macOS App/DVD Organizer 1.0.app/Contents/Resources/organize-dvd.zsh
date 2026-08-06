#!/bin/zsh

# Finder Quick Action: Organize DVD folder contents.
# Input: one or more selected DVD title folders.
# Existing files are never overwritten; unknown files are left in place.

setopt null_glob

typeset -a folders
folders=("$@")
typeset script_directory="${0:A:h}"

# Automator can provide Finder selections either as arguments or on stdin,
# depending on the macOS Services configuration. Support both forms. For a
# mounted network volume, Finder's POSIX path is the safest representation.
if (( ${#folders} == 0 )); then
  typeset -a stdin_folders
  stdin_folders=("${(@f)$(/bin/cat)}")
  folders=("${stdin_folders[@]}")
fi

if (( ${#folders} == 0 )); then
  typeset finder_selection
  finder_selection=$(/usr/bin/osascript -e 'tell application "Finder" to if (count of selection) > 0 then POSIX path of (item 1 of (get selection) as alias)' 2>/dev/null)
  [[ -n "$finder_selection" ]] && folders=("$finder_selection")
fi

notify() {
  local message="$1"
  if [[ "$APP_MODE" == "1" ]]; then
    print "$message"
    return
  fi
  /usr/bin/osascript -e "display notification \"${message//\\/\\\\}\" with title \"DVD Organizer\"" >/dev/null 2>&1 || true
}

alert() {
  local message="$1"
  if [[ "$APP_MODE" == "1" ]]; then
    print -u2 "$message"
    return
  fi
  /usr/bin/osascript -e "display alert \"DVD Organizer\" message \"${message//\\/\\\\}\" buttons {\"OK\"}" >/dev/null 2>&1 || true
}

# SMB/NAS guardrails. The short pauses let Finder/Synology settle directory
# changes; retries handle transient SMB disconnects without overwriting files.
typeset -r SMB_SETTLE_SECONDS="${DVD_ORGANIZER_SMB_SETTLE_SECONDS:-1}"
typeset -r SMB_RETRIES=4
typeset -r APP_MODE="${DVD_ORGANIZER_APP_MODE:-0}"
typeset -r PRESERVE_SIDECARS="${DVD_ORGANIZER_PRESERVE_SIDECARS:-0}"
typeset smb_unavailable=0

smb_ready() {
  local path="$1"
  [[ -e "$path" ]] || return 1
  /bin/df -P "$path" >/dev/null 2>&1
}

wait_for_smb() {
  local path="$1"
  local attempt
  for attempt in {1..$SMB_RETRIES}; do
    if smb_ready "$path"; then
      /bin/sleep "$SMB_SETTLE_SECONDS"
      return 0
    fi
    smb_unavailable=1
    /bin/sleep "$((attempt * 2))"
  done
  return 1
}

ensure_folder() {
  local folder="$1"
  local attempt
  for attempt in {1..$SMB_RETRIES}; do
    if smb_ready "$folder"; then
      /bin/sleep "$SMB_SETTLE_SECONDS"
      return 0
    fi
    mkdir -p "$folder" 2>/dev/null || true
    if smb_ready "$folder"; then
      /bin/sleep "$SMB_SETTLE_SECONDS"
      return 0
    fi
    smb_unavailable=1
    /bin/sleep "$((attempt * 2))"
  done
  return 1
}

if (( ${#folders} == 0 )); then
  alert "No folder was received. Select a DVD folder in Finder and try Organize DVD again."
  exit 0
fi

is_image() {
  local ext="${1:e:l}"
  [[ "$ext" == (jpg|jpeg|png|gif|tif|tiff|webp|heic) ]]
}

is_cover() {
  local name="${1:t:l}"
  [[ "$name" == *front* || "$name" == *rear* || "$name" == *back* || "$name" == *cover* ]]
}

is_video() {
  local ext="${1:e:l}"
  [[ "$ext" == (mp4|m4v|mkv|avi|mov|webm|wmv|mpeg|mpg) ]]
}

is_dvd_source() {
  local ext="${1:e:l}"
  [[ "$ext" == (iso|img|bin|cue|mds|mdf|vob|ifo|bup|m2ts|mts|mpls|clpi|bdmv|dvd|mp2|nfo|log) ]]
}

move_if_needed() {
  local item="$1"
  local destination="$2"
  local target="$destination/${item:t}"
  local attempt

  if [[ -e "$target" ]]; then
    collisions=$((collisions + 1))
    return 0
  fi

  for attempt in {1..$SMB_RETRIES}; do
    if ! wait_for_smb "$item" || ! wait_for_smb "$destination"; then
      break
    fi

    # mv -n protects an existing destination file. Verify both sides after
    # the move because SMB can acknowledge a request before Finder sees it.
    mv -n "$item" "$destination/" 2>/dev/null || true
    /bin/sleep "$SMB_SETTLE_SECONDS"
    if [[ ! -e "$item" && -e "$target" ]]; then
      moved=$((moved + 1))
      return 0
    fi
    /bin/sleep "$((attempt * 2))"
  done

  errors=$((errors + 1))
}

typeset moved=0
typeset collisions=0
typeset errors=0
typeset metadata_created=0
typeset source_metadata_created=0
typeset live_metadata_created=0
typeset sidecars_cleaned=0
typeset cleanup_errors=0

cleanup_macos_sidecars() {
  local root="$1"
  local item
  local attempt

  # AppleDouble files and Finder caches are safe to remove. @eaDir is pruned
  # so Synology's own metadata is never touched.
  while IFS= read -r -d $'\0' item; do
    for attempt in {1..$SMB_RETRIES}; do
      if ! wait_for_smb "$root"; then
        break
      fi
      rm -f "$item" 2>/dev/null || true
      /bin/sleep "$SMB_SETTLE_SECONDS"
      if [[ ! -e "$item" ]]; then
        sidecars_cleaned=$((sidecars_cleaned + 1))
        break
      fi
      /bin/sleep "$((attempt * 2))"
    done
    [[ -e "$item" ]] && cleanup_errors=$((cleanup_errors + 1))
  done < <(/usr/bin/find "$root" -type d -name '@eaDir' -prune -o -type f \( -name '._*' -o -name '.DS_Store' \) -print0 2>/dev/null)
}

create_metadata_file() {
  local folder="$1"
  local title="${folder:t}"
  local metadata_tail=""
  local metadata=""
  local base_title=""
  local fps=""
  local metadata_file
  typeset -a metadata_parts performer_parts

  # Split on the title separator. Metadata may contain multiple fields, such
  # as “Title - Performer - 60fps”.
  [[ "$title" == *" - "* ]] || return 0
  base_title="${title%% - *}"
  metadata_tail="${title#* - }"
  metadata_parts=("${(@s/ - /)metadata_tail}")

  for part in "$metadata_parts[@]"; do
    if [[ "${part:l}" =~ '(^|[^0-9])([0-9]+)[[:space:]]*fps([^0-9]|$)' ]]; then
      local found_fps="${match[2]}fps"
      [[ "$fps" == *"$found_fps"* ]] || fps="${fps:+$fps, }$found_fps"
    else
      performer_parts+=("$part")
    fi
  done

  metadata="${(j/ - /)performer_parts}"
  [[ -n "$metadata" ]] || return 0
  [[ "$metadata" == <-> ]] && return 0
  [[ "$metadata" == (Disc|disc)[[:space:]]<-> ]] && return 0

  # Capture an explicit frame-rate marker from the title folder or its
  # immediate files, without treating Synology/Apple metadata as a source.
  for item in "$folder"/*(N); do
    [[ -e "$item" ]] || continue
    local item_name="${item:t:l}"
    if [[ "$item_name" =~ '(^|[^0-9])([0-9]+)[[:space:]]*fps([^0-9]|$)' ]]; then
      local found_fps="${match[2]}fps"
      [[ "$fps" == *"$found_fps"* ]] || fps="${fps:+$fps, }$found_fps"
    fi
  done

  metadata_file="$folder/$metadata${fps:+, $fps}.txt"
  [[ -e "$metadata_file" ]] && return 0

  wait_for_smb "$folder" || return 0

  {
    print "Title: $base_title"
    print "Metadata: $metadata"
    [[ -n "$fps" ]] && print "Frame rate: $fps"
  } >| "$metadata_file"
  metadata_created=$((metadata_created + 1))
}

import_saved_metadata() {
  local folder="$1"
  local source_directory="$folder/Metadata Sources"
  local scraper="$script_directory/metadata-scraper.py"
  local python_command=""
  local output=""
  typeset -a source_pages

  source_pages=("$source_directory"/*iafd*.html(N) "$source_directory"/*adultdvdmarketplace*.html(N))
  (( ${#source_pages} > 0 )) || return 0
  [[ -e "$folder/metadata.md" ]] && return 0
  [[ -f "$scraper" ]] || return 0

  python_command=$(command -v python3 2>/dev/null)
  if [[ -z "$python_command" ]]; then
    errors=$((errors + 1))
    return 0
  fi

  if ! output=$("$python_command" "$scraper" "$folder" 2>&1); then
    errors=$((errors + 1))
    return 0
  fi

  [[ "$output" == Metadata\ created:* ]] && source_metadata_created=$((source_metadata_created + 1))
}

import_live_marketplace_metadata() {
  local folder="$1"
  local title="${folder:t}"
  local scraper="$script_directory/metadata-scraper.py"
  local fetcher="$script_directory/fetch-marketplace-page.applescript"
  local python_command=""
  local temporary_page=""
  local temporary_error=""
  local output=""
  local fetch_pid=""
  local fetch_status=0
  local fetch_completed=0
  local attempt

  [[ -e "$folder/metadata.md" ]] && return 0
  [[ -f "$scraper" && -f "$fetcher" ]] || return 0
  python_command=$(command -v python3 2>/dev/null)
  [[ -n "$python_command" ]] || return 0

  title="${title%% - *}"
  temporary_page=$(mktemp -t dvd-organizer-marketplace.XXXXXX) || return 0
  temporary_error=$(mktemp -t dvd-organizer-marketplace-error.XXXXXX) || {
    rm -f "$temporary_page"
    return 0
  }
  /usr/bin/osascript -l JavaScript "$fetcher" "$title" > "$temporary_page" 2> "$temporary_error" &
  fetch_pid=$!
  for attempt in {1..45}; do
    if ! kill -0 "$fetch_pid" 2>/dev/null; then
      wait "$fetch_pid"
      fetch_status=$?
      fetch_completed=1
      break
    fi
    /bin/sleep 1
  done

  if (( ! fetch_completed )); then
    kill "$fetch_pid" 2>/dev/null || true
    wait "$fetch_pid" 2>/dev/null || true
    rm -f "$temporary_page" "$temporary_error"
    errors=$((errors + 1))
    alert "Adult DVD Marketplace lookup timed out while waiting for browser automation. In Safari, allow JavaScript from Apple Events and approve the macOS automation prompt, then try again."
    return 0
  fi

  if (( fetch_status != 0 )); then
    output=$(<"$temporary_error")
    rm -f "$temporary_page" "$temporary_error"
    errors=$((errors + 1))
    [[ -n "$output" ]] && alert "$output"
    return 0
  fi
  rm -f "$temporary_error"

  if ! output=$("$python_command" "$scraper" "$folder" --marketplace-html "$temporary_page" --download-artwork 2>&1); then
    rm -f "$temporary_page"
    errors=$((errors + 1))
    [[ -n "$output" ]] && alert "$output"
    return 0
  fi
  rm -f "$temporary_page"
  [[ "$output" == Metadata\ created:* ]] && live_metadata_created=$((live_metadata_created + 1))
}

for folder in "$folders[@]"; do
  [[ -d "$folder" ]] || continue

  [[ "$PRESERVE_SIDECARS" == "1" ]] || cleanup_macos_sidecars "$folder"
  create_metadata_file "$folder"

  typeset source="$folder/Source"
  typeset scenes="$folder/Scenes"
  typeset screens="$folder/Screens"
  typeset needs_source=0
  typeset needs_scenes=0
  typeset needs_screens=0

  # First pass: determine which destination folders are actually needed.
  for item in "$folder"/*(N); do
    [[ -e "$item" ]] || continue
    [[ "${item:t}" == (Source|Scenes|Screens) ]] && continue

    if [[ -d "$item" && "${item:t:l}" == (video_ts|audio_ts|bdmv) ]]; then
      needs_source=1
    elif [[ -f "$item" ]] && is_image "$item" && is_cover "$item"; then
      : # Covers remain visible in the title folder.
    elif [[ -f "$item" ]] && is_image "$item"; then
      needs_screens=1
    elif [[ -f "$item" ]] && is_video "$item"; then
      needs_scenes=1
    elif [[ -f "$item" ]] && is_dvd_source "$item"; then
      needs_source=1
    fi
  done

  (( needs_source )) && ensure_folder "$source" || (( needs_source )) && errors=$((errors + 1))
  (( needs_scenes )) && ensure_folder "$scenes" || (( needs_scenes )) && errors=$((errors + 1))
  (( needs_screens )) && ensure_folder "$screens" || (( needs_screens )) && errors=$((errors + 1))

  # Second pass: move only known file types/directories.
  for item in "$folder"/*(N); do
    [[ -e "$item" ]] || continue
    [[ "${item:t}" == (Source|Scenes|Screens) ]] && continue

    if [[ -d "$item" && "${item:t:l}" == (video_ts|audio_ts|bdmv) ]]; then
      move_if_needed "$item" "$source"
    elif [[ -f "$item" ]] && is_image "$item" && is_cover "$item"; then
      : # Keep front/back cover art at the title-folder root.
    elif [[ -f "$item" ]] && is_image "$item"; then
      move_if_needed "$item" "$screens"
    elif [[ -f "$item" ]] && is_video "$item"; then
      move_if_needed "$item" "$scenes"
    elif [[ -f "$item" ]] && is_dvd_source "$item"; then
      move_if_needed "$item" "$source"
    fi
  done

  # Moving files over SMB can create fresh AppleDouble sidecars at the
  # destination, so run the cleanup once more after all moves.
  import_saved_metadata "$folder"
  [[ "${DVD_ORGANIZER_SKIP_LIVE_LOOKUP:-0}" == "1" ]] || import_live_marketplace_metadata "$folder"
  [[ "$PRESERVE_SIDECARS" == "1" ]] || cleanup_macos_sidecars "$folder"
done

if (( errors > 0 || cleanup_errors > 0 )); then
  alert "$moved file(s) organized, $metadata_created metadata file(s) created, $source_metadata_created source metadata file(s) imported, $live_metadata_created live Marketplace record(s) imported, and $sidecars_cleaned macOS sidecar(s) cleaned. $((errors + cleanup_errors)) item(s) could not be completed."
elif (( moved == 0 && collisions == 0 )); then
  notify "$metadata_created metadata file(s) created, $source_metadata_created source metadata file(s) imported, $live_metadata_created live Marketplace record(s) imported, and $sidecars_cleaned macOS sidecar(s) cleaned. Nothing else needed organizing."
elif (( collisions > 0 )); then
  notify "$moved file(s) organized, $metadata_created metadata file(s) created, $source_metadata_created source metadata file(s) imported, $live_metadata_created live Marketplace record(s) imported, and $sidecars_cleaned macOS sidecar(s) cleaned. $collisions existing file(s) were left untouched."
else
  notify "$moved file(s) organized, $metadata_created metadata file(s) created, $source_metadata_created source metadata file(s) imported, $live_metadata_created live Marketplace record(s) imported, and $sidecars_cleaned macOS sidecar(s) cleaned successfully."
fi
