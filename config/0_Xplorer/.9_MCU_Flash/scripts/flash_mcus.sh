#!/usr/bin/env bash
# Unified Klipper MCU flashing utility for Xplorer
# - Default: flash all active MCUs referenced by printer.cfg
# - Targeted: flash only specific MCUs via --targets mcu1,mcu2 or positional names
# - Dry run: --dry-run prints what would be flashed, sources, and reasons for any skips
# - Skips: beacon/cartographer devices are detected and skipped automatically
# - Flash method per board folder: MCU_config/<board>/flash_method holds "katapult"
#   (request the bootloader, then Katapult's flashtool.py) or "make" (Klipper's
#   `make flash`, used for the M8P's ROM DFU). Missing file means "make".
# - Sudo: user must be in the 'sudo' group and passwordless sudo is required for make; script verifies before proceeding
# - Services: stops Klipper once before flashing, restarts at the end
#
# This script relies on per-board .config templates in .9_MCU_Flash/MCU_config
# and on per-MCU serial declarations in ~/printer_data/config/02__Boards_Serials/*.cfg,
# falling back to the [mcu <name>] section wherever else printer.cfg includes it
# (AFC writes the Box Turtle's into AFC/AFC_Turtle_1.cfg).
# Active MCUs are determined from ~/printer_data/config/printer.cfg
#
# The Flash_* macros run this through flash-mcus@.service (next to this
# scripts/ dir) so it survives stopping klipper.service.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "${SCRIPT_DIR}/../.." && pwd)
MCU_CFG_DIR="${REPO_ROOT}/.9_MCU_Flash/MCU_config"
PRINTER_CFG="${HOME}/printer_data/config/printer.cfg"
CONFIG_DIR="${HOME}/printer_data/config"
SERIALS_DIR="${HOME}/printer_data/config/02__Boards_Serials"
KLIPPER_DIR="${HOME}/klipper"

# ------------- Argument parsing -------------
DRY_RUN=0
TARGETS=()
KEEP_KLIPPER_RUNNING=0
DEBUG=0

