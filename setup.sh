#!/bin/bash
# ./setup.sh         installs and builds everything the server needs; safe to run again
# ./setup.sh start   starts the server and the menu bar status now and at every login
set -euo pipefail
cd "$(dirname "$0")"
TAILSCALE=/Applications/Tailscale.app/Contents/MacOS/Tailscale
AGENTS="$HOME/Library/LaunchAgents"
LOG="$HOME/Library/Logs/nursery-cam.log"

download() { # address, checksum, file
  [ -f "$3" ] && return
  curl -fL --progress-bar -o "$3.part" "$1"
  echo "$2  $3.part" | shasum -a 256 -c - >/dev/null || { rm "$3.part"; echo "Wrong checksum: $1"; exit 1; }
  mv "$3.part" "$3"
}

agent() { # label, the rest of the plist
  local plist="$AGENTS/$1.plist"
  if [ -f "$plist" ] && ! grep -qF "<string>$PWD/" "$plist"; then
    echo "$plist belongs to another copy of this project. Remove that one first."; exit 1
  fi
  mkdir -p "$AGENTS"
  cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>$1</string><key>RunAtLoad</key><true/>$2</dict></plist>
PLIST
  launchctl bootout "gui/$(id -u)/$1" 2>/dev/null && sleep 3
  launchctl bootstrap "gui/$(id -u)" "$plist"
}

if [ "${1:-}" = start ]; then
  agent com.nursery-cam "<key>KeepAlive</key><true/><key>WorkingDirectory</key><string>$PWD/</string>
<key>ProgramArguments</key><array><string>$PWD/.venv/bin/uvicorn</string><string>nursery:app</string><string>--host</string><string>127.0.0.1</string><string>--port</string><string>8787</string></array>
<key>EnvironmentVariables</key><dict><key>PATH</key><string>/opt/homebrew/bin:/usr/bin:/bin</string></dict>
<key>StandardOutPath</key><string>$LOG</string><key>StandardErrorPath</key><string>$LOG</string>"
  agent com.nursery-cam.menubar "<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict><key>LimitLoadToSessionType</key><string>Aqua</string>
<key>ProgramArguments</key><array><string>$PWD/bin/lullaby-menubar</string></array>"
  echo "Started. Log: $LOG"
  exit
fi

[ "$(uname -m)" = arm64 ] || { echo "This needs a Mac with Apple Silicon (M1 or later)."; exit 1; }
command -v brew >/dev/null || { echo "Install Homebrew first: https://brew.sh"; exit 1; }
xcrun --find swiftc >/dev/null || { echo "Install Xcode from the App Store first, and open it once."; exit 1; }
for tool in ffmpeg uv xcodegen; do command -v $tool >/dev/null || brew install $tool; done
uv sync

mkdir -p bin models testdata
download https://github.com/AlexxIT/go2rtc/releases/download/v1.11.0/go2rtc_darwin_arm64.tar.gz \
  9f05e7997efe15305b4287894925d0c422a3b98b685f741be711f265d509dbaf bin/go2rtc.tar.gz
tar -xzOf bin/go2rtc.tar.gz go2rtc_darwin_arm64 > bin/go2rtc
chmod +x bin/go2rtc
download https://github.com/opencv/opencv_zoo/raw/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx \
  8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4 models/face_detection_yunet_2023mar.onnx
download https://github.com/opencv/opencv_zoo/raw/main/models/face_recognition_sface/face_recognition_sface_2021dec.onnx \
  0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79 models/face_recognition_sface_2021dec.onnx
swiftc -O cry/cry-listener.swift -o bin/cry-listener
swiftc -O menubar/menubar.swift -o bin/lullaby-menubar
[ -f testdata/fake-camera.mp4 ] || ffmpeg -loglevel error -f lavfi -i testsrc2=size=1280x720:rate=15 -f lavfi -i sine=frequency=440:sample_rate=16000 \
  -t 60 -c:v libx264 -preset veryfast -g 30 -pix_fmt yuv420p -c:a aac testdata/fake-camera.mp4

[ -f config.env ] || { cp config.example.env config.env; chmod 600 config.env; }
[ -f ios/Local.xcconfig ] || cp ios/Local.example.xcconfig ios/Local.xcconfig
if ip=$(TAILSCALE_BE_CLI=1 "$TAILSCALE" ip -4 2>/dev/null); then
  name=$(TAILSCALE_BE_CLI=1 "$TAILSCALE" status --json | python3 -c 'import json, sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
  sed -i '' "s/^WEBRTC_CANDIDATE=$/WEBRTC_CANDIDATE=$ip:8555/" config.env
  sed -i '' "s/^SERVER_HOST =$/SERVER_HOST = $name/" ios/Local.xcconfig
else
  echo "Tailscale is not connected. Install it from https://tailscale.com/download, sign in, and run this again."
fi
echo "Built. Next: fill in config.env, then ./setup.sh start"
