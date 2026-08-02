#!/usr/bin/env bash
# Find a Devialet Phantom pair on the LAN and recover it from the "no audio after
# pairing" fault by restarting both speakers WITHOUT splitting the pair.
#
#   ./fix.sh              discover, diagnose, confirm, restart, wait
#   ./fix.sh -y           no confirmation prompt
#   ./fix.sh --dry-run    diagnose only, change nothing
#   ./fix.sh --hosts 192.168.1.10,192.168.1.11
#
# Requires: curl. Discovery uses dns-sd (macOS) or avahi-browse (Linux), and falls
# back to scanning the local /24. No jq needed.

set -uo pipefail

API="/ipcontrol/v1"
WAIT_AUDIO=240          # seconds; observed ~4 min from restart to both speakers audible
BROWSE_SECS=6
ASSUME_YES=0
DRY_RUN=0
HOSTS_ARG=""

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes)     ASSUME_YES=1 ;;
    --dry-run)    DRY_RUN=1 ;;
    --hosts)      HOSTS_ARG="${2:-}"; shift ;;
    --wait)       WAIT_AUDIO="${2:-240}"; shift ;;
    -h|--help)    sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

banner() { printf '\n========================================================================\n%s\n========================================================================\n' "$1"; }

# --- tiny JSON helpers. Every field we need is a uniquely-named key, so a flat
# --- grep is sufficient and keeps this dependency-free.
jstr() { printf '%s' "$1" | grep -o "\"$2\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | head -1 | sed "s/.*:[[:space:]]*\"//; s/\"$//"; }
jnum() { printf '%s' "$1" | grep -o "\"$2\"[[:space:]]*:[[:space:]]*[0-9][0-9]*" | head -1 | sed "s/.*:[[:space:]]*//"; }
jhas() { printf '%s' "$1" | grep -q "\"$2\""; }

get() { curl -s -m "${3:-5}" "http://$1$API$2" 2>/dev/null; }
post() { curl -s -m "${3:-8}" -X POST -H 'Content-Type: application/json' -d '{}' "http://$1$API$2" 2>/dev/null; }
alive() { curl -s -m 2 -o /dev/null -w '%{http_code}' "http://$1$API/devices/current" 2>/dev/null; }

run_timed() { # run_timed <seconds> <cmd...>  -- for commands that never exit
  local secs="$1"; shift
  "$@" >"$TMP/rt" 2>&1 &
  local p=$!
  sleep "$secs"; kill "$p" 2>/dev/null; wait "$p" 2>/dev/null
  cat "$TMP/rt"
}

discover() {
  local found=""
  if command -v dns-sd >/dev/null 2>&1; then
    local browse insts inst res host ip
    browse="$(run_timed "$BROWSE_SECS" dns-sd -B _devialet-http._tcp local.)"
    insts="$(printf '%s\n' "$browse" | grep ' Add ' | sed 's/.*_devialet-http\._tcp\.[[:space:]]*//' | sort -u)"
    while IFS= read -r inst; do
      [ -z "$inst" ] && continue
      res="$(run_timed 3 dns-sd -L "$inst" _devialet-http._tcp local.)"
      host="$(printf '%s' "$res" | sed -n 's/.*can be reached at \([^:]*\):.*/\1/p' | head -1)"
      [ -z "$host" ] && continue
      ip="$(run_timed 3 dns-sd -G v4 "${host%.}" | grep ' Add ' | grep -o '[0-9]\{1,3\}\.[0-9]\{1,3\}\.[0-9]\{1,3\}\.[0-9]\{1,3\}' | head -1)"
      [ -n "$ip" ] && found="$found $ip"
    done <<EOF
$insts
EOF
  fi
  if [ -z "$found" ] && command -v avahi-browse >/dev/null 2>&1; then
    found="$(avahi-browse -rptk _devialet-http._tcp 2>/dev/null | awk -F';' '$1=="=" && $8 ~ /^[0-9]+\./ {print $8}' | sort -u | tr '\n' ' ')"
  fi
  if [ -z "$found" ]; then
    # Last resort: probe the local /24 for the IP Control API.
    local base
    base="$(ip route get 1 2>/dev/null | grep -o 'src [0-9.]*' | cut -d' ' -f2)"
    [ -z "$base" ] && base="$(ifconfig 2>/dev/null | awk '/inet /&&$2!="127.0.0.1"{print $2; exit}')"
    [ -z "$base" ] && return
    echo "  mDNS found nothing; scanning ${base%.*}.0/24 ..." >&2
    local i
    for i in $(seq 1 254); do
      ( c="$(curl -s -m 1 -o /dev/null -w '%{http_code}' "http://${base%.*}.$i$API/devices/current" 2>/dev/null)"
        [ "$c" = "200" ] && echo "${base%.*}.$i" >>"$TMP/scan" ) &
      [ $((i % 64)) -eq 0 ] && wait
    done
    wait
    [ -f "$TMP/scan" ] && found="$(sort -u "$TMP/scan" | tr '\n' ' ')"
  fi
  printf '%s' "$found"
}

