#!/usr/bin/env bash
# ==============================================================================
# Script:        pia-wg-health.sh
# Descriptor:    Monitors active vpn_* WireGuard interfaces (handshake age + ping).
#                Defaults to ALLOW_AUTO_REGEN=1; when AUTO_REGEN_PROFILES is
#                empty, all active vpn_* interfaces are eligible to regenerate
#                after MAX_FAILS_BEFORE_REGEN consecutive failures. When
#                AUTO_REGEN_PROFILES is non-empty, only listed profiles are
#                eligible. Resolves region/name dynamically from
#                <profile>.settings displayName + --list-regions (fails closed
#                on 0 or >1 matches; no .tsv sidecar required).
#
# Target Host:   Firewalla (pi@Firewalla)
# Usage:         ALLOW_AUTO_REGEN=0 /home/pi/scripts/pia-wg-health.sh
#                /home/pi/scripts/pia-wg-health.sh
#                AUTO_REGEN_PROFILES="Switzerland CHStreaming" /home/pi/scripts/pia-wg-health.sh
#
# Cron (~/.firewalla/config/user_crontab, merged via update_crontab.sh):
#   */5 * * * * /usr/bin/flock -n /dev/shm/pia-wg-health.lock env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin ALLOW_AUTO_REGEN=0 AUTO_REGEN_PROFILES=Switzerland /home/pi/scripts/pia-wg-health.sh 2>&1 | /usr/bin/logger -t pia-wg-health -p local0.info
#
# Environment Overrides:
#   WG_PROFILE_DIR          Profile dir (default: /home/pi/.firewalla/run/wg_profile)
#   STATE_DIR               Failure counter dir (default: /dev/shm/pia-wg-state)
#   REGEN_SCRIPT            Path to pia-firewalla.sh (default: /home/pi/pia-firewalla.sh)
#   LOCK_FILE               Self-lock path (default: /dev/shm/pia-wg-health.self.lock)
#   ALLOW_AUTO_REGEN        Enable auto-regen when 1 (default: 1)
#   AUTO_REGEN_PROFILES     Space-separated allowlist (default: empty = all active)
#   MAX_AGE_SEC             Max WireGuard handshake age in seconds (default: 300)
#   MAX_FAILS_BEFORE_REGEN  Consecutive failures before regen (default: 3)
#   REGEN_COOLDOWN_SEC      Minimum seconds between regen attempts (default: 3600)
#   PING_TARGET             Ping target IP (default: 1.1.1.1)
#   PING_COUNT              Ping packet count (default: 1)
#   PING_TIMEOUT_SEC        Ping timeout in seconds (default: 2)
#
# Install:
#   chmod +x /home/pi/scripts/pia-wg-health.sh
#   bash -n /home/pi/scripts/pia-wg-health.sh
#
# Tags:          #firewalla #wireguard #pia #healthcheck #watchdog #cron #bash
# ==============================================================================
set -euo pipefail
umask 077
export HOME="${HOME:-/home/pi}"   # cron uses env -i; pia-wg needs HOME
PIA_DIR="${PIA_DIR:-$HOME/.config/pia-wg}"

WG_PROFILE_DIR="${WG_PROFILE_DIR:-/home/pi/.firewalla/run/wg_profile}"
STATE_DIR="${STATE_DIR:-/dev/shm/pia-wg-state}"
REGEN_SCRIPT="${REGEN_SCRIPT:-/home/pi/pia-firewalla.sh}"
LOCK_FILE="${LOCK_FILE:-/dev/shm/pia-wg-health.self.lock}"
ALLOW_AUTO_REGEN="${ALLOW_AUTO_REGEN:-1}"
AUTO_REGEN_PROFILES="${AUTO_REGEN_PROFILES:-}"
MAX_AGE_SEC="${MAX_AGE_SEC:-300}"
MAX_FAILS_BEFORE_REGEN="${MAX_FAILS_BEFORE_REGEN:-3}"
PING_TARGET="${PING_TARGET:-1.1.1.1}"
PING_COUNT="${PING_COUNT:-1}"
PING_TIMEOUT_SEC="${PING_TIMEOUT_SEC:-2}"

if command -v flock >/dev/null 2>&1; then
  exec 8>"$LOCK_FILE"
  flock -n 8 || exit 0
fi

mkdir -p "$STATE_DIR"

log_msg() {
  case "$*" in
    ERROR\ *|WARN\ *) printf '%s\n' "$*" >&2 ;;
    *)                printf '%s\n' "$*" ;;
  esac
}

