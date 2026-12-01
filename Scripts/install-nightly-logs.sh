#!/bin/bash
# Installs (or removes) the launchd job that runs Scripts/nightly-logs.sh from this checkout every night at 03:40 local time.
# launchd runs a missed night when the Mac next wakes. Run it from the checkout that should do the pulling, on the owner's Mac:
# it needs that Mac's wrangler login and the log key in its Keychain, as `npm run pull-logs` does.
#   Scripts/install-nightly-logs.sh            install and load
#   Scripts/install-nightly-logs.sh --print    print the job and install nothing
#   Scripts/install-nightly-logs.sh --remove   unload and delete it
set -eu
repo="$(cd "$(dirname "$0")/.." && pwd)"
label="com.electropicks.peoplemaps.nightly-logs"
plist="$HOME/Library/LaunchAgents/$label.plist"

job() {
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$repo/Scripts/nightly-logs.sh</string></array>
  <key>StartCalendarInterval</key>
  <dict><key>Hour</key><integer>3</integer><key>Minute</key><integer>40</integer></dict>
  <key>ProcessType</key><string>Background</string>
</dict>
</plist>
PLIST
}

case "${1:-}" in
  --print) job ;;
  --remove)
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    [ -f "$plist" ] && mv "$plist" "$HOME/.Trash/$label.$(date +%s).plist"
    echo "removed $label" ;;
  "")
    mkdir -p "$(dirname "$plist")"
    job > "$plist"
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$plist"
    echo "installed $label: runs $repo/Scripts/nightly-logs.sh at 03:40; output in ~/atrium/peoplemaps/logs/nightly.log" ;;
  *) echo "usage: $0 [--print|--remove]" >&2; exit 2 ;;
esac
