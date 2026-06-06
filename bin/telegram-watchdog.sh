#!/bin/bash
# Oulala Telegram watchdog
# ------------------------
# Ensures the always-on Oulala agent owns the single Telegram poll lock, and
# reclaims it if:
#   (a) a stray Claude session (e.g. a desktop window opened in ~/.oulala)
#       hijacks the bot token; or
#   (b) the poll lock IS owned by Oulala, but the poller was respawned long
#       after its session booted — the "connected but not delivering" failure
#       (see poller_freshly_respawned below).
#
# Pure shell ON PURPOSE: a Claude-based watchdog would itself boot a Telegram
# poller and become the hijacker. This must never spawn a Claude session.
#
# Run by the LaunchAgent com.oulala.telegram-watchdog every ~2 min + at login.

# launchd runs with a bare environment — set a usable PATH for claude/screen/bun.
export PATH="/Users/athenahu/.local/bin:/Users/athenahu/.oulala/bin:/Users/athenahu/.bun/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

PIDFILE="$HOME/.claude/channels/telegram/bot.pid"
OULALA="$HOME/.oulala/bin/oulala"
LOG="$HOME/.oulala/logs/telegram-watchdog.log"
STAMP="$HOME/.oulala/logs/.watchdog-last-heal"
PAUSE="$HOME/.oulala/.watchdog-paused"
COOLDOWN=90    # seconds — don't stack restarts while a fresh boot settles
RESPAWN_GAP=180  # seconds — a poller booting more than this long after its
                 # session is a mid-session respawn (healthy boots: ~1-2s).

ts() { date '+%Y-%m-%d %H:%M:%S'; }

# The pid currently holding the Telegram poll lock (bot.pid), or non-zero exit
# if the file is missing/empty or the process is dead.
lock_holder_pid() {
  [ -f "$PIDFILE" ] || return 1
  local pid
  pid=$(cat "$PIDFILE" 2>/dev/null)
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  echo "$pid"
}

# Walk up from $1 toward init looking for the Oulala channel agent (command
# contains "--name Oulala --remote-control"). Echoes that pid + returns 0 if
# found, else returns 1.
session_pid_of() {
  local p cmd pp
  p="$1"
  [ -n "$p" ] || return 1
  for _ in 1 2 3 4 5 6 7 8; do
    cmd=$(ps -o command= -p "$p" 2>/dev/null)
    [ -z "$cmd" ] && return 1
    case "$cmd" in
      *"--name Oulala --remote-control"*) echo "$p"; return 0 ;;
    esac
    pp=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
    [ -z "$pp" ] && return 1
    [ "$pp" = "1" ] && return 1
    [ "$pp" = "0" ] && return 1
    p="$pp"
  done
  return 1
}

# True if the process holding the Telegram poll lock traces up to the Oulala
# channel agent.
owned_by_oulala() {
  local pid
  pid=$(lock_holder_pid) || return 1
  session_pid_of "$pid" >/dev/null
}

# Start time of a pid as a unix epoch (parsed from macOS `ps -o lstart`).
proc_start_epoch() {
  local lstart
  lstart=$(ps -o lstart= -p "$1" 2>/dev/null) || return 1
  [ -n "$lstart" ] || return 1
  date -j -f "%a %b %e %H:%M:%S %Y" "$lstart" +%s 2>/dev/null
}

# True if the poller is owned by Oulala but was (re)spawned more than
# RESPAWN_GAP seconds after its session booted. That is the signature of the
# "connected but not delivering" failure: the telegram MCP server crashed and
# got respawned mid-session, but its channel back into the Claude session is
# dead — so it consumes Telegram updates (pending_update_count stays 0) and
# silently drops them. A healthy boot starts the poller within ~1-2s of the
# session; a mid-session respawn is minutes-to-hours later. A clean restart
# re-wires delivery. If start times can't be read, assume healthy (return 1).
poller_freshly_respawned() {
  local botpid sesspid bstart sstart
  botpid=$(lock_holder_pid) || return 1
  sesspid=$(session_pid_of "$botpid") || return 1
  bstart=$(proc_start_epoch "$botpid") || return 1
  sstart=$(proc_start_epoch "$sesspid") || return 1
  [ -n "$bstart" ] && [ -n "$sstart" ] || return 1
  [ $((bstart - sstart)) -gt "$RESPAWN_GAP" ]
}

mkdir -p "$(dirname "$LOG")"

# Respect an intentional stop: `oulala stop` creates the pause file.
[ -f "$PAUSE" ] && exit 0

# Decide whether the line is healthy or needs reclaiming.
reason=""
if owned_by_oulala; then
  if poller_freshly_respawned; then
    reason="poller respawned mid-session (half-wired: consuming Telegram updates but not delivering them)"
  else
    exit 0   # healthy: Oulala owns the line and the poller booted with its session
  fi
else
  reason="poll-lock NOT held by Oulala"
fi

# Cooldown so we don't relaunch on top of an in-progress boot.
if [ -f "$STAMP" ]; then
  last=$(cat "$STAMP" 2>/dev/null || echo 0)
  now=$(date +%s)
  [ $((now - last)) -lt "$COOLDOWN" ] && exit 0
fi

echo "[$(ts)] $reason — reclaiming via 'oulala restart'" >> "$LOG"
date +%s > "$STAMP"
"$OULALA" restart >> "$LOG" 2>&1
echo "[$(ts)] reclaim attempt finished" >> "$LOG"