resolve_pia_target() {
  local profile="${1#vpn_}"
  local settings_path="${WG_PROFILE_DIR}/${profile}.settings"
  local display_name="" list_out="" matches="" region="" name=""

  if [[ -r "$settings_path" ]]; then
    display_name="$(
      python3 - "$settings_path" 2>/dev/null <<'PY'
import json, re, sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(0)
raw = data.get("displayName") or data.get("display_name") or data.get("name") or ""
if isinstance(raw, str):
    print(re.sub(r'^PIA\s+', '', raw.strip()))
PY
    )"
  fi

  list_err_file="$(mktemp)"
  list_out="$("$REGEN_SCRIPT" --list-regions 2>"$list_err_file" | tr -d '\r' || true)"
  list_err="$(tr '\n' ';' <"$list_err_file" | sed 's/;*$//')"
  rm -f "$list_err_file"
  if [[ -z "$list_out" ]]; then
    log_msg "ERROR REGEN_FAIL profile=$profile reason=empty_region_list displayName=${display_name} err=${list_err:-none}"
    return 1
  fi

  matches="$(
    awk -F'\t' -v p="$profile" -v dn="$display_name" '
      function norm(s) { gsub(/[^A-Za-z0-9]/, "", s); return tolower(s) }
      function count_lines(s,    n, arr) {
        if (s == "") return 0
        n = split(s, arr, "\n")
        return (arr[n] == "" ? n - 1 : n)
      }
      {
        id = $1; lbl = $2
        if (id == "" || lbl == "") next
        row = id "\t" lbl "\n"
        if (dn != "" && (id == dn || lbl == dn))                        exact   = exact row
        if (dn != "" && (norm(id) == norm(dn) || norm(lbl) == norm(dn))) norm_dn = norm_dn row
        if (id == p || norm(id) == norm(p))                             prof_m  = prof_m row
      }
      END {
        if (count_lines(exact) == 1)   { printf "%s", exact;   exit }
        if (count_lines(norm_dn) == 1) { printf "%s", norm_dn; exit }
        if (count_lines(prof_m) == 1)  { printf "%s", prof_m;  exit }
        if (dn != "" && exact != "")   { printf "%s", exact;   exit }
        if (dn != "" && norm_dn != "") { printf "%s", norm_dn; exit }
        if (prof_m != "")              { printf "%s", prof_m;  exit }
      }
    ' <<<"$list_out"
  )"

  if [[ "$(printf '%s\n' "$matches" | sed '/^$/d' | wc -l)" -ne 1 ]]; then
    log_msg "ERROR REGEN_FAIL profile=$profile reason=ambiguous_or_missing_region displayName=${display_name}"
    return 1
  fi

  IFS=$'\t' read -r region name <<<"$matches"
  printf '%s\t%s\n' "$region" "$name"
}

# Load <profile>.json into the running interface without taking it down
apply_profile() {
  local profile="$1" iface="vpn_$1" tmp addr old a pub k rc=0
  tmp="$(mktemp)" || return 1
  addr="$(python3 - "$WG_PROFILE_DIR/$profile.json" "$tmp" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    c = json.load(f)
p = c["peers"][0]
with open(sys.argv[2], "w") as f:
    f.write(f"[Interface]\nPrivateKey = {c['privateKey']}\n[Peer]\n"
            f"PublicKey = {p['publicKey']}\nEndpoint = {p['endpoint']}\n"
            f"AllowedIPs = {','.join(p['allowedIPs'])}\n"
            f"PersistentKeepalive = {p['persistentKeepalive']}\n")
a = c["addresses"][0]
print(a if "/" in a else a + "/32")
PY
  )" && pub="$(sed -n 's/^PublicKey = //p' "$tmp")" && sudo -n wg addconf "$iface" "$tmp" || rc=1
  rm -f "$tmp"
  [[ "$rc" -eq 0 ]] || return 1
  [[ -n "$pub" ]] || return 1
  for k in $(sudo -n wg show "$iface" peers); do
    [[ "$k" == "$pub" ]] || sudo -n wg set "$iface" peer "$k" remove || return 1
  done
  # add before deleting: removing the last address also drops its routes
  old="$(sudo -n ip -4 -o addr show dev "$iface" | awk '{print $4}')" || return 1
  for a in $old; do [[ "$a" == "$addr" || "$a/32" == "$addr" ]] && return 0; done
  sudo -n ip addr add "$addr" dev "$iface" || return 1
  for a in $old; do sudo -n ip addr del "$a" dev "$iface" || return 1; done
}

regen_profile() {
  local profile="${1#vpn_}"
  local resolved region name

  if [[ ! -x "$REGEN_SCRIPT" ]]; then
    log_msg "ERROR REGEN_FAIL profile=$profile reason=regen_script_not_executable"
    return 1
  fi

  resolved="$(resolve_pia_target "$profile")" || return 1
  IFS=$'\t' read -r region name <<<"$resolved"

  local current
  current="$(jq -r '.displayName // empty' "$WG_PROFILE_DIR/$profile.settings" 2>/dev/null || true)"
  name="${current:-PIA $name}"

  if ! timeout 180 "$REGEN_SCRIPT" --region "$region" --id "$profile" --name "$name"; then
    log_msg "ERROR REGEN_FAIL profile=$profile region=$region name=\"$name\""
    return 1
  fi
  if ! apply_profile "$profile"; then
    log_msg "ERROR APPLY_FAIL profile=$profile (turn the VPN client off and on)"
    return 1
  fi
  log_msg "REGEN_OK profile=$profile region=$region name=\"$name\""
}

