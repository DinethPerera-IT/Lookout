#!/usr/bin/env bash
# lookout-pause: switch Lookout off during homelab work; it comes back on by itself.
#
#   lookout-pause 3h | 90m     pause for up to 24h: timer, watcher, dashboard and failure hooks
#   lookout-pause status       paused or not, until when, and the state of each unit
#   lookout-pause off          turn everything back on now (also fixes "off without a pause")
#
# Needs sudo, except status. Installed as /usr/local/sbin/lookout-pause by deploy/install-pause.sh.
#
# How it works: while /var/lib/lookout-pause/until exists, a drop-in condition stops systemd
# from starting any Lookout unit (at boot, from the timer, from a failure hook or by hand).
# lookout-resume.timer runs "lookout-pause tick" every 5 min and 1 min after boot. Each tick
# sends Uptime Kuma a green "paused until ..." heartbeat. When the time is up it re-enables
# Lookout and checks it really came up (units active, dashboard answering) before switching
# itself off. If the check fails, Kuma gets a red heartbeat and the next tick tries again.
set -euo pipefail
umask 022

STATE=/var/lib/lookout-pause
UNTIL=$STATE/until          # epoch seconds; while this file exists, Lookout's units won't start
RESUMING=$STATE/resuming    # resume started but not confirmed yet; every tick retries until it is
UNITS=(lookout.timer lookout-watch.service lookout-dashboard.service)
DASHBOARD=http://127.0.0.1:8088/api/status
MAX_MIN=1440                # 24h

