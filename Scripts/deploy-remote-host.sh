#!/bin/bash
# ssh で入れる別の Mac に Host を置き、LaunchAgent で常駐させる (Xcode のない Mac にも、この Mac のビルドを持っていく)
set -euo pipefail
remote="$1"
app="$2"
here=$(cd "$(dirname "$0")" && pwd)
label=dev.void2610.padbridge.host
tar -C "$(dirname "$app")" -cf - "$(basename "$app")" | ssh -o BatchMode=yes "$remote" "mkdir -p ~/Library/Caches/padbridge-deploy && rm -rf ~/Library/Caches/padbridge-deploy/* && tar -xf - -C ~/Library/Caches/padbridge-deploy"
ssh -o BatchMode=yes "$remote" "cat > ~/Library/LaunchAgents/$label.plist" < "$here/../Config/LaunchAgent.plist"
ssh -o BatchMode=yes "$remote" bash -s "$label" <<'REMOTE'
set -euo pipefail
label="$1"
domain="gui/$(id -u)"
launchctl bootout "$domain/$label" 2>/dev/null || true
# メニューの「再起動」やログイン項目から、launchd の外で動いている Host も止める
pkill -x "PadBridge Host" || true
while pgrep -x "PadBridge Host" >/dev/null; do sleep 0.2; done
rm -rf "/Applications/PadBridge Host.app"
mv ~/Library/Caches/padbridge-deploy/"PadBridge Host.app" /Applications/
codesign --verify --deep --strict "/Applications/PadBridge Host.app"
launchctl bootstrap "$domain" ~/Library/LaunchAgents/"$label".plist
for _ in $(seq 1 25); do
    if lsof -nP -a -c "PadBridge" -iTCP:39610 -sTCP:LISTEN >/dev/null 2>&1; then
        echo "PadBridge Host を起動しました ($(/usr/libexec/PlistBuddy -c 'Print :PadBridgeCommit' '/Applications/PadBridge Host.app/Contents/Info.plist'))"
        exit 0
    fi
    sleep 0.4
done
echo "PadBridge Host が待ち受けを始めません" >&2
exit 1
REMOTE
