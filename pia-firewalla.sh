#!/usr/bin/env bash
# ==============================================================================
# Script:        pia-firewalla.sh
# Descriptor:    Register (or reuse) a Private Internet Access (PIA) WireGuard
#                configuration and write a Firewalla VPN client profile.
#
#                Capabilities & Behavior:
#                  - Interactive multi-column numeric region selector on TTY
#                    when --region and --from-conf are omitted (ANSI colors
#                    when stderr is a TTY and NO_COLOR is unset); supports
#                    --list-regions and --region <id|country> (exact match
#                    first, then substring).
#                  - Derives sanitized profile IDs (<=11 chars, [A-Za-z0-9_])
#                    with SHA-256 collision suffixes or reuses an existing
#                    profile ID matching displayName (newest on duplicates).
#                  - Enforces strict shell hygiene (set -euo pipefail, umask 077),
#                    serializes live registration with flock, restores
#                    pia-wg.conf on EXIT, and scrubs all temp files.
#                  - Validates required WireGuard keys and host:port syntax;
#                    optionally routes missing DNS resolvers as /32 CIDRs
#                    (INCLUDE_DNS_CIDR=1).
#                  - Preserves existing <ID>.settings toggles across re-runs
#                    (seeding from REF_SETTINGS on first run) and writes
#                    .json/.settings atomically with 0600 permissions.
#                  - Redacts tokens, auth headers, and PrivateKey lines in
#                    failure logs without persisting logs to disk.
#
# Target Host:   Firewalla (pi@Firewalla)
# Usage:         ./pia-firewalla.sh [--region <id|country>] [--id <ID>] [--name <NAME>] [--from-conf]
#                ./pia-firewalla.sh --list-regions
#
# Environment Overrides:
#   WG_PROFILE_DIR    Profile output dir (default: /home/pi/.firewalla/run/wg_profile)
#   CONF_PATH         WireGuard config path (default: /home/pi/.config/pia-wg/pia.conf)
#   PIA_WG_DIR        pia-wg script dir (default: /home/pi/pia-wg)
#   REF_SETTINGS      Template .settings file for new profiles
#   KEEPALIVE         PersistentKeepalive seconds (default: 25)
#   INCLUDE_DNS_CIDR  Add missing DNS resolvers as /32 CIDRs (default: 1)
#   PIA_CONFIG_FILE   Base pia-wg.conf path
#   SERVER_LIST       PIA regions JSON (data_new.json)
#   MENU_COLS         Column count for interactive region menu (default: auto)
#   LOCK_FILE         Registration lock path (default: /dev/shm/pia-firewalla.lock)
#   NO_COLOR          Disable ANSI color output when non-empty
#
# Tags:          #firewalla #wireguard #pia #vpn #bash #automation #profiles
# ==============================================================================
set -euo pipefail
umask 077

WG_PROFILE_DIR="${WG_PROFILE_DIR:-/home/pi/.firewalla/run/wg_profile}"
CONF_PATH="${CONF_PATH:-/home/pi/.config/pia-wg/pia.conf}"
PIA_WG_DIR="${PIA_WG_DIR:-/home/pi/pia-wg}"
REF_SETTINGS="${REF_SETTINGS:-$WG_PROFILE_DIR/07F6_07F64.settings}"
KEEPALIVE="${KEEPALIVE:-25}"
INCLUDE_DNS_CIDR="${INCLUDE_DNS_CIDR:-1}"
MENU_COLS="${MENU_COLS:-}"
LOCK_FILE="${LOCK_FILE:-/dev/shm/pia-firewalla.lock}"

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

PIA_CONFIG_FILE="${PIA_CONFIG_FILE:-$(dirname "$CONF_PATH")/pia-wg.conf}"
SERVER_LIST="${SERVER_LIST:-$(dirname "$CONF_PATH")/data_new.json}"