print_usage() {
  cat <<'USAGE'
Usage: flash_mcus.sh [options] [mcu_name ... | all]

Options:
  --targets list    Comma-separated list of MCU names to flash (alternative to positional names)
  --dry-run         Do not flash; print detected MCUs, board mapping, config used, and actions
  --keep-klipper    Do not stop/start Klipper (useful for dry-run or manual control)
  --config path     Use an alternate printer.cfg (default: ~/printer_data/config/printer.cfg)
  --debug           Verbose discovery: show resolved includes and MCU source files
  -h, --help        Show this help

Notes:
- Active MCUs are discovered by reading printer.cfg and all included files (supports globs),
  then collecting [mcu] and [mcu <name>] sections.
- Per-MCU serial/CAN IDs are read from ~/printer_data/config/02__Boards_Serials/*.cfg files,
  which must each contain a single [mcu <name>] section and either a 'serial:' or 'canbus_uuid:' line.
- Board mapping is inferred heuristically from MCU name and/or the USB symlink path contents.
  You may need to adjust folder names in .9_MCU_Flash/MCU_config to fit your hardware.
- MCUs named or described as 'beacon' or 'cartographer' are skipped.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --targets)
      IFS=',' read -r -a TARGETS <<< "$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --keep-klipper) KEEP_KLIPPER_RUNNING=1; shift ;;
    --config)
      PRINTER_CFG="$2"; shift 2 ;;
    --debug) DEBUG=1; shift ;;
    -h|--help) print_usage; exit 0 ;;
    --) shift; break ;;
    -*) echo "Unknown option: $1" >&2; print_usage; exit 2 ;;
    *) TARGETS+=("$1"); shift ;;
  esac
done

# ------------- Helpers -------------
log() { echo -e "$*"; }
warn() { echo -e "[WARN] $*" >&2; }
err() { echo -e "[ERROR] $*" >&2; }

requires() {
  command -v "$1" >/dev/null 2>&1 || { err "Required command '$1' not found in PATH"; exit 3; }
}

sanitize_name() {
  # lowercases and strips surrounding spaces
  local s="$1"; s="${s,,}"; s="${s// /}"; echo "$s"
}

is_forbidden_mcu_name() {
  local name_lc="$(sanitize_name "$1")"
  if [[ "$name_lc" == *"beacon"* || "$name_lc" == *"cartographer"* ]]; then
    return 0
  fi
  return 1
}

# Include resolution and MCU discovery
# Recursively resolve [include <path>] from a root cfg and echo file paths (unique by caller).
resolve_includes() {
  local root="$1"; local depth="${2:-0}"; local max_depth=6
  (( depth > max_depth )) && return 0
  [[ -f "$root" ]] || return 0
  echo "$root"
  # parse include lines not commented out
  while IFS= read -r line; do
    # strip inline comments
    line="${line%%#*}"
    [[ "$line" =~ ^[[:space:]]*\[include[[:space:]]+([^\]]+)\][[:space:]]*$ ]] || continue
    local inc_path="${BASH_REMATCH[1]}"
    inc_path="${inc_path//\"/}"
    inc_path="${inc_path//\'/}"
    local expanded=()
    shopt -s nullglob
    if [[ "$inc_path" = /* ]]; then
      expanded=( $inc_path )
    else
      local base_dir; base_dir=$(dirname -- "$root")
      expanded=( "$base_dir"/$inc_path "$CONFIG_DIR"/$inc_path )
    fi
    for p in "${expanded[@]}"; do
      for f in $p; do
        [[ -f "$f" ]] || continue
        resolve_includes "$f" $((depth+1))
      done
    done
    shopt -u nullglob
  done < "$root"
}

# Extract active MCU names from a set of files; output lines "name|source"
extract_mcus_from_files() {
  local f
  for f in "$@"; do
    # Use sed to find lines beginning with [mcu or [mcu <name>] and extract the name
    sed -n \
      -e 's/#.*$//' \
      -e '/^[[:space:]]*\[mcu[[:space:]]*\]/!d' \
      -e 's/^[[:space:]]*\[mcu[[:space:]]*//' \
      -e 's/\].*$//' \
      -e 'p' "$f" | while IFS= read -r name; do
        # Trim leading/trailing spaces (POSIX-safe)
        name=${name#${name%%[![:space:]]*}}
        name=${name%${name##*[![:space:]]}}
        [[ -z "$name" ]] && name="mcu"
        printf '%s|%s\n' "$name" "$f"
      done
  done | sed '/^$/d'
}

# Return active MCUs by resolving includes; outputs "name|source"
get_active_mcus_from_printer_cfg() {
  [[ -f "$PRINTER_CFG" ]] || { err "printer.cfg not found at $PRINTER_CFG"; return 1; }
  # unique list of files
  mapfile -t files < <(resolve_includes "$PRINTER_CFG" | awk '!seen[$0]++')
  extract_mcus_from_files "${files[@]}" | awk -F'|' '!seen[$1]++'
}

# Helper to list resolved cfgs (for --debug)
list_resolved_cfgs() {
  [[ -f "$PRINTER_CFG" ]] || return 0
  resolve_includes "$PRINTER_CFG" | awk '!seen[$0]++'
}

# Read all serial config files and build mapping: name -> {type,id,file}
# Supports lines: serial: <path>   OR   canbus_uuid: <uuid>
collect_mcu_serials() {
  [[ -d "$SERIALS_DIR" ]] || { err "Serials directory not found: $SERIALS_DIR"; return 1; }
  shopt -s nullglob
  for f in "$SERIALS_DIR"/*.cfg; do
    # find the [mcu name]
    local sec name id type
    sec=$(awk '/^\[mcu/{print; exit}' "$f" 2>/dev/null || true)
    if [[ -z "$sec" ]]; then continue; fi
    name=$(echo "$sec" | sed -E 's/^\[mcu( |\])/?/; s/^\[mcu\]$/mcu/; s/^\[mcu //; s/\]$//')
    [[ -z "$name" ]] && name="mcu"
    # extract id
    id=$(awk -F':' '/^[[:space:]]*serial[[:space:]]*:/ {sub(/^[[:space:]]+/,"",$2); gsub(/^[[:space:]]+|[[:space:]]+$/,"",$2); print $2; exit}' "$f" || true)
    if [[ -n "$id" ]]; then type="serial"; else
      id=$(awk -F':' '/^[[:space:]]*canbus_uuid[[:space:]]*:/ {sub(/^[[:space:]]+/,"",$2); gsub(/^[[:space:]]+|[[:space:]]+$/,"",$2); print $2; exit}' "$f" || true)
      [[ -n "$id" ]] && type="canbus" || type="unknown"
    fi
    echo "$name|$type|$id|$f"
  done
}

# Decide which board config folder to use for a given MCU based on name and id path
resolve_board_profile() {
  local name="$1"; local type="$2"; local id="$3"; local serial_cfg_file="$4"
  local name_lc="$(sanitize_name "$name")"
  local cfg_path=""; local note=""

  # Skip forbidden devices by name (handled earlier), but include rationale here if called directly
  if is_forbidden_mcu_name "$name"; then
    echo "|skip|forbidden device (beacon/cartographer)"
    return 0
  fi

  # 0) Explicit board hint in the serial cfg (comment or key) takes precedence
  local bhint
  bhint=$(extract_board_hint "$serial_cfg_file" || true)
  if [[ -n "$bhint" ]]; then
    if cfgp=$(profile_config_path "$bhint" 2>/dev/null); then
      echo "$cfgp|ok|$bhint (from board hint)"
      return 0
    else
      # If the hint does not match a folder, fall through to heuristics but keep a note
      note="(board hint '$bhint' not found under MCU_config)"
    fi
  fi

  # Heuristics by serial cfg filename
  local basefile
  basefile=$(basename -- "$serial_cfg_file" 2>/dev/null || echo "")
  local basefile_lc="$(sanitize_name "$basefile")"

  # Toolboards (EBB36)
  if [[ "$name_lc" == tool* || "$basefile_lc" == tool* || "$name_lc" == *ebb* ]]; then
    cfg_path="${MCU_CFG_DIR}/BTT_EBB36/.config"
    [[ -f "$cfg_path" ]] && { echo "$cfg_path|ok|BTT EBB36 ${note}"; return 0; }
  fi

  # Fysetc Hexa probes
  if [[ "$name_lc" == *hexa* || "$basefile_lc" == *hexa* ]]; then
    # Prefer klipper.config for normal flashing
    cfg_path="${MCU_CFG_DIR}/Fysetc_Hexa/klipper.config"
    [[ -f "$cfg_path" ]] && { echo "$cfg_path|ok|Fysetc Hexa ${note}"; return 0; }
  fi

  # Box Turtle (AFC-Lite) -- AFC names it [mcu Turtle_N]
  if [[ "$name_lc" == *turtle* ]]; then
    cfg_path="${MCU_CFG_DIR}/AFC_Lite/klipper.config"
    [[ -f "$cfg_path" ]] && { echo "$cfg_path|ok|AFC-Lite (Box Turtle) ${note}"; return 0; }
  fi

  # Fysetc H36
  if [[ "$name_lc" == *h36* || "$basefile_lc" == *h36* ]]; then
    cfg_path="${MCU_CFG_DIR}/Fysetc_H36/klipper.config"
    [[ -f "$cfg_path" ]] && { echo "$cfg_path|ok|Fysetc H36 ${note}"; return 0; }
  fi

  # Mainboard (Manta M8P variants)
  if [[ "$name_lc" == m1 || "$name_lc" == mcu || "$name_lc" == main* || "$basefile_lc" == main* ]]; then
    # Try to detect V1.1 vs V2.0 via the usb symlink name: stm32f072 => V1.1, stm32g0* => V2.0
    local id_lc="$(sanitize_name "$id")"
    local folder=""
    if [[ "$id_lc" == *stm32f072* ]]; then
      folder="BTT_Manta_M8P_V1.1"
    elif [[ "$id_lc" == *stm32g0* || "$id_lc" == *g0b1* ]]; then
      folder="BTT_Manta_M8P_V2.0"
    else
      # Unknown: prefer V2.0 but warn
      folder="BTT_Manta_M8P_V2.0"; note="(unknown chip in serial path; defaulting to V2.0) ${note}"
    fi
    cfg_path="${MCU_CFG_DIR}/${folder}/.config"
    if [[ -f "$cfg_path" ]]; then
      echo "$cfg_path|ok|BTT Manta M8P ${folder#BTT_Manta_M8P_} ${note}"
      return 0
    fi
  fi

  # Fallback: unknown
  echo "|unknown|No matching board profile for MCU '$name' (id: $id) ${note}"
}

# Verify passwordless sudo for the commands this script actually invokes.
# Group-based NOPASSWD entries typically cover make + systemctl/service only,
# so we must test those specifically rather than the unrelated 'sudo -n true'.
check_passwordless_sudo() {
  sudo -n /usr/bin/make --version >/dev/null 2>&1 || return 1
  sudo -n systemctl --version >/dev/null 2>&1 || sudo -n service --version >/dev/null 2>&1 || return 1
  return 0
}

# ------------- Discovery -------------
requires awk; requires sed; requires grep; requires make

# Katapult detection (for CAN bus flashing)
KATAPULT_DIR="${HOME}/katapult"
KATAPULT_FLASH="${KATAPULT_DIR}/scripts/flash_can.py"
KATAPULT_FLASHTOOL="${KATAPULT_DIR}/scripts/flashtool.py"
KATAPULT_FOUND=0
if [[ -f "$KATAPULT_FLASH" ]]; then
  KATAPULT_FOUND=1
fi

# Flash method for a board config: MCU_config/<board>/flash_method, default "make".
flash_method_for_cfg() {
  local marker
  marker="$(dirname -- "$1")/flash_method"
  if [[ -f "$marker" ]]; then
    tr -d '[:space:]' < "$marker"
  else
    echo "make"
  fi
}

# Wait up to $2 seconds for path $1 to exist.
wait_for_path() {
  local path="$1" timeout="$2" i
  for (( i = 0; i < timeout * 2; i++ )); do
    [[ -e "$path" ]] && return 0
    sleep 0.5
  done
  return 1
}

# Flash a USB board that has Katapult: ask the running Klipper firmware to jump to
# Katapult, flash out/klipper.bin with flashtool.py, then wait for Klipper to come back.
# Klipper's own `make flash` guesses DFU vs Katapult after the reset and sometimes
# guesses DFU, which fails and leaves the board waiting in Katapult.
flash_katapult_usb() {
  local name="$1" dev="$2" bin="$KLIPPER_DIR/out/klipper.bin"
  local kdev="${dev/usb-Klipper_/usb-katapult_}"
  if [[ "$kdev" == "$dev" ]]; then
    warn "$name: can't derive the Katapult device name from $dev"
    return 1
  fi
  if [[ -e "$dev" ]]; then
    log "Requesting Katapult on $dev"
    python3 "$KATAPULT_FLASHTOOL" -d "$dev" -r || return 1
  elif [[ -e "$kdev" ]]; then
    log "$name is already waiting in Katapult"
  else
    warn "$name: neither $dev nor $kdev is present"
    return 1
  fi
  if ! wait_for_path "$kdev" 15; then
    warn "$name did not enumerate as Katapult ($kdev)"
    return 1
  fi
  python3 "$KATAPULT_FLASHTOOL" -d "$kdev" -f "$bin" || return 1
  if ! wait_for_path "$dev" 15; then
    warn "$name did not come back as Klipper ($dev) after flashing"
    return 1
  fi
  log "$name flashed and back on $dev"
}

# Helper: parse a single serial cfg file for name + id (POSIX-safe; no awk regex captures)
# Outputs: name|type|id|file (or nothing if not found)
parse_serial_cfg_file() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  local name id type
  # Extract the [mcu] or [mcu Name] first occurrence
  name=$(sed -n \
    -e 's/#.*$//' \
    -e '/^[[:space:]]*\[mcu/!d' \
    -e 's/^[[:space:]]*\[mcu[[:space:]]*//' \
    -e 's/\].*$//' \
    -e 'p;q' "$f")
  [[ -z "$name" ]] && name="mcu"

  # serial or canbus_uuid (first match wins)
  id=$(sed -n \
    -e 's/#.*$//' \
    -e '/^[[:space:]]*serial[[:space:]]*:/!d' \
    -e 's/^[^:]*:[[:space:]]*//' \
    -e 's/[[:space:]]*$//' \
    -e 'p;q' "$f")
  if [[ -n "$id" ]]; then
    type="serial"
  else
    id=$(sed -n \
      -e 's/#.*$//' \
      -e '/^[[:space:]]*canbus_uuid[[:space:]]*:/!d' \
      -e 's/^[^:]*:[[:space:]]*//' \
      -e 's/[[:space:]]*$//' \
      -e 'p;q' "$f")
    if [[ -n "$id" ]]; then
      type="canbus"
    else
      return 0
    fi
  fi
  echo "${name}|${type}|${id}|${f}"
}

