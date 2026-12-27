#!/usr/bin/env bash
# ==============================================================================
# Script:        pia-firewalla.sh
# Descriptor:    Register (or reuse) a Private Internet Access (PIA) WireGuard
#                configuration and write a Firewalla VPN client profile.
#
#                Capabilities & Behavior:
#                  - Interactive prompt when $PIA_WG_DIR/pia-wg.sh is missing
#                    on a TTY (supports .tar.gz archive URLs or git repos, with
#                    optional SHA-256 verification).
#                  - Interactive multi-column numeric region selector on TTY
#                    with per-column width alignment when --region and
#                    --from-conf are omitted (ANSI colors when stderr is a TTY
#                    and NO_COLOR is unset); supports --list-regions and
#                    --region <id|country> (exact match first, then substring).
#                  - Checks SERVER_LIST staleness (SERVER_LIST_MAX_AGE_DAYS)
#                    and refreshes it directly from PIA's v6 server list JSON
#                    endpoint (not through pia-wg.sh), validating WireGuard
#                    region count with jq before same-filesystem atomic
#                    replacement and keeping the prior list on failure.
#                  - Retries WireGuard registration once after a "bad token"
#                    rejection using PIA_PASSWORD from pia-wg.conf or an
#                    interactive TTY prompt (without saving it), restoring the
#                    cached token only if this run moved it and re-login fails.
#                  - Derives sanitized profile IDs (<=11 chars, [A-Za-z0-9_])
#                    with SHA-256 collision suffixes or reuses an existing
#                    profile ID matching displayName (newest on duplicates),
#                    refusing overwrites of differently named profiles.
#                  - Enforces strict shell hygiene (set -euo pipefail, umask 077),
#                    clears inherited CONFIG, serializes live registration with
#                    flock, restores pia.conf backup on failure/signals until
#                    dropped after success, restores pia-wg.conf on EXIT when
#                    enabled, and scrubs temp files/dirs during cleanup.
#                  - Validates required WireGuard keys and host:port syntax;
#                    optionally routes missing DNS resolvers as /32 CIDRs
#                    (INCLUDE_DNS_CIDR=1).
#                  - Preserves existing <ID>.settings toggles and app renames
#                    across re-runs (updating displayName when --name is passed
#                    or current displayName starts with "PIA "), seeding from
#                    REF_SETTINGS on first run, and writing atomically (0600).
#                  - Redacts tokens, bearer/Basic auth headers, and PrivateKey
#                    lines in failure logs; prints actionable cached-token
#                    re-auth guidance on registration failure; temp output is
#                    removed on cleanup (may persist after SIGKILL or power loss).
#
# Target Host:   Firewalla (pi@Firewalla)
# Usage:         ./pia-firewalla.sh [--region <id|country>] [--id <ID>] [--name <NAME>] [--from-conf]
#                ./pia-firewalla.sh --list-regions
#
# Environment Overrides:
#   WG_PROFILE_DIR            Profile output dir (default: /home/pi/.firewalla/run/wg_profile)
#   CONF_PATH                 WireGuard config path (default: /home/pi/.config/pia-wg/pia.conf)
#   PIA_WG_DIR                pia-wg script dir (default: /home/pi/pia-wg)
#   PIA_WG_REPO_URL           Optional default .tar.gz or git repo URL for pia-wg
#   PIA_WG_SHA256             Optional expected SHA-256 hex digest for tarball
#   REF_SETTINGS              Template .settings file for new profiles
#   KEEPALIVE                 PersistentKeepalive seconds (default: 25)
#   INCLUDE_DNS_CIDR          Add missing DNS resolvers as /32 CIDRs (default: 1)
#   PIA_CONFIG_FILE           Base pia-wg.conf path
#   SERVER_LIST               PIA regions JSON (data_new.json)
#   SERVER_LIST_MAX_AGE_DAYS  Refresh threshold in days (default: 7; 0 disables)
#   PIA_TOKEN_FILE            Cached token path (default: /home/pi/.config/pia-wg/token)
#   MENU_COLS                 Column count for interactive region menu (default: auto, up to 5)
#   LOCK_FILE                 Registration lock path (default: /dev/shm/pia-firewalla.lock)
#   MANAGE_PIA_WG_CONF        Rewrite LOC= in $PIA_WG_DIR/pia-wg.conf during registration (default: 0)
#   NO_COLOR                  Disable ANSI color output when non-empty
#
# Tags:          #firewalla #wireguard #pia #vpn #bash #automation #profiles
# ==============================================================================
set -euo pipefail
umask 077

