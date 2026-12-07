#!/usr/bin/env bash
# Build and install the PR-Agent Autopilot menu bar indicator (native AppKit app).
#
#   menubar/build.sh build     compile into ~/Applications/PR-Agent Bar.app
#   menubar/build.sh install   build + register the launchd login item
#   menubar/build.sh remove    unload and delete
#   menubar/build.sh status    check whether it is loaded
#
# Environment: PRAGENT_ROOT (this checkout), PRAGENT_CACHE (state dir), PRAGENT_REPO (default repo),
# PRAGENT_HOME (PR-Agent checkout the menu bar's spawned `pa` commands use).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${PRAGENT_ROOT:-$(cd "$HERE/.." && pwd)}"
CACHE="${PRAGENT_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/pr-agent-autopilot}"
REPO="${PRAGENT_REPO:-}"
PRAGENT_CHECKOUT="${PRAGENT_HOME:-$HOME/pr-agent}"
APP="$HOME/Applications/PR-Agent Bar.app"
PLIST="$HOME/Library/LaunchAgents/dev.pragent.menubar.plist"
LABEL="dev.pragent.menubar"

action="${1:-install}"

build() {
  command -v swiftc >/dev/null || {
    echo "error: swiftc not found; install the Xcode command line tools (xcode-select --install)" >&2
    exit 1
  }
  local sdk arch
  sdk="$(xcrun --sdk macosx --show-sdk-path)"
  arch="$(uname -m)"
  echo "compiling…"
  swiftc -O -target "$arch-apple-macos14.0" -sdk "$sdk" \
    -o "$HERE/pragent-bar" "$HERE/main.swift"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  cp "$HERE/pragent-bar" "$APP/Contents/MacOS/pragent-bar"
  cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>PR-Agent Autopilot</string>
  <key>CFBundleDisplayName</key><string>PR-Agent Autopilot</string>
  <key>CFBundleIdentifier</key><string>dev.pragent.menubar</string>
  <key>CFBundleExecutable</key><string>pragent-bar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>PRAGENT_ROOT</key><string>$ROOT</string>
  <key>PRAGENT_CACHE</key><string>$CACHE</string>
  <key>PRAGENT_HOME</key><string>$PRAGENT_CHECKOUT</string>
</dict></plist>
EOF
  codesign --force --sign - "$APP" >/dev/null 2>&1 || true
  echo "built: $APP"
}

case "$action" in
  build)
    build
    ;;

  install)
    build
    mkdir -p "$(dirname "$PLIST")" "$CACHE/logs"
    cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>$APP/Contents/MacOS/pragent-bar</string>
  </array>
  <key>EnvironmentVariables</key><dict>
    <key>PRAGENT_ROOT</key><string>$ROOT</string>
    <key>PRAGENT_CACHE</key><string>$CACHE</string>
    <key>PRAGENT_HOME</key><string>$PRAGENT_CHECKOUT</string>
    <key>PRAGENT_REPO</key><string>$REPO</string>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$HOME/.local/bin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
</dict></plist>
EOF
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    sleep 1
    # launchd can answer the first bootstrap right after a bootout with
    # "Bootstrap failed: 5: Input/output error"; a short retry succeeds.
    launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null || { sleep 2; launchctl bootstrap "gui/$(id -u)" "$PLIST"; }
    echo "installed: $LABEL (status icon in the menu bar, starts at login)"
    ;;

  remove)
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    rm -f "$PLIST"
    pkill -f "PR-Agent Bar.app/Contents/MacOS/pragent-bar" 2>/dev/null || true
    rm -rf "$APP"
    echo "removed"
    ;;

  status)
    if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
      echo "running"
      pgrep -fl "pragent-bar" | head -3
    else
      echo "not installed"
    fi
    ;;

  *) echo "usage: build.sh build|install|remove|status" >&2; exit 1 ;;
esac
