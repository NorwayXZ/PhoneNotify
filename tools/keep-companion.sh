#!/bin/zsh
# The board only gets the iPhone back while the「Mac通知」app runs in the background (iOS doesn't reconnect
# by itself). iOS stops the app after a reboot or when it's swiped away, so launchd runs this every few minutes:
# if the app isn't running, start it in the background (works whenever the iPhone is unlocked; on USB or Wi-Fi).
# Settings: ~/Library/Application Support/PhoneNotify/ios.env  (BUNDLE_PREFIX=..., optional DEVICE=<id or name>)
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
source "$HOME/Library/Application Support/PhoneNotify/ios.env"
APP="$BUNDLE_PREFIX.macnotify.companion"
DEV=${DEVICE:-$(xcrun devicectl list devices 2>/dev/null | awk '/available|connected/ {print $3; exit}')}
[ -z "$DEV" ] && exit 0
xcrun devicectl device info processes --device "$DEV" 2>/dev/null | grep -q MacNotifyCompanion && exit 0
if xcrun devicectl device process launch -q --no-activate --device "$DEV" "$APP" >/dev/null 2>&1; then
  echo "$(date '+%F %T') started $APP in the background"
fi
exit 0