# Clear inherited CONFIG so stray caller env vars cannot hijack pia-wg.sh.
unset CONFIG || true

WG_PROFILE_DIR="${WG_PROFILE_DIR:-/home/pi/.firewalla/run/wg_profile}"
CONF_PATH="${CONF_PATH:-/home/pi/.config/pia-wg/pia.conf}"
PIA_WG_DIR="${PIA_WG_DIR:-/home/pi/pia-wg}"
PIA_WG_REPO_URL="${PIA_WG_REPO_URL:-}"
PIA_WG_SHA256="${PIA_WG_SHA256:-}"
REF_SETTINGS="${REF_SETTINGS:-$WG_PROFILE_DIR/07F6_07F64.settings}"
KEEPALIVE="${KEEPALIVE:-25}"
INCLUDE_DNS_CIDR="${INCLUDE_DNS_CIDR:-1}"
SERVER_LIST_MAX_AGE_DAYS="${SERVER_LIST_MAX_AGE_DAYS:-7}"
PIA_TOKEN_FILE="${PIA_TOKEN_FILE:-/home/pi/.config/pia-wg/token}"
MENU_COLS="${MENU_COLS:-}"
LOCK_FILE="${LOCK_FILE:-/dev/shm/pia-firewalla.lock}"
MANAGE_PIA_WG_CONF="${MANAGE_PIA_WG_CONF:-0}"

if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_CYAN=$'\033[36m'
  C_GREEN=$'\033[32m'
  C_DIM=$'\033[90m'
  C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'
else
  C_RESET=""; C_BOLD=""; C_CYAN=""; C_GREEN=""; C_DIM=""; C_YELLOW=""; C_RED=""
fi

info() { printf '%s[pia-firewalla]%s %s\n' "$C_DIM" "$C_RESET" "$*" >&2; }

PIA_CONFIG_FILE="${PIA_CONFIG_FILE:-$(dirname "$CONF_PATH")/pia-wg.conf}"
SERVER_LIST="${SERVER_LIST:-$(dirname "$CONF_PATH")/data_new.json}"

FROM_CONF=0; PROFILE_ID=""; NAME=""; NAME_EXPLICIT=0; WANT=""; LIST=0; LOC_ID=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --from-conf) FROM_CONF=1; shift ;;
    --id) PROFILE_ID="${2:?--id needs a value}"; shift 2 ;;
    --region) WANT="${2:?--region needs a value}"; shift 2 ;;
    --name) NAME="${2:?--name needs a value}"; NAME_EXPLICIT=1; shift 2 ;;
    --list-regions) LIST=1; shift ;;
    *) echo "${C_RED}Unknown arg: $1${C_RESET}" >&2; exit 2 ;;
  esac
done
mkdir -p "$WG_PROFILE_DIR"

info "PIA -> Firewalla WireGuard profile builder"

TMP_OUT=""; TMP_CFG=""; TMP_PIA_CFG=""; TMP_STAGE=""; TMP_CONF_BAK=""; TMP_INSTALL_DIR=""; TOKEN_MOVED=0
PIA_WG_CONF_TARGET="$PIA_WG_DIR/pia-wg.conf"; PIA_WG_CONF_WAS_SYMLINK=0
cleanup() {
  local rc=$?
  if [ -n "$TMP_CONF_BAK" ] && [ -s "$TMP_CONF_BAK" ]; then
    mv -f "$TMP_CONF_BAK" "$CONF_PATH" || true
    TMP_CONF_BAK=""
  fi
  if [ "$TOKEN_MOVED" -eq 1 ] && [ -e "$PIA_TOKEN_FILE.rejected" ] && [ ! -s "$PIA_TOKEN_FILE" ]; then
    mv -f "$PIA_TOKEN_FILE.rejected" "$PIA_TOKEN_FILE" || true
  fi
  if [ -n "$TMP_PIA_CFG" ] && [ -e "$TMP_PIA_CFG" ]; then
    if [ "$PIA_WG_CONF_WAS_SYMLINK" -eq 1 ] && [ -L "$PIA_WG_CONF_TARGET" ]; then
      cat "$TMP_PIA_CFG" >"$PIA_WG_CONF_TARGET" || true
      rm -f "$TMP_PIA_CFG"
    else
      mv -f "$TMP_PIA_CFG" "$PIA_WG_CONF_TARGET" || true
    fi
    TMP_PIA_CFG=""
  fi
  rm -rf "$TMP_INSTALL_DIR"
  rm -f "$TMP_OUT" "$TMP_CFG" "$TMP_PIA_CFG" "$TMP_STAGE" "$TMP_CONF_BAK"
  return "$rc"
}
trap cleanup EXIT

