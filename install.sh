#!/bin/bash
set -euo pipefail

REPO_URL="https://github.com/lysanderlyu/hermes-menubar.git"
APP_NAME="HermesBar"
SRC_DIR="$HOME/.cache/hermes-menubar-src"
if [ -w /Applications ]; then
  APP_DIR="/Applications/$APP_NAME.app"
else
  APP_DIR="$HOME/Applications/$APP_NAME.app"
fi
NO_OPEN=0

for arg in "$@"; do
  case "$arg" in
    --no-open) NO_OPEN=1 ;;
    -h|--help)
      echo "Usage: ./install.sh [--no-open]"
      exit 0
      ;;
  esac
done

if [ ! -f "main.swift" ] || [ ! -f "Info.plist" ]; then
  if [ -d "$SRC_DIR/.git" ]; then
    git -C "$SRC_DIR" pull --ff-only
  else
    mkdir -p "$(dirname "$SRC_DIR")"
    git clone --depth 1 "$REPO_URL" "$SRC_DIR"
  fi
  cd "$SRC_DIR"
fi

if ! command -v swiftc >/dev/null 2>&1; then
  echo "swiftc not found. Install Xcode Command Line Tools first: xcode-select --install" >&2
  exit 1
fi

mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "Info.plist" "$APP_DIR/Contents/Info.plist"
if [ -f "avatar.png" ]; then
  cp "avatar.png" "$APP_DIR/Contents/Resources/avatar.png"
fi
if [ -f "AppIcon.icns" ]; then
  cp "AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi
if [ -f "Assets.car" ]; then
  cp "Assets.car" "$APP_DIR/Contents/Resources/Assets.car"
fi
if [ -f "commands.json" ]; then
  cp "commands.json" "$APP_DIR/Contents/Resources/commands.json"
fi
if [ -f "hermes_gateway_bridge.py" ]; then
  cp "hermes_gateway_bridge.py" "$APP_DIR/Contents/Resources/hermes_gateway_bridge.py"
fi

swiftc -swift-version 5 "main.swift" \
  -o "$APP_DIR/Contents/MacOS/$APP_NAME.new" \
  -framework Cocoa -framework Carbon -framework UserNotifications -framework ServiceManagement

mv "$APP_DIR/Contents/MacOS/$APP_NAME.new" "$APP_DIR/Contents/MacOS/$APP_NAME"
chmod +x "$APP_DIR/Contents/MacOS/$APP_NAME"

# Ad-hoc signing keeps local rebuilds launchable on Apple Silicon.
/usr/bin/codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true

echo "Installed: $APP_DIR"
echo "Press Ctrl+Option+Space from any app to open HermesBar."

if [ "$NO_OPEN" = 1 ]; then
  exit 0
fi

# If the old process is still running, tell the user instead of killing anything.
if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
  echo "HermesBar is already running; quit it from the menu bar (right-click -> Quit) and reopen:"
  echo "  open \"$APP_DIR\""
else
  open "$APP_DIR"
fi