profile_in_auto_regen() {
  local target="$1"
  local item

  if [[ -z "${AUTO_REGEN_PROFILES// /}" ]]; then
    return 0
  fi

  for item in $AUTO_REGEN_PROFILES; do
    item="${item#vpn_}"
    if [[ "$item" == "$target" ]]; then
      return 0
    fi
  done
  return 1
}

iface_age_sec() {
  local iface="$1"
  local now latest hs
  now="$(date +%s)"
  latest=0

  while read -r _ hs; do
    [[ "$hs" =~ ^[0-9]+$ && "$hs" -gt 0 ]] || continue
    if [[ "$hs" -gt "$latest" ]]; then
      latest="$hs"
    fi
  done < <(sudo -n wg show "$iface" latest-handshakes 2>/dev/null || true)

  if [[ "$latest" -eq 0 ]]; then
    printf '%s\n' -1
  else
    printf '%s\n' "$(( now - latest ))"
  fi
}

read_state_fails() {
  local state_file="$1"
  local raw=""
  if [[ -r "$state_file" ]]; then
    raw="$(sed -n 's/^fails=\([0-9][0-9]*\)$/\1/p' "$state_file" | head -n 1 || true)"
  fi
  if [[ "$raw" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$raw"
  else
    printf '0\n'
  fi
}

write_state_fails() {
  local state_file="$1"
  local fails="$2"
  local tmp="${state_file}.tmp.$$"
  printf 'fails=%d\n' "$fails" >"$tmp"
  chmod 0600 "$tmp"
  mv -f "$tmp" "$state_file"
}

check_iface() {
  local iface="$1"
  local profile="${iface#vpn_}"
  local state_file="${STATE_DIR}/${profile}.state"
  local fails age ping_status="fail"

  fails="$(read_state_fails "$state_file")"
  age="$(iface_age_sec "$iface")"

  if sudo -n ip link show dev "$iface" up >/dev/null 2>&1; then
    if ping -I "$iface" -c "$PING_COUNT" -W "$PING_TIMEOUT_SEC" "$PING_TARGET" >/dev/null 2>&1; then
      ping_status="ok"
    fi
  fi

  if [[ "$ping_status" == "ok" && "$age" -ge 0 && "$age" -le "$MAX_AGE_SEC" ]]; then
    fails=0
    write_state_fails "$state_file" "$fails"
    log_msg "OK iface=$iface profile=$profile age=${age}s ping=ok"
    return 0
  fi

  fails=$(( fails + 1 ))
  write_state_fails "$state_file" "$fails"
  log_msg "WARN iface=$iface profile=$profile age=${age}s ping=${ping_status} fails=${fails}"

  if [[ "$ALLOW_AUTO_REGEN" == "1" ]] && profile_in_auto_regen "$profile" && [[ "$fails" -ge "$MAX_FAILS_BEFORE_REGEN" ]]; then
    if ! ping -c 1 -W "$PING_TIMEOUT_SEC" "$PING_TARGET" >/dev/null 2>&1; then
      log_msg "WARN profile=$profile regen=skipped reason=wan_down"
      return 0
    fi
    cooldown_sec="${REGEN_COOLDOWN_SEC:-3600}"
    stamp_file="${STATE_DIR}/${profile}.last_regen"
    now_ts="$(date +%s)"
    last_ts=0
    [[ -r "$stamp_file" ]] && last_ts="$(sed -n 's/^\([0-9][0-9]*\)$/\1/p' "$stamp_file" | head -n 1 || true)"
    last_ts="${last_ts:-0}"
    if [[ "$cooldown_sec" -gt 0 && $(( now_ts - last_ts )) -lt "$cooldown_sec" ]]; then
      log_msg "WARN iface=$iface profile=$profile regen=cooldown rem=$(( cooldown_sec - (now_ts - last_ts) ))s"
    else
      printf '%s\n' "$now_ts" >"$stamp_file" && chmod 0600 "$stamp_file"
      if regen_profile "$profile"; then
        fails=0
        write_state_fails "$state_file" "$fails"
      fi
    fi
  fi
}

main() {
  local ifaces iface
  ifaces="$(sudo -n wg show interfaces 2>/dev/null || true)"
  if [[ -z "$ifaces" ]]; then
    log_msg "WARN no active wireguard interfaces"
    exit 0
  fi

  for iface in $ifaces; do
    [[ "$iface" == vpn_* ]] || continue
    check_iface "$iface"
  done
}

main "$@"