install_pia_wg_interactive() {
  if [ ! -t 0 ]; then
    echo "${C_RED}[ERROR] Missing $PIA_WG_DIR/pia-wg.sh (run interactively to install)${C_RESET}" >&2
    return 1
  fi

  local reply=""
  printf '%s%s/pia-wg.sh not found. Download and install pia-wg now? [y/N]: %s' \
    "$C_YELLOW" "$PIA_WG_DIR" "$C_RESET" >&2
  IFS= read -r reply || return 1
  case "${reply,,}" in
    y|yes) ;;
    *) echo "${C_DIM}Skipping pia-wg installation.${C_RESET}" >&2; return 1 ;;
  esac

  local url="${PIA_WG_REPO_URL:-}"
  if [ -z "$url" ]; then
    printf '%sEnter pia-wg archive/repo URL (.tar.gz or .git): %s' "$C_CYAN" "$C_RESET" >&2
    IFS= read -r url || return 1
  fi
  [ -n "$url" ] || { echo "${C_RED}[ERROR] No URL provided.${C_RESET}" >&2; return 1; }

  info "Installing pia-wg into $PIA_WG_DIR..."
  TMP_INSTALL_DIR="$(mktemp -d)"

  mkdir -p "$PIA_WG_DIR"

  case "$url" in
    *.git|git@*)
      command -v git >/dev/null 2>&1 || { echo "${C_RED}[ERROR] git is required for repo URLs.${C_RESET}" >&2; return 1; }
      git clone --depth 1 "$url" "$PIA_WG_DIR"
      ;;
    *)
      local archive="$TMP_INSTALL_DIR/pia-wg.tar.gz"
      if command -v curl >/dev/null 2>&1; then
        curl -fsSL --proto '=https' --tlsv1.2 "$url" -o "$archive"
      elif command -v wget >/dev/null 2>&1; then
        case "$url" in
          https://*) wget --https-only -qO "$archive" "$url" ;;
          *) echo "${C_RED}[ERROR] wget install requires an https:// URL.${C_RESET}" >&2; return 1 ;;
        esac
      else
        echo "${C_RED}[ERROR] curl or wget is required.${C_RESET}" >&2
        return 1
      fi

      if [ -n "$PIA_WG_SHA256" ]; then
        info "Verifying archive SHA-256..."
        echo "$PIA_WG_SHA256  $archive" | sha256sum -c - >/dev/null
      else
        echo "${C_YELLOW}[WARN] Installing archive without PIA_WG_SHA256 verification.${C_RESET}" >&2
      fi

      local top_entry strip_args=()
      top_entry="$(tar -tzf "$archive" | head -n 1 || true)"
      case "$top_entry" in
        */*) strip_args=(--strip-components=1) ;;
      esac
      tar -xzf "$archive" -C "$PIA_WG_DIR" "${strip_args[@]}"
      ;;
  esac

  [ -s "$PIA_WG_DIR/pia-wg.sh" ] || { echo "${C_RED}[ERROR] pia-wg.sh still missing after install.${C_RESET}" >&2; return 1; }
  chmod +x "$PIA_WG_DIR/pia-wg.sh"
  rm -rf "$TMP_INSTALL_DIR"; TMP_INSTALL_DIR=""
  info "pia-wg installed."
}

refresh_server_list_if_stale() {
  [ "$SERVER_LIST_MAX_AGE_DAYS" -gt 0 ] 2>/dev/null || return 0
  command -v curl >/dev/null 2>&1 || return 0
  command -v jq >/dev/null 2>&1 || return 0

  local max_age_sec=$((SERVER_LIST_MAX_AGE_DAYS * 86400))
  local now mtime age is_stale=0
  now="$(date +%s)"

  if [ ! -s "$SERVER_LIST" ]; then
    is_stale=1
  else
    mtime="$(stat -c %Y "$SERVER_LIST" 2>/dev/null || stat -f %m "$SERVER_LIST" 2>/dev/null || echo 0)"
    age=$((now - mtime))
    [ "$age" -ge "$max_age_sec" ] && is_stale=1
  fi
  [ "$is_stale" -eq 1 ] || return 0

  info "Refreshing stale PIA server list ($SERVER_LIST)..."
  mkdir -p "$(dirname "$SERVER_LIST")"
  TMP_STAGE="$(mktemp)"; TMP_OUT="$(mktemp "$SERVER_LIST.XXXXXX")"
  if curl -fsS --proto '=https' --max-time 15 -o "$TMP_STAGE" \
       https://serverlist.piaservers.net/vpninfo/servers/v6 &&
     head -n 1 "$TMP_STAGE" >"$TMP_OUT" &&
     jq -e '[.regions[] | select(.servers.wg)] | length > 30' "$TMP_OUT" >/dev/null 2>&1; then
    mv -f "$TMP_OUT" "$SERVER_LIST"
    info "PIA server list refreshed."
  else
    echo "${C_YELLOW}[WARN] Server list refresh failed; keeping the previous list.${C_RESET}" >&2
  fi
  rm -f "$TMP_STAGE" "$TMP_OUT"
  TMP_STAGE=""; TMP_OUT=""
}

if [ "$FROM_CONF" -eq 0 ]; then
  if [ -s "$PIA_WG_DIR/pia-wg.sh" ]; then
    info "pia-wg found at $PIA_WG_DIR/pia-wg.sh"
  else
    info "pia-wg missing; prompting to install..."
    install_pia_wg_interactive
  fi
  refresh_server_list_if_stale
fi

regions() {
  [ -s "$SERVER_LIST" ] || { echo "${C_RED}[ERROR] No server list at $SERVER_LIST; run pia-wg.sh once${C_RESET}" >&2; return 1; }
  jq -r '.regions[] | select(.servers.wg) | [.id, .name] | @tsv' "$SERVER_LIST"
}
if [ "$LIST" -eq 1 ]; then regions | sort -t$'\t' -k2; exit 0; fi

if [ -z "$WANT" ] && [ "$FROM_CONF" -eq 0 ] && [ -t 0 ]; then
  info "Loading WireGuard regions..."
  ALL="$(regions | sort -t$'\t' -k2)"
  mapfile -t ROWS <<<"$ALL"
  TOTAL="${#ROWS[@]}"
  [ "$TOTAL" -gt 0 ] || { echo "${C_RED}[ERROR] No WireGuard regions found in $SERVER_LIST${C_RESET}" >&2; exit 1; }

  COLS="${MENU_COLS:-}"
  if [ -z "$COLS" ]; then
    TERM_COLS="$(tput cols 2>/dev/null || echo 140)"
    COLS=$((TERM_COLS / 30))
    [ "$COLS" -ge 2 ] || COLS=2
    [ "$COLS" -le 5 ] || COLS=5
  fi
  ROWS_PER_COL=$(((TOTAL + COLS - 1) / COLS))

  CELL_PLAIN=(); CELL_COLOR=(); COL_WIDTH=()
  for ((c = 0; c < COLS; c++)); do COL_WIDTH[c]=0; done

  for ((idx = 0; idx < TOTAL; idx++)); do
    IFS=$'\t' read -r rid rname <<<"${ROWS[$idx]}"
    short_name="${rname//United States/US}"
    short_name="${short_name//United Kingdom/UK}"
    num_str="$(printf '%3d)' "$((idx + 1))")"
    name_str="$(printf '%-16.16s' "$short_name")"
    id_str="$(printf '[%-.6s]' "$rid")"
    plain="${num_str} ${name_str} ${id_str}"
    colored="${C_CYAN}${num_str}${C_RESET} ${C_BOLD}${name_str}${C_RESET} ${C_DIM}${id_str}${C_RESET}"
    CELL_PLAIN[idx]="$plain"; CELL_COLOR[idx]="$colored"
    c=$((idx / ROWS_PER_COL))
    [ "$c" -lt "$COLS" ] || c=$((COLS - 1))
    w="${#plain}"
    [ "$w" -gt "${COL_WIDTH[c]}" ] && COL_WIDTH[c]="$w"
  done

  for ((r = 0; r < ROWS_PER_COL; r++)); do
    LINE=""
    for ((c = 0; c < COLS; c++)); do
      idx=$((c * ROWS_PER_COL + r))
      if [ "$idx" -lt "$TOTAL" ]; then
        LINE+="${CELL_COLOR[idx]}"
        if [ "$c" -lt "$((COLS - 1))" ]; then
          pad_len=$((COL_WIDTH[c] - ${#CELL_PLAIN[idx]} + 3))
          [ "$pad_len" -ge 3 ] || pad_len=3
          LINE+="$(printf '%*s' "$pad_len" '')"
        fi
      fi
    done
    printf '%s\n' "$LINE" >&2
  done

  printf '%sSelect region [1-%d]: %s' "$C_GREEN" "$TOTAL" "$C_RESET" >&2
  read -r PICK || { echo "" >&2; echo "${C_RED}[ERROR] No selection made${C_RESET}" >&2; exit 2; }
  [[ "$PICK" =~ ^[1-9][0-9]{0,3}$ ]] && [ "$PICK" -le "$TOTAL" ] || { echo "${C_RED}[ERROR] Invalid selection '$PICK'${C_RESET}" >&2; exit 2; }
  IFS=$'\t' read -r WANT _ <<<"${ROWS[$((PICK - 1))]}"
fi

if [ "$FROM_CONF" -eq 0 ] && [ -z "$WANT" ]; then
  echo "${C_RED}[ERROR] Give --region (or run interactively), or use --from-conf with --id${C_RESET}" >&2
  exit 2
fi

if [ -n "$WANT" ]; then
  [ "$FROM_CONF" -eq 0 ] || { echo "${C_RED}[ERROR] --region cannot be used with --from-conf${C_RESET}" >&2; exit 2; }
  ALL="$(regions)"
  HITS="$(awk -F'\t' -v w="${WANT,,}" 'tolower($1)==w || tolower($2)==w' <<<"$ALL")"
  [ -n "$HITS" ] || HITS="$(awk -F'\t' -v w="${WANT,,}" 'index(tolower($2), w)' <<<"$ALL")"
  if [ -z "$HITS" ] || [ "$(wc -l <<<"$HITS")" -ne 1 ]; then
    echo "${C_RED}[ERROR] '$WANT' does not match exactly one region. ${HITS:-Try --list-regions}${C_RESET}" >&2
    exit 2
  fi
  IFS=$'\t' read -r LOC_ID LOC_NAME <<<"$HITS"
  [[ "$LOC_ID" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "${C_RED}[ERROR] Unsafe region ID '$LOC_ID'${C_RESET}" >&2; exit 1; }
  [ -n "$NAME" ] || NAME="PIA $LOC_NAME"
  info "Region: $LOC_NAME ($LOC_ID)"

  if [ -z "$PROFILE_ID" ]; then
    OLD=""
    for f in "$WG_PROFILE_DIR"/*.settings; do
      [ -f "$f" ] || continue
      [ "$(jq -r '.displayName // empty' "$f" 2>/dev/null || true)" = "$NAME" ] || continue
      if [ -n "$OLD" ]; then
        echo "${C_YELLOW}[WARN] More than one profile is named '$NAME'; delete the extra one in the app${C_RESET}" >&2
      fi
      if [ -z "$OLD" ] || [ "$f" -nt "$OLD" ]; then OLD="$f"; fi
    done
    if [ -n "$OLD" ]; then
      PROFILE_ID="$(basename "$OLD" .settings)"
    else
      slug() { printf '%s' "$1" | tr -cd 'A-Za-z0-9' | cut -c1-11; }
      PROFILE_ID="$(slug "$LOC_NAME")"
      SAME=0
      while IFS=$'\t' read -r _ other; do
        [ "$(slug "$other")" = "$PROFILE_ID" ] && SAME=$((SAME + 1))
      done <<<"$ALL"
      if [ "$SAME" -gt 1 ]; then
        PROFILE_ID="${PROFILE_ID:0:7}$(printf '%s' "$LOC_NAME" | sha256sum | cut -c1-4)"
      fi
      existing_settings="$WG_PROFILE_DIR/$PROFILE_ID.settings"
      if [ -f "$existing_settings" ]; then
        existing_name="$(jq -r '.displayName // empty' "$existing_settings" 2>/dev/null || true)"
        if [ -n "$existing_name" ] && [ "$existing_name" != "$NAME" ]; then
          echo "${C_RED}[ERROR] Profile ID $PROFILE_ID already belongs to '$existing_name'; re-run with --id <ID> to update and keep your name${C_RESET}" >&2
          exit 1
        fi
      fi
    fi
  fi
  [ -r "$PIA_CONFIG_FILE" ] || { echo "${C_RED}[ERROR] Missing $PIA_CONFIG_FILE; run pia-wg.sh once${C_RESET}" >&2; exit 1; }
fi

[ -n "$PROFILE_ID" ] || { echo "${C_RED}[ERROR] Give --region, or --id with --from-conf${C_RESET}" >&2; exit 2; }
[[ "$PROFILE_ID" =~ ^[A-Za-z0-9_]{1,11}$ ]] || { echo "${C_RED}[ERROR] Invalid --id '$PROFILE_ID'${C_RESET}" >&2; exit 2; }

if [ "$FROM_CONF" -eq 0 ]; then
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE"
    flock 9
  fi

  info "Registering PIA WireGuard config..."
  if [ -n "$LOC_ID" ]; then
    TMP_CFG="$(mktemp)"
    { cat "$PIA_CONFIG_FILE"; printf '\nLOC="%s"\n' "$LOC_ID"; } >"$TMP_CFG"
    export CONFIG="$TMP_CFG"
    if [ "$MANAGE_PIA_WG_CONF" = "1" ] && [ -r "$PIA_WG_CONF_TARGET" ]; then
      [ -L "$PIA_WG_CONF_TARGET" ] && PIA_WG_CONF_WAS_SYMLINK=1
      TMP_PIA_CFG="$(mktemp)"
      cat "$PIA_WG_CONF_TARGET" >"$TMP_PIA_CFG"
      TMP_STAGE="$(mktemp)"
      { grep -v '^LOC=' "$TMP_PIA_CFG" || true; printf 'LOC="%s"\n' "$LOC_ID"; } >"$TMP_STAGE"
      if [ "$PIA_WG_CONF_WAS_SYMLINK" -eq 1 ]; then
        cat "$TMP_STAGE" >"$PIA_WG_CONF_TARGET"
        rm -f "$TMP_STAGE"
        TMP_STAGE=""
      else
        mv -f "$TMP_STAGE" "$PIA_WG_CONF_TARGET"
        TMP_STAGE=""
      fi
    fi
  fi
  if [ -s "$CONF_PATH" ]; then
    TMP_CONF_BAK="$(mktemp)"
    cp -p "$CONF_PATH" "$TMP_CONF_BAK"
  fi
  rm -f "$CONF_PATH"
  TMP_OUT="$(mktemp)"
  run_pia_wg() {
    rc=0
    (cd "$PIA_WG_DIR" && CONFIG="${CONFIG:-}" ./pia-wg.sh -r -c </dev/null) >"$TMP_OUT" 2>&1 || rc=$?
  }
  run_pia_wg
  # Rejected token: log in again and retry once. Other failures leave the token alone.
  if [ "$rc" -ne 0 ] && [ -s "$PIA_TOKEN_FILE" ] && grep -q 'bad token' "$TMP_OUT"; then
    NEW_PASS="${PIA_PASSWORD:-}"; PASS_SAVED=0
    if grep -Eq "^[[:space:]]*PIA_PASSWORD=[\"']?[^\"'[:space:]]" "$PIA_CONFIG_FILE"; then PASS_SAVED=1; fi
    if [ "$PASS_SAVED" -eq 0 ] && [ -z "$NEW_PASS" ] && [ -t 0 ]; then
      read -rsp "PIA token rejected. PIA password (not saved): " NEW_PASS || NEW_PASS=""
      echo >&2
    fi
    if [ "$PASS_SAVED" -eq 1 ] || [ -n "$NEW_PASS" ]; then
      info "PIA token rejected; requesting a new one..."
      mv -f "$PIA_TOKEN_FILE" "$PIA_TOKEN_FILE.rejected"
      TOKEN_MOVED=1
      if [ -n "$NEW_PASS" ]; then export PIA_PASSWORD="$NEW_PASS"; fi
      run_pia_wg
      unset PIA_PASSWORD NEW_PASS
      # Keep the new token if login produced one; otherwise put the old one back.
      if [ -s "$PIA_TOKEN_FILE" ] && [ "$(cat "$PIA_TOKEN_FILE")" != "null" ]; then
        rm -f "$PIA_TOKEN_FILE.rejected"
        TOKEN_MOVED=0
      else
        mv -f "$PIA_TOKEN_FILE.rejected" "$PIA_TOKEN_FILE"
        TOKEN_MOVED=0
      fi
    fi
  fi
  if [ "$rc" -ne 0 ]; then
    echo "${C_RED}[ERROR] pia-wg.sh failed (exit=$rc)${C_RESET}" >&2
    tail -n 20 "$TMP_OUT" | sed -E 's/(pt=|token=|auth=|bearer[[:space:]]+|basic[[:space:]]+)[^&[:space:]]+/\1REDACTED/gi; s/(PrivateKey[[:space:]]*=[[:space:]]*).*/\1REDACTED/i' >&2
    if [ -e "$PIA_TOKEN_FILE" ]; then
      echo "${C_YELLOW}[HINT] Cached PIA token may be expired/rejected ($PIA_TOKEN_FILE). Remove it and run: (cd $PIA_WG_DIR && ./pia-wg.sh -r -c)${C_RESET}" >&2
    fi
    exit "$rc"
  fi
