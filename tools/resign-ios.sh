#!/bin/zsh
# Keep the free-provisioned「Mac通知」iPhone app alive: when its profile expires within 2 days,
# drop the old profile and rebuild/reinstall (iPhone on USB or same Wi-Fi). Run daily by launchd.
# Settings (not in the repo): ~/Library/Application Support/PhoneNotify/ios.env
#   DEVELOPMENT_TEAM=XXXXXXXXXX
#   BUNDLE_PREFIX=com.yourname
set -e
export PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
source "$HOME/Library/Application Support/PhoneNotify/ios.env"
export DEVELOPMENT_TEAM BUNDLE_PREFIX
D="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
now=$(date +%s); best=0; files=()
for f in "$D"/*.mobileprovision(N); do
  x=$(security cms -D -i "$f" 2>/dev/null) || continue
  echo "$x" | grep -q "$BUNDLE_PREFIX.macnotify.companion" || continue
  files+=("$f")
  e=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$(echo "$x" | plutil -extract ExpirationDate raw -)" +%s)
  (( e > best )) && best=$e
done
left=$(( (best - now) / 3600 ))
echo "$(date '+%F %T') profile hours left: $left"
(( left > 48 )) && [[ -z $FORCE ]] && exit 0
rm -f "${files[@]}"
"$(dirname "$0")/../iOS/build.sh"
echo "$(date '+%F %T') re-signed and installed"