usage() { sed -n '4,6p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-1}"; }
need_root() { [[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }; }
fmt() { date -d "@$1" '+%a %d %b %H:%M'; }
state_of() { systemctl is-active "$1" 2>/dev/null || true; }
read_until() { local u; u=$(cat "$UNTIL" 2>/dev/null || true); [[ $u =~ ^[0-9]+$ ]] && echo "$u" || echo 0; }

# Uptime Kuma heartbeat, sent with Lookout's own code as the lookout user. KUMA_PUSH_URL comes
# from lookout-resume.service's EnvironmentFile and is never printed (errors say "HTTP 404", not where).
kuma() {
  [[ -n "${KUMA_PUSH_URL:-}" ]] || { echo "no KUMA_PUSH_URL: heartbeat skipped"; return 0; }
  setpriv --reuid=lookout --regid=lookout --clear-groups --inh-caps=-all \
    /usr/bin/python3 -I -B -c '
import os, sys
sys.path.insert(0, "/opt/lookout")
from lookout import notify
try:
    notify.push_kuma(os.environ["KUMA_PUSH_URL"], sys.argv[1], sys.argv[2])
except notify.NotifyError as e:
    sys.exit(f"heartbeat not sent: {e}")
' "$1" "$2" || true
}

# All three units active and the dashboard answering. Prints whatever isn't.
lookout_up() {
  local u bad=0
  for u in "${UNITS[@]}"; do
    [[ "$(state_of "$u")" == active ]] || { echo "$u is $(state_of "$u")"; bad=1; }
  done
  curl -fsS -m 3 -o /dev/null "$DASHBOARD" 2>/dev/null || { echo "dashboard not answering on 127.0.0.1:8088"; bad=1; }
  return $bad
}

resume() {
  rm -f "$UNTIL"        # first, or the units' condition would still block them
  touch "$RESUMING"
  systemctl enable --now "${UNITS[@]}" 2>&1 || true
  local line problems=""
  for _ in 1 2 3 4 5 6 7 8 9 10; do   # give the dashboard up to 20 s to start listening
    if problems=$(lookout_up); then break; fi
    sleep 2
  done
  if [[ -n $problems ]]; then
    echo "resume FAILED, trying again on the next tick:"
    while IFS= read -r line; do echo "  $line"; done <<< "$problems"
    kuma down "Lookout resume failed: $(head -1 <<< "$problems")"
    return 1
  fi
  rm -f "$RESUMING"
  systemctl disable --now lookout-resume.timer 2>&1 || true
  echo "Lookout is back on: ${UNITS[*]} active, dashboard answering"
}

# Run by lookout-resume.service (timer, boot, and by pause/off below).
tick() {
  need_root
  if [[ -f $UNTIL ]]; then
    local until; until=$(read_until)
    if (( $(date +%s) < until )); then
      kuma up "paused until $(fmt "$until")"
      return 0
    fi
    echo "pause ended ($(fmt "$until")): resuming"
  elif [[ ! -f $RESUMING ]]; then
    echo "no pause set: nothing to do"
    systemctl disable --now lookout-resume.timer 2>&1 || true
    return 0
  fi
  resume
}

# Show what the last lookout-resume.service run printed.
last_tick_output() {
  local id; id=$(systemctl show -p InvocationID --value lookout-resume.service)
  if [[ -n $id ]]; then journalctl --no-pager -o cat "_SYSTEMD_INVOCATION_ID=$id" | sed 's/^/  /'; fi
}

pause() {
  [[ $1 =~ ^([1-9][0-9]{0,3})([mh])$ ]] || { echo "duration must look like 90m or 3h (at most 24h)" >&2; exit 1; }
  local mins=${BASH_REMATCH[1]}
  [[ ${BASH_REMATCH[2]} == h ]] && mins=$(( mins * 60 ))
  (( mins <= MAX_MIN )) || { echo "a pause can be at most 24h" >&2; exit 1; }
  need_root
  local until=$(( $(date +%s) + mins * 60 ))
  install -d -m 755 "$STATE"
  echo "$until" > "$UNTIL.tmp" && mv "$UNTIL.tmp" "$UNTIL"   # from here on, Lookout's units won't start
  rm -f "$RESUMING"
  systemctl stop "${UNITS[@]}" lookout.service 'lookout-investigate@*.service'
  systemctl enable --now lookout-resume.timer 2>/dev/null
  systemctl start lookout-resume.service || true   # the first "paused" heartbeat
  logger -t lookout-pause "paused until $(fmt "$until")"
  echo "Lookout paused until $(fmt "$until"). It comes back by itself; to end it early: sudo lookout-pause off"
  last_tick_output
}

off() {
  need_root
  [[ -f $UNTIL ]] && echo "Ending the pause early."
  install -d -m 755 "$STATE"
  rm -f "$UNTIL"
  touch "$RESUMING"
  systemctl enable --now lookout-resume.timer 2>/dev/null   # so a failed resume is retried
  logger -t lookout-pause "turned back on"
  local rc=0
  systemctl start lookout-resume.service || rc=1
  last_tick_output
  echo
  status
  return $rc
}

status() {
  if [[ -f $UNTIL ]]; then
    local until left; until=$(read_until); left=$(( until - $(date +%s) ))
    if (( left > 0 )); then
      printf 'Paused until %s (%dh %02dm left)\n' "$(fmt "$until")" $(( left / 3600 )) $(( left % 3600 / 60 ))
    else
      echo "Pause ended at $(fmt "$until"); Lookout comes back at the next check (within 5 min)"
    fi
  elif [[ -f $RESUMING ]]; then
    echo "Resuming, but Lookout hasn't come up yet: retrying every 5 min (journalctl -u lookout-resume)"
  else
    echo "Not paused"
  fi
  local u off=()
  for u in "${UNITS[@]}" lookout-resume.timer; do
    printf '  %-28s %-10s %s\n' "$u" "$(state_of "$u")" "$(systemctl is-enabled "$u" 2>/dev/null || true)"
    [[ $u == lookout-resume.timer || "$(state_of "$u")" == active ]] || off+=("$u")
  done
  if [[ ! -f $UNTIL && ! -f $RESUMING && ${#off[@]} -gt 0 ]]; then
    echo
    echo "WARNING: Lookout is off but no pause is set (${off[*]})."
    echo "         It won't come back by itself. Turn it on: sudo lookout-pause off"
  fi
}

[[ $# -le 1 ]] || usage
case "${1:-}" in
  status)          status ;;
  off)             off ;;
  tick)            tick ;;
  -h|--help)       usage 0 ;;
  '')              usage ;;
  *)               pause "$1" ;;
esac