fi
[ -s "$CONF_PATH" ] || { echo "${C_RED}[ERROR] Missing or empty $CONF_PATH${C_RESET}" >&2; exit 1; }
# Registration succeeded: drop the backup so cleanup does not restore it.
rm -f "$TMP_CONF_BAK"; TMP_CONF_BAK=""

info "Writing Firewalla profile ($PROFILE_ID)..."
python3 - "$CONF_PATH" "$WG_PROFILE_DIR" "$REF_SETTINGS" "$PROFILE_ID" "$NAME" "$NAME_EXPLICIT" "$KEEPALIVE" "$INCLUDE_DNS_CIDR" <<'PY'
import ipaddress, json, os, sys, time

conf, pdir, ref, pid, region, name_explicit, keepalive, inc_dns = sys.argv[1:9]
kv = {}
with open(conf, encoding="utf-8") as f:
    for line in map(str.strip, f):
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            kv[k.strip().lower()] = v.strip()

missing = [k for k in ("privatekey", "address", "publickey", "endpoint", "allowedips") if not kv.get(k)]
if missing:
    sys.exit(f"[ERROR] {conf} is missing: {', '.join(missing)}")

def split(v):
    return [x.strip() for x in v.split(",") if x.strip()]

dns, allowed = split(kv.get("dns", "")), split(kv["allowedips"])
if inc_dns == "1":
    nets = [ipaddress.ip_network(a, strict=False) for a in allowed]
    for d in dns:
        ip = ipaddress.ip_address(d)
        if not any(ip in n for n in nets):
            allowed.append(f"{ip}/{ip.max_prefixlen}")

