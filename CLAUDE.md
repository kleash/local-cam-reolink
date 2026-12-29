# Setting up local-cam-reolink (the iPhone app is called Lullaby)

You are helping someone run a Reolink E1 Pro locally. They may not be technical: do the work yourself, ask only for what is marked **Ask**, and check each step before the next. `README.md` explains what this is.

## Rules

- The camera password and Apple key stay in `config.env` and the `.p8` file. Never print, commit or send them. Let the person type the password into `config.env` themselves.
- Nothing goes on the public internet: no `tailscale funnel`, no port forwarding.
- Never open a second connection to the camera while the server runs. It overloads and drops video. Use `http://localhost:8787` instead.
- Say plainly that this is not a safety device and that cry alerts are experimental.

## 1. The Mac

1. Homebrew, Xcode (opened once) and the Tailscale app from https://tailscale.com/download must be there. **Ask** the person to install what is missing and to sign in to Tailscale.
2. Run `./setup.sh`. It installs, downloads, builds, and fills in this Mac's Tailscale address.
3. **Ask** where recordings should go: full quality takes about 35 GB a day and is kept for `RETENTION_DAYS`. Set `DATA_DIR`.
4. Try it without the camera: `./setup.sh start`, then `curl -s localhost:8787/status`. After about 10 seconds `camera_online` is true (a test picture).
5. Run `tailscale serve status` (the program is `/Applications/Tailscale.app/Contents/MacOS/Tailscale`). If nothing uses port 443, run `tailscale serve --bg 8787`. If something does, ask first and use `--https=<other port>`, then add that port to `SERVER_HOST`. Tailscale may print a link to switch on HTTPS; the person opens it.
6. To come back after a power cut, the Mac needs automatic login, which FileVault prevents, and must not sleep. Explain the trade-off (anyone with the Mac can then open it) and let the person decide.

## 2. The camera

1. **Ask** the person to connect it to Wi-Fi with the Reolink app, set a strong password, and turn on HTTPS, RTSP and ONVIF under Settings > Network > Advanced > Server Settings.
2. **Ask** for its address (Reolink app: Network Information) and to reserve it in the router. Set `CAM_HOST`; the person fills in `CAM_PASSWORD`.
3. Close the Reolink app and restart the server: `launchctl kickstart -k gui/$(id -u)/com.nursery-cam`. `camera_online` and then `camera_control` turn true within a minute or two. Log: `~/Library/Logs/nursery-cam.log`.
4. Take it off the internet. Explain that the Reolink app will then work only at home, if at all, and get a yes. Stop the server (`launchctl bootout gui/$(id -u)/com.nursery-cam`), find an address on the network that nothing uses, and run `uv run python offline_camera.py off <that address>`. Wait 30 seconds, run it without arguments to check, then `./setup.sh start`.

## 3. The iPhone app

1. **Ask** whether they have a paid Apple Developer account. Without one: delete the `entitlements:` part at the end of `ios/project.yml`; alerts will not work and the app must be reinstalled every 7 days.
2. Fill in `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER` in `ios/Local.xcconfig`. **Ask** the person to sign in to Xcode (Settings > Accounts), plug in the iPhone, trust the Mac and turn on Developer Mode (iPhone Settings > Privacy & Security).
3. Build and install:

       cd ios && xcodegen
       xcodebuild -project Nursery.xcodeproj -scheme Nursery -destination generic/platform=iOS -derivedDataPath build -allowProvisioningUpdates build
       xcrun devicectl list devices
       xcrun devicectl device install app --device <id> build/Build/Products/Debug-iphoneos/Nursery.app

4. The iPhone needs Tailscale too, signed in to the same network.

## 4. Alerts (paid Apple account only)

1. **Ask** the person to create a key at developer.apple.com: Certificates, IDs & Profiles > Keys > new key with Apple Push Notifications service. It can be downloaded once. Keep the `.p8` file outside this folder.
2. Fill in the four `APNS_` lines in `config.env`, restart the server, open the app, allow notifications, and press "Send a test alert" in Settings.

## 5. Finish

Check on the phone, with Wi-Fi off: live picture, sound, moving the camera, History, Privacy. Then tell the person what is on, what is off, and what you could not check.

## Changing the code

Tests: `uv run pytest`. After changing `ios/project.yml` run `xcodegen` again. Keep changes small.