# Determine which serial cfg files are actually included by printer.cfg
# Strategy:
# 1) Use recursive include resolver and keep only files under SERIALS_DIR
# 2) Additionally, parse include lines in printer.cfg and all top-level cfgs under CONFIG_DIR
#    to find includes that reference 02__Boards_Serials, to handle cases when recursive
#    resolution misses them due to path/working-dir peculiarities.
mapfile -t RESOLVED_CFGS < <(list_resolved_cfgs | awk '!seen[$0]++')

# Helper: extract serial include targets from a single cfg file
extract_serial_includes_from_file() {
  local root="$1"
  [[ -f "$root" ]] || return 0
  local base
  base=$(dirname -- "$root")
  while IFS= read -r inc; do
    inc=${inc//\"/}
    inc=${inc//\'/}
    inc=${inc#"${inc%%[![:space:]]*}"}
    inc=${inc%"${inc##*[![:space:]]}"}
    [[ -n "$inc" ]] || continue
    [[ "$inc" == *"02__Boards_Serials/"* ]] || continue
    if [[ "$inc" = /* ]]; then
      [[ -f "$inc" ]] && echo "$inc"
    else
      inc=${inc#./}
      [[ -f "$base/$inc" ]] && echo "$base/$inc"
      [[ -f "$CONFIG_DIR/$inc" ]] && echo "$CONFIG_DIR/$inc"
    fi
  done < <(sed -nE -e 's/#.*$//' -e 's/^[[:space:]]*\[include[[:space:]]+([^]]+)\].*$/\1/p' "$root")
}

# Collect included serial files
INCLUDED_SERIAL_FILES=()
# 1) From resolved includes tree (be tolerant of path forms like /./ in the path)
for f in "${RESOLVED_CFGS[@]}"; do
  # Normalize simple /./ occurrences
  fnorm=${f//\/\.\//\/}
  # Accept any path that contains the serials subfolder
  if [[ "$fnorm" == *"/02__Boards_Serials/"* ]]; then
    INCLUDED_SERIAL_FILES+=("$f")
  fi
done
# 2) From direct parsing of include lines in printer.cfg
while IFS= read -r p; do INCLUDED_SERIAL_FILES+=("$p"); done < <(extract_serial_includes_from_file "$PRINTER_CFG")
# 3) From direct parsing of include lines in top-level *.cfg files under CONFIG_DIR, but only
#    the ones printer.cfg actually includes: Klipper's SAVE_CONFIG backups
#    (printer-YYYYMMDD_HHMMSS.cfg) live there too and carry stale includes.
shopt -s nullglob
for top in "$CONFIG_DIR"/*.cfg; do
  top_included=0
  for f in "${RESOLVED_CFGS[@]}"; do
    [[ "${f//\/\.\//\/}" == "$top" ]] && { top_included=1; break; }
  done
  (( top_included )) || continue
  while IFS= read -r p; do INCLUDED_SERIAL_FILES+=("$p"); done < <(extract_serial_includes_from_file "$top")
done
shopt -u nullglob

# Deduplicate (normalize /./ segments so identical files don't slip through)
mapfile -t INCLUDED_SERIAL_FILES < <(printf '%s\n' "${INCLUDED_SERIAL_FILES[@]}" | sed 's|/\./|/|g' | awk 'NF&&!seen[$0]++')

if [[ ${#INCLUDED_SERIAL_FILES[@]} -eq 0 ]]; then
  warn "No serial cfg files from ${SERIALS_DIR} are included by ${PRINTER_CFG}."
fi

# Build map of MCUs strictly from included serial cfg files
declare -A MCU_TYPE MCU_ID MCU_CFGFILE MCU_SOURCE MCU_BOARD_HINT MCU_FLASH_DEVICE

# Extract optional board hint from a serial cfg file.
# Supports either a comment:  # board: Fysetc_H36
# or a key:                   board_profile: Fysetc_H36
extract_board_hint() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  # Try key first
  local hint
  hint=$(sed -n \
    -e 's/#.*$//' \
    -e '/^[[:space:]]*board_profile[[:space:]]*:/!d' \
    -e 's/^[^:]*:[[:space:]]*//' \
    -e 's/[[:space:]]*$//' \
    -e 'p;q' "$f")
  if [[ -n "$hint" ]]; then echo "$hint"; return 0; fi
  # Then comment form
  hint=$(sed -n \
    -e '/^[[:space:]]*#[[:space:]]*board[[:space:]]*:/!d' \
    -e 's/^[^:]*:[[:space:]]*//' \
    -e 's/[[:space:]]*$//' \
    -e 'p;q' "$f")
  [[ -n "$hint" ]] && echo "$hint" || true
}

# Extract optional flash_device override from a serial cfg file. Used when the
# runtime klipper connection (serial:) is not the right path for `make flash`
# -- e.g. when the Pi talks to the MCU over a UART bridge but flashing has to
# go through the MCU's native USB port. Supports a comment form only, since
# Klipper would reject an unknown key inside [mcu]:
#   # flash_device: /dev/serial/by-id/usb-Klipper_stm32h723xx_...
extract_flash_device() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  local hint
  hint=$(sed -n \
    -e '/^[[:space:]]*#[[:space:]]*flash_device[[:space:]]*:/!d' \
    -e 's/^[^:]*:[[:space:]]*//' \
    -e 's/[[:space:]]*$//' \
    -e 'p;q' "$f")
  [[ -n "$hint" ]] && echo "$hint" || true
}

# Return full path to the board profile's klipper config file.
# Preference order inside a profile folder: klipper.config, .config
profile_config_path() {
  local profile="$1"
  local dir="${MCU_CFG_DIR}/${profile}"
  if [[ -d "$dir" ]]; then
    if [[ -f "$dir/klipper.config" ]]; then
      echo "$dir/klipper.config"; return 0
    fi
    if [[ -f "$dir/.config" ]]; then
      echo "$dir/.config"; return 0
    fi
  fi
  return 1
}

PARSE_DEBUG_LINES=()
ACTIVE_MCU_LIST=()
for f in "${INCLUDED_SERIAL_FILES[@]}"; do
  line=$(parse_serial_cfg_file "$f" || true)
  if [[ -z "$line" ]]; then
    PARSE_DEBUG_LINES+=("$f => <no id found>")
    continue
  fi
  IFS='|' read -r name type id file <<< "$line"
  if [[ -n "${MCU_TYPE[$name]:-}" ]]; then
    PARSE_DEBUG_LINES+=("$f => duplicate name '$name'; ignoring")
    continue
  fi
  MCU_TYPE["$name"]="$type"
  MCU_ID["$name"]="$id"
  MCU_CFGFILE["$name"]="$file"
  MCU_SOURCE["$name"]="$file"
  ACTIVE_MCU_LIST+=("$name")
  # Capture optional board hint
  bhint=$(extract_board_hint "$file" || true)
  if [[ -n "$bhint" ]]; then
    MCU_BOARD_HINT["$name"]="$bhint"
  fi
  # Capture optional flash_device override
  fhint=$(extract_flash_device "$file" || true)
  if [[ -n "$fhint" ]]; then
    MCU_FLASH_DEVICE["$name"]="$fhint"
  fi
  debug_line="$f => name=$name type=$type id=$id"
  [[ -n "$bhint" ]] && debug_line+=" board=$bhint"
  [[ -n "$fhint" ]] && debug_line+=" flash_device=$fhint"
  PARSE_DEBUG_LINES+=("$debug_line")
done

# Every [mcu] / [mcu <name>] header in the given files, as "name|file".
list_mcu_sections() {
  awk '{ sub(/#.*/, "") }
       /^[[:space:]]*\[mcu([[:space:]][^]]*)?\][[:space:]]*$/ {
         s = $0
         gsub(/^[[:space:]]*\[mcu[[:space:]]*|[[:space:]]*\][[:space:]]*$/, "", s)
         print (s == "" ? "mcu" : s) "|" FILENAME
       }' "$@"
}

# serial:/canbus_uuid: from inside one [mcu <name>] section, as "name|type|id|file".
parse_mcu_section() {
  local name="$1" f="$2" hdr
  [[ "$name" == "mcu" ]] && hdr="[mcu]" || hdr="[mcu $name]"
  awk -v hdr="$hdr" -v name="$name" -v file="$f" '
    { sub(/#.*/, "") }
    /^[[:space:]]*\[/ { s = $0; gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); insec = (s == hdr); next }
    insec && /^[[:space:]]*(serial|canbus_uuid)[[:space:]]*:/ {
      key = $0; sub(/[[:space:]]*:.*/, "", key); gsub(/[[:space:]]/, "", key)
      val = $0; sub(/^[^:]*:[[:space:]]*/, "", val); sub(/[[:space:]]+$/, "", val)
      print name "|" (key == "serial" ? "serial" : "canbus") "|" val "|" file
      exit
    }' "$f"
}

# MCUs declared outside the serials dir -- e.g. AFC writes [mcu Turtle_1]
# into AFC/AFC_Turtle_1.cfg. A serials-dir declaration always wins.
while IFS='|' read -r name src; do
  [[ -n "$name" && -z "${MCU_TYPE[$name]:-}" ]] || continue
  line=$(parse_mcu_section "$name" "$src" || true)
  [[ -n "$line" ]] || continue
  IFS='|' read -r name type id file <<< "$line"
  MCU_TYPE["$name"]="$type"
  MCU_ID["$name"]="$id"
  MCU_CFGFILE["$name"]="$file"
  MCU_SOURCE["$name"]="$file"
  ACTIVE_MCU_LIST+=("$name")
  PARSE_DEBUG_LINES+=("$file => name=$name type=$type id=$id (outside ${SERIALS_DIR})")
done < <((( ${#RESOLVED_CFGS[@]} )) && list_mcu_sections "${RESOLVED_CFGS[@]}")

# If specific targets are provided, use those; else (or for "all") the active list
if [[ ${#TARGETS[@]} -eq 0 || " ${TARGETS[*]} " == *" all "* ]]; then
  TARGETS=("${ACTIVE_MCU_LIST[@]}")
fi

# Query moonraker for each active MCU's currently-running firmware version,
# and resolve the source HEAD's version. We'll use this in the plan stage to
# skip flashing MCUs that are already on the version we'd build.
# Trusted only when moonraker reports printer state == "ready" -- otherwise
# the reported mcu_version may be stale (e.g. last known before a disconnect).
declare -A RUNNING_VERSION
SOURCE_VERSION=""
PRINTER_STATE=""
if command -v curl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  # Klipper uses lightweight tags, so --tags is required to get the full
  # "v0.13.0-662-gbd99b19b" form (without --tags we just get the short hash).
  SOURCE_VERSION=$(cd "$KLIPPER_DIR" 2>/dev/null && git describe --tags --always --dirty 2>/dev/null || true)
  if [[ -n "$SOURCE_VERSION" ]]; then
    pinfo=$(curl -s --max-time 3 http://localhost:7125/printer/info 2>/dev/null || true)
    if [[ -n "$pinfo" ]]; then
      PRINTER_STATE=$(python3 -c "import sys,json
try: print(json.loads(sys.stdin.read()).get('result',{}).get('state',''))
except Exception: pass" <<<"$pinfo" 2>/dev/null || true)
    fi
    if [[ "$PRINTER_STATE" == "ready" && ${#ACTIVE_MCU_LIST[@]} -gt 0 ]]; then
      mr_query=""
      for n in "${ACTIVE_MCU_LIST[@]}"; do
        if [[ "$n" == "mcu" ]]; then
          mr_query+="${mr_query:+&}mcu"
        else
          mr_query+="${mr_query:+&}mcu%20${n// /%20}"
        fi
      done
      mr_resp=$(curl -s --max-time 5 "http://localhost:7125/printer/objects/query?${mr_query}" 2>/dev/null || true)
      if [[ -n "$mr_resp" ]]; then
        while IFS=$'\t' read -r mname mver; do
          [[ -n "$mname" ]] && RUNNING_VERSION["$mname"]="$mver"
        done < <(python3 -c "import sys,json
try:
    d = json.loads(sys.stdin.read())
    for k,v in d.get('result',{}).get('status',{}).items():
        name = k[4:] if k.startswith('mcu ') else k
        print(f'{name}\t{v.get(\"mcu_version\",\"\")}')
except Exception: pass" <<<"$mr_resp" 2>/dev/null)
      fi
    fi
  fi
fi

# Debug info on discovery
if [[ $DEBUG -eq 1 ]]; then
  echo "[DEBUG] Resolved config files:"
  list_resolved_cfgs | sed 's/^/  - /'
  echo "[DEBUG] Included serial cfgs:"
  for f in "${INCLUDED_SERIAL_FILES[@]}"; do echo "  - $f"; done
  # Per-file parse results
  if [[ ${#PARSE_DEBUG_LINES[@]} -gt 0 ]]; then
    echo "[DEBUG] Parsed serial cfgs:"
    for l in "${PARSE_DEBUG_LINES[@]}"; do echo "  - $l"; done
  fi
  echo "[DEBUG] Active MCUs discovered (name -> source):"
  for n in "${ACTIVE_MCU_LIST[@]}"; do
    echo "  - $n -> ${MCU_SOURCE[$n]:-unknown}"
  done
fi

# Deduplicate targets while preserving order
DEDUP_TARGETS=()
seen="|"
for t in "${TARGETS[@]}"; do
  [[ -z "$t" ]] && continue
  if [[ "$seen" != *"|$t|"* ]]; then DEDUP_TARGETS+=("$t"); seen+="$t|"; fi
done
TARGETS=("${DEDUP_TARGETS[@]}")

# Build final plan per target
PLAN_ROWS=()
for name in "${TARGETS[@]}"; do
  if is_forbidden_mcu_name "$name"; then
    PLAN_ROWS+=("$name|skip|forbidden by policy (beacon/cartographer)")
    continue
  fi
  if [[ -z "${MCU_TYPE[$name]:-}" ]]; then
    PLAN_ROWS+=("$name|skip|no [mcu] section with serial/canbus_uuid found for it")
    continue
  fi
  prof=$(resolve_board_profile "$name" "${MCU_TYPE[$name]}" "${MCU_ID[$name]}" "${MCU_CFGFILE[$name]}")
  IFS='|' read -r cfg_path status detail <<< "$prof"
  if [[ "$status" != "ok" ]]; then
    PLAN_ROWS+=("$name|skip|$detail")
    continue
  fi
  # Enforce Katapult for CAN devices
  if [[ "${MCU_TYPE[$name]}" == "canbus" ]]; then
    if [[ $KATAPULT_FOUND -ne 1 ]]; then
      PLAN_ROWS+=("$name|skip|Katapult not found at ${KATAPULT_FLASH}; required for CAN flashing")
      continue
    fi
  fi
  # Skip if the MCU already reports the firmware version we'd build
  running="${RUNNING_VERSION[$name]:-}"
  if [[ -n "$running" && -n "$SOURCE_VERSION" && "$running" == "$SOURCE_VERSION" ]]; then
    PLAN_ROWS+=("$name|skip|already on $SOURCE_VERSION (target=$SOURCE_VERSION)")
    continue
  fi
  PLAN_ROWS+=("$name|flash|$cfg_path|${MCU_TYPE[$name]}|${MCU_ID[$name]}|$detail")
done

# ------------- Dry run output -------------
print_plan() {
  echo "Detected targets:" 
  for row in "${PLAN_ROWS[@]}"; do
    IFS='|' read -r name action a b c d <<< "$row"
    local src="${MCU_SOURCE[$name]:-unknown}"
    if [[ "$action" == "flash" ]]; then
      local cfg="$a"; local type="$b"; local id="$c"; local board="$d"
      echo "  - $name => FLASH"
      echo "      source: $src"
      echo "      board: $board"
      echo "      config: $cfg"
      echo "      bus: $type"
      if [[ "$type" == "serial" ]]; then
        echo "      device: $id"
        if [[ -n "${MCU_FLASH_DEVICE[$name]:-}" ]]; then
          echo "      flash_device: ${MCU_FLASH_DEVICE[$name]} (override)"
        fi
        if [[ -n "${RUNNING_VERSION[$name]:-}" ]]; then
          echo "      current_version: ${RUNNING_VERSION[$name]}"
        fi
        if [[ -n "$SOURCE_VERSION" ]]; then
          echo "      target_version: $SOURCE_VERSION"
        fi
        if [[ "$(flash_method_for_cfg "$cfg")" == "katapult" ]]; then
          echo "      flash: Katapult flashtool (${KATAPULT_FLASHTOOL})"
        else
          echo "      flash: Klipper make flash"
        fi
      elif [[ "$type" == "canbus" ]]; then
        echo "      canbus_uuid: $id"
        if [[ $KATAPULT_FOUND -eq 1 ]]; then
          echo "      flash: Katapult (${KATAPULT_FLASH})"
        else
          echo "      flash: MISSING Katapult at ${KATAPULT_FLASH} (required)"
        fi
      fi
    else
      echo "  - $name => SKIP"
      echo "      source: $src"
      echo "      reason: $a"
    fi
  done
}

if [[ $DRY_RUN -eq 1 ]]; then
  echo "[DRY RUN] No changes will be made."
  print_plan
  exit 0
fi

# ------------- Pre-checks -------------
if [[ ${#PLAN_ROWS[@]} -eq 0 ]]; then
  echo "Nothing to do. No valid targets resolved."
  exit 0
fi

# Show what we are about to do before touching anything
echo "Flashing plan:"
print_plan
echo

# Klipper source must already be checked out for `make` to work
if [[ ! -f "$KLIPPER_DIR/Makefile" ]]; then
  err "Klipper source not found at $KLIPPER_DIR (no Makefile). Clone Klipper there and retry."
  exit 12
fi

# Determine if any CAN devices will be flashed and validate Katapult/python3
HAS_CAN_FLASH=0
for row in "${PLAN_ROWS[@]}"; do
  IFS='|' read -r _ action _ type _ _ <<< "$row"
  if [[ "$action" == "flash" && "$type" == "canbus" ]]; then
    HAS_CAN_FLASH=1; break
  fi
done
if [[ $HAS_CAN_FLASH -eq 1 ]]; then
  if [[ $KATAPULT_FOUND -ne 1 ]]; then
    err "Katapult required for CAN flashing but not found at ${KATAPULT_FLASH}. Aborting."
    exit 11
  fi
  requires python3
fi

for row in "${PLAN_ROWS[@]}"; do
  IFS='|' read -r name action cfg type _ _ <<< "$row"
  if [[ "$action" == "flash" && "$type" == "serial" ]] \
     && [[ "$(flash_method_for_cfg "$cfg")" == "katapult" ]] \
     && [[ ! -f "$KATAPULT_FLASHTOOL" ]]; then
    err "$name needs Katapult's flashtool.py, not found at $KATAPULT_FLASHTOOL. Aborting."
    exit 11
  fi
done

# Require membership in 'sudo' group
if ! id -nG "$USER" | tr ' ' '\n' | grep -qx "sudo"; then
  err "This script requires your user to be a member of the 'sudo' group. Add the user to 'sudo' and re-login (new shell session)."
  exit 9
fi

# Require passwordless sudo
if ! check_passwordless_sudo; then
  err "Passwordless sudo for 'make' and 'systemctl' (or 'service') is required. Configure group-based sudoers, e.g.:
  %sudo ALL=(ALL) NOPASSWD: /usr/bin/make, /bin/systemctl, /usr/sbin/service
Then re-run this script. Aborting."
  exit 10
fi

# ------------- Flashing -------------

stop_klipper() {
  if systemctl is-active --quiet klipper; then
    sudo -n systemctl stop klipper || sudo -n service klipper stop || true
  fi
}
start_klipper() {
  sudo -n systemctl start klipper 2>/dev/null || sudo -n service klipper start 2>/dev/null || true
}

KLIPPER_STOPPED=0
ensure_klipper_started() {
  if [[ $KLIPPER_STOPPED -eq 1 ]]; then
    log "Starting Klipper service..."
    start_klipper
    KLIPPER_STOPPED=0
  fi
}
trap ensure_klipper_started EXIT INT TERM

if [[ $KEEP_KLIPPER_RUNNING -eq 0 ]]; then
  log "Stopping Klipper service..."
  stop_klipper
  KLIPPER_STOPPED=1
fi

overall_ok=0
for row in "${PLAN_ROWS[@]}"; do
  IFS='|' read -r name action cfg type id board <<< "$row"
  if [[ "$action" != "flash" ]]; then
    log "Skipping $name: $cfg"
    continue
  fi

  if [[ ! -f "$cfg" ]]; then
    warn "Config not found for $name: $cfg"
    continue
  fi

  log "\n=== $name: Building firmware (${board}) ==="
  cp -f "$cfg" "$KLIPPER_DIR/.config"
  pushd "$KLIPPER_DIR" >/dev/null
  /usr/bin/make olddefconfig
  /usr/bin/make clean
  /usr/bin/make -j$(nproc)

  # Allow a per-MCU flash_device override (e.g. mainboard talks UART at
  # runtime but flashing has to go through its native USB port).
  flash_target="${MCU_FLASH_DEVICE[$name]:-$id}"
  if [[ "$flash_target" != "$id" ]]; then
    log "Flashing $name (FLASH_DEVICE override: $flash_target)..."
  else
    log "Flashing $name ..."
  fi
  if [[ "$type" == "serial" && "$(flash_method_for_cfg "$cfg")" == "katapult" ]]; then
    if ! flash_katapult_usb "$name" "$flash_target"; then
      warn "Flashing $name failed. If it is left in Katapult, re-run this script for it."
      popd >/dev/null
      exit 3
    fi
  elif [[ "$type" == "serial" ]]; then
    # Soft-handle known dfu-util leave timing error after successful download
    set +e
    flash_log=$(mktemp)
    sudo -n /usr/bin/make flash FLASH_DEVICE="$flash_target" |& tee "$flash_log"
    rc=${PIPESTATUS[0]}
    set -e
    if (( rc != 0 )); then
      if grep -q "Error during download get_status" "$flash_log" \
         && grep -Eq "(Download done\.|File downloaded successfully)" "$flash_log"; then
        warn "DFU reported leave timing error after successful download; proceeding."
      else
        warn "Flashing $name failed (exit $rc). See log: $flash_log"
        popd >/dev/null
        exit $rc
      fi
    fi
  elif [[ "$type" == "canbus" ]]; then
    FW_BIN="$KLIPPER_DIR/out/klipper.bin"
    if [[ ! -f "$FW_BIN" ]]; then
      warn "Firmware binary not found for $name at $FW_BIN; skipping"
      popd >/dev/null
      continue
    fi
    log "Using Katapult to flash CAN device (uuid=$id)"
    python3 "$KATAPULT_FLASH" -u "$id" "$FW_BIN"
  else
    warn "Unknown bus type for $name; skipping"
    popd >/dev/null
    continue
  fi
  popd >/dev/null
  overall_ok=1
  # small delay between flashes
  sleep 3

done

if [[ $overall_ok -eq 1 ]]; then
  log "\nFirmware flashing complete."
else
  log "\nNo firmware was flashed."
fi