host, _, port = kv["endpoint"].rpartition(":")
if not host or not port.isdigit() or not (1 <= int(port) <= 65535):
    sys.exit(f"[ERROR] Invalid endpoint: {kv['endpoint']}")
profile = {
    "peers": [{"publicKey": kv["publickey"], "endpoint": kv["endpoint"],
               "persistentKeepalive": int(keepalive), "allowedIPs": allowed}],
    "addresses": split(kv["address"]),
    "privateKey": kv["privatekey"],
    "dns": dns,
}

def load(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return None

spath = os.path.join(pdir, pid + ".settings")
settings = load(spath)
if settings is None:
    settings = load(ref) or {}
    settings["serverSubnets"] = []
    if "createdDate" in settings:
        try:
            unit = 1000 if float(settings["createdDate"]) > 1e11 else 1
        except (TypeError, ValueError):
            unit = 1
        settings["createdDate"] = int(time.time() * unit)
    settings["displayName"] = region or pid
elif region and (name_explicit == "1" or str(settings.get("displayName", "")).startswith("PIA ")):
    settings["displayName"] = region
settings.update(serverDDNS=host, serverVPNPort=int(port), subtype="wireguard")

for path, data in ((os.path.join(pdir, pid + ".json"), profile), (spath, settings)):
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
print(f"PROFILE_ID={pid} DISPLAY_NAME={settings.get('displayName')}")
PY
echo "${C_GREEN}Toggle the VPN client off and on in Firewalla to load the new config.${C_RESET}"