# ------------------------------------------------------------------ 1. discover
banner "1. FINDING SPEAKERS"
if [ -n "$HOSTS_ARG" ]; then
  HOSTS="$(printf '%s' "$HOSTS_ARG" | tr ',' ' ')"
else
  echo "  browsing for Devialet speakers ..."
  HOSTS="$(discover)"
fi
HOSTS="$(printf '%s' "$HOSTS" | tr -s ' ')"
if [ -z "${HOSTS// /}" ]; then
  echo "  none found. Are you on the same network as the speakers?"
  echo "  Bypass discovery with: $0 --hosts 192.168.1.10,192.168.1.11"
  exit 1
fi

# ------------------------------------------------------------------ 2. diagnose
banner "2. CURRENT STATE"
REACHABLE=""
FIRST=""
for h in $HOSTS; do
  d="$(get "$h" /devices/current)"
  [ -z "$d" ] && { printf '  %-16s UNREACHABLE\n' "$h"; continue; }
  s="$(get "$h" /systems/current)"
  # isSystemLeader is an unquoted boolean, so jhas() (which quotes) can't be used here.
  lead="follower"
  printf '%s' "$d" | grep -q '"isSystemLeader"[[:space:]]*:[[:space:]]*true' && lead="LEADER  "
  printf '  %-16s %-16s %-11s %s fw %-9s system=%s/%s\n' \
    "$(jstr "$d" serial)" "$h" "$(jstr "$d" role)" "$lead" \
    "$(jstr "$d" canonicalVersion)" "$(jstr "$s" systemType)" \
    "$(printf '%s' "$s" | grep -o '"deviceId"' | wc -l | tr -d ' ')"
  REACHABLE="$REACHABLE $h"; [ -z "$FIRST" ] && FIRST="$h"
done
[ -z "${REACHABLE// /}" ] && { echo "  nothing answered over HTTP."; exit 1; }

SYS="$(get "$FIRST" /systems/current)"
CUR="$(get "$FIRST" /groups/current/sources/current)"
VOL="$(get "$FIRST" /groups/current/sources/current/soundControl/volume)"
PAIRED=0; [ "$(jstr "$SYS" systemType)" = "stereo" ] && PAIRED=1
FAULT=1; jhas "$CUR" sourceId && FAULT=0

echo
if [ "$FAULT" -eq 0 ]; then
  live="no"; jhas "$CUR" samplingRate && live="YES ($(jnum "$CUR" samplingRate)Hz $(jnum "$CUR" bitDepth)bit)"
  echo "  current source : $(jstr "$CUR" type) ($(jstr "$CUR" playingState))"
  echo "  volume         : $(jnum "$VOL" volume)"
  echo "  decoding a real stream: $live"
else
  echo "  current source : *** NONE ***   <- fault signature present"
  echo "  volume         : $(jstr "$VOL" code)"
fi
[ "$PAIRED" -eq 1 ] && echo "  paired         : yes (stereo)" || echo "  paired         : NO"

