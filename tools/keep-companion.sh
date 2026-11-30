#!/bin/zsh
# The board only gets the iPhone back while the「Mac通知」app runs in the background (iOS doesn't reconnect
# by itself). iOS stops the app after a reboot or when it's swiped away, so launchd runs this every few minutes:
# if the app isn't running, start it in the background (works whenever the iPhone is unlocked; on USB or Wi-Fi).
# iOS can also leave the app "running" but frozen, with its reconnect never firing (seen: board advertising for
# hours, app relaunch → connected in 1 s). So if the board has been without the iPhone for a few minutes,
# restart the app (at most every 10 minutes).
# Settings: ~/Library/Application Support/PhoneNotify/ios.env  (BUNDLE_PREFIX=..., optional DEVICE=<id or name>)
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
source "$HOME/Library/Application Support/PhoneNotify/ios.env"
APP="$BUNDLE_PREFIX.macnotify.companion"
LOG="$HOME/Library/Logs/PhoneNotify.log"
STAMP="$HOME/Library/Application Support/PhoneNotify/.companion-kick"
DEV=${DEVICE:-$(xcrun devicectl list devices 2>/dev/null | awk '/available|connected/ {print $3; exit}')}
[ -z "$DEV" ] && exit 0

PID=$(xcrun devicectl device info processes --device "$DEV" 2>/dev/null | awk '/MacNotifyCompanion/ {print $1; exit}')
if [ -n "$PID" ]; then
  # Is the board without the iPhone, and has it been for > 3 min? (log lines: "[MM-DD HH:MM:SS.mmm] ...")
  LAST=$(grep -E "esp: (connected|encrypted|ancs_ready|ams_ready|disconnected|advertising|adv_restarted)|rssi raw" "$LOG" 2>/dev/null | tail -1)
  echo "$LAST" | grep -qE "esp: (disconnected|advertising|adv_restarted)" || exit 0
  TS=$(echo "$LAST" | sed -E 's/^\[([0-9-]+ [0-9:]+)\..*/\1/')
  THEN=$(date -j -f "%Y-%m-%d %H:%M:%S" "$(date +%Y)-$TS" +%s 2>/dev/null) || exit 0
  NOW=$(date +%s)
  (( NOW - THEN < 180 )) && exit 0
  [ -f "$STAMP" ] && (( NOW - $(stat -f %m "$STAMP") < 600 )) && exit 0
  touch "$STAMP"
  xcrun devicectl device process terminate --device "$DEV" --pid "$PID" >/dev/null 2>&1
  sleep 1
  REASON="restarted (board alone since $TS)"
else
  REASON="started"
fi
if xcrun devicectl device process launch -q --no-activate --device "$DEV" "$APP" >/dev/null 2>&1; then
  echo "$(date '+%F %T') $REASON $APP in the background"
fi
exit 0