FROM_CONF=0; PROFILE_ID=""; NAME=""; WANT=""; LIST=0; LOC_ID=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --from-conf) FROM_CONF=1; shift ;;
    --id) PROFILE_ID="${2:?--id needs a value}"; shift 2 ;;
    --region) WANT="${2:?--region needs a value}"; shift 2 ;;
    --name) NAME="${2:?--name needs a value}"; shift 2 ;;
    --list-regions) LIST=1; shift ;;
    *) echo "${C_RED}Unknown arg: $1${C_RESET}" >&2; exit 2 ;;
  esac
done
mkdir -p "$WG_PROFILE_DIR"

regions() {
  [ -s "$SERVER_LIST" ] || { echo "${C_RED}[ERROR] No server list at $SERVER_LIST; run pia-wg.sh once${C_RESET}" >&2; return 1; }
  jq -r '.regions[] | select(.servers.wg) | [.id, .name] | @tsv' "$SERVER_LIST"
}
if [ "$LIST" -eq 1 ]; then regions | sort -t$'\t' -k2; exit 0; fi

if [ -z "$WANT" ] && [ "$FROM_CONF" -eq 0 ] && [ -t 0 ]; then
  ALL="$(regions | sort -t$'\t' -k2)"
  mapfile -t ROWS <<<"$ALL"
  TOTAL="${#ROWS[@]}"
  [ "$TOTAL" -gt 0 ] || { echo "${C_RED}[ERROR] No WireGuard regions found in $SERVER_LIST${C_RESET}" >&2; exit 1; }

  COLS="${MENU_COLS:-}"
  CELL_PAD=39
  if [ -z "$COLS" ]; then
    TERM_COLS="$(tput cols 2>/dev/null || echo 156)"
    COLS=$((TERM_COLS / CELL_PAD))
    [ "$COLS" -ge 2 ] || COLS=2
    [ "$COLS" -le 4 ] || COLS=4
  fi
  ROWS_PER_COL=$(((TOTAL + COLS - 1) / COLS))

  for ((r = 0; r < ROWS_PER_COL; r++)); do
    LINE=""
    for ((c = 0; c < COLS; c++)); do
      idx=$((c * ROWS_PER_COL + r))
      if [ "$idx" -lt "$TOTAL" ]; then
        IFS=$'\t' read -r rid rname <<<"${ROWS[$idx]}"
        short_name="${rname//United States/US}"
        short_name="${short_name//United Kingdom/UK}"
        num_str="$(printf '%3d)' "$((idx + 1))")"
        name_str="$(printf '%-20.20s' "$short_name")"
        id_str="$(printf '[%-.7s]' "$rid")"
        plain_cell="${num_str} ${name_str} ${id_str}"
        colored_cell="${C_CYAN}${num_str}${C_RESET} ${C_BOLD}${name_str}${C_RESET} ${C_DIM}${id_str}${C_RESET}"
        if [ "$c" -lt "$((COLS - 1))" ]; then
          pad_len=$((CELL_PAD - ${#plain_cell}))
          [ "$pad_len" -gt 0 ] || pad_len=1
          LINE+="${colored_cell}$(printf '%*s' "$pad_len" '')"
        else
          LINE+="${colored_cell}"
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
  [ -n "$NAME" ] || NAME="PIA $LOC_NAME"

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
        if [ "$(slug "$other")" = "$PROFILE_ID" ]; then SAME=$((SAME + 1)); fi
      done <<<"$ALL"
      if [ "$SAME" -gt 1 ]; then
        PROFILE_ID="${PROFILE_ID:0:7}$(printf '%s' "$LOC_NAME" | sha256sum | cut -c1-4)"
      fi
    fi
  fi
  [ -r "$PIA_CONFIG_FILE" ] || { echo "${C_RED}[ERROR] Missing $PIA_CONFIG_FILE; run pia-wg.sh once${C_RESET}" >&2; exit 1; }
fi

[ -n "$PROFILE_ID" ] || { echo "${C_RED}[ERROR] Give --region, or --id with --from-conf${C_RESET}" >&2; exit 2; }
[[ "$PROFILE_ID" =~ ^[A-Za-z0-9_]{1,11}$ ]] || { echo "${C_RED}[ERROR] Invalid --id '$PROFILE_ID'${C_RESET}" >&2; exit 2; }

TMP_OUT=""; TMP_CFG=""; TMP_PIA_CFG=""; TMP_STAGE=""
PIA_WG_CONF_TARGET="$PIA_WG_DIR/pia-wg.conf"; PIA_WG_CONF_WAS_SYMLINK=0
cleanup() {
  local rc=$?
  if [ -n "$TMP_PIA_CFG" ] && [ -e "$TMP_PIA_CFG" ]; then
    if [ "$PIA_WG_CONF_WAS_SYMLINK" -eq 1 ] && [ -L "$PIA_WG_CONF_TARGET" ]; then
      cat "$TMP_PIA_CFG" >"$PIA_WG_CONF_TARGET" || true
      rm -f "$TMP_PIA_CFG"
    else
      mv -f "$TMP_PIA_CFG" "$PIA_WG_CONF_TARGET" || true
    fi
    TMP_PIA_CFG=""
  fi
  rm -f "$TMP_OUT" "$TMP_CFG" "$TMP_PIA_CFG" "$TMP_STAGE"
  return "$rc"
}
trap cleanup EXIT

if [ "$FROM_CONF" -eq 0 ]; then
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE"
    flock 9
  fi

  if [ -n "$LOC_ID" ]; then
    TMP_CFG="$(mktemp)"
    { cat "$PIA_CONFIG_FILE"; printf '\nLOC="%s"\n' "$LOC_ID"; } >"$TMP_CFG"
    export CONFIG="$TMP_CFG"
    if [ -r "$PIA_WG_CONF_TARGET" ]; then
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
  rm -f "$CONF_PATH"
  TMP_OUT="$(mktemp)"
  rc=0
  (cd "$PIA_WG_DIR" && CONFIG="${CONFIG:-}" ./pia-wg.sh -r -c </dev/null) >"$TMP_OUT" 2>&1 || rc=$?
  if [ -n "$TMP_PIA_CFG" ] && [ -e "$TMP_PIA_CFG" ]; then
    if [ "$PIA_WG_CONF_WAS_SYMLINK" -eq 1 ] && [ -L "$PIA_WG_CONF_TARGET" ]; then
      cat "$TMP_PIA_CFG" >"$PIA_WG_CONF_TARGET"
      rm -f "$TMP_PIA_CFG"
    else
      mv -f "$TMP_PIA_CFG" "$PIA_WG_CONF_TARGET"
    fi
    TMP_PIA_CFG=""
  fi
  if [ "$rc" -ne 0 ]; then
    echo "${C_RED}[ERROR] pia-wg.sh failed (exit=$rc)${C_RESET}" >&2
    tail -n 20 "$TMP_OUT" | sed -E 's/(pt=|token=|auth=|bearer[[:space:]]+)[^&[:space:]]+/\1REDACTED/gi; s/(PrivateKey[[:space:]]*=[[:space:]]*).*/\1REDACTED/i' >&2
    exit "$rc"
  fi
fi
[ -s "$CONF_PATH" ] || { echo "${C_RED}[ERROR] Missing or empty $CONF_PATH${C_RESET}" >&2; exit 1; }

python3 - "$CONF_PATH" "$WG_PROFILE_DIR" "$REF_SETTINGS" "$PROFILE_ID" "$NAME" "$KEEPALIVE" "$INCLUDE_DNS_CIDR" <<'PY'
import ipaddress, json, os, sys, time

conf, pdir, ref, pid, region, keepalive, inc_dns = sys.argv[1:8]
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
if not host or not port.isdigit():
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
elif region:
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