if [ "$PAIRED" -eq 0 ]; then
  cat <<'EOT'

  NOTE: not currently a stereo pair. This recovery is for a PAIRED system. Create
  the pair in the Devialet app FIRST, then run this. Never split a pair to fix it
  -- that is what makes the fault unrecoverable.
EOT
fi
if [ "$FAULT" -eq 0 ]; then
  cat <<'EOT'

  NOTE: a source is already selected, so the usual fault signature is absent. If
  you still hear nothing, restart anyway -- the API cannot see whether audio is
  actually reaching the drivers.
EOT
fi

[ "$DRY_RUN" -eq 1 ] && { echo; echo "  --dry-run: stopping here, nothing changed."; exit 0; }

# ------------------------------------------------------------------- 3. restart
banner "3. RESTART (pair left intact)"
echo "  will restart:$REACHABLE"
if [ "$ASSUME_YES" -eq 0 ]; then
  printf '  proceed? [Y/n] '
  read -r ans </dev/tty || ans=""
  case "$ans" in [nN]*) echo "  aborted."; exit 1 ;; esac
fi
for h in $REACHABLE; do
  post "$h" /devices/current/restart >/dev/null && echo "  restart sent -> $h"
done

# --------------------------------------------------------------------- 4. wait
banner "4. WAITING FOR SPEAKERS TO COME BACK"
# The speakers keep serving for a few seconds after accepting the restart, so a
# naive "poll until 200" returns immediately. Require them to go down first, then
# come back for several consecutive checks.
streak=0; seen_down=0; deadline=$(( $(date +%s) + 300 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  up=0; total=0
  for h in $REACHABLE; do
    total=$((total+1)); [ "$(alive "$h")" = "200" ] && up=$((up+1))
  done
  if [ "$up" -lt "$total" ]; then seen_down=1; streak=0
  elif [ "$seen_down" -eq 1 ]; then streak=$((streak+1)); fi
  [ "$streak" -ge 4 ] && break
  printf '    %s/%s up%s\r' "$up" "$total" "$([ $seen_down -eq 0 ] && printf '  (waiting for shutdown)')"
  sleep 3
done
[ "$streak" -ge 4 ] || { echo; echo "  timed out. Check power/network and re-run."; exit 1; }
echo; echo "  all speakers back online"

# --------------------------------------------------------------- 5. audio onset
banner "5. WAITING FOR AUDIO"
cat <<'EOT'
  Speakers rejoin in ~30s but AUDIO LAGS BY MINUTES, and the two sides start at
  different times -- one channel playing alone is normal here. The API cannot
  detect audio, so this is just a timer. Listen.

EOT
t0=$(date +%s)
while [ $(( $(date +%s) - t0 )) -lt "$WAIT_AUDIO" ]; do
  c="$(get "$FIRST" /groups/current/sources/current 3)"
  st="NONE"; jhas "$c" sourceId && st="$(jstr "$c" type) / $(jstr "$c" playingState)"
  jhas "$c" samplingRate && st="$st / stream=live"
  printf '    +%3ss  %s          \r' "$(( $(date +%s) - t0 ))" "$st"
  sleep 5
done

# --------------------------------------------------------------------- 6. done
banner "6. DONE"
CUR="$(get "$FIRST" /groups/current/sources/current)"
VOL="$(get "$FIRST" /groups/current/sources/current/soundControl/volume)"
if jhas "$CUR" sourceId; then
  echo "  current source : $(jstr "$CUR" type) ($(jstr "$CUR" playingState))   volume $(jnum "$VOL" volume)"
else
  echo "  current source : NONE  -- still faulted"
fi
cat <<'EOT'

  Listen now. If both speakers are playing, you are done.
  If still silent, wait another couple of minutes -- the onset lag is long.

  To keep it working:
    - do NOT split the pair to troubleshoot; that makes it unrecoverable
    - do NOT switch source (casting Spotify to a working pair re-breaks it)
    - after any power interruption, expect to run this again
EOT
