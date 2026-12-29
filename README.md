# local-cam-reolink

A home camera that stays at home. A Reolink E1 Pro is watched by your own Mac, and you see it on your iPhone from anywhere over Tailscale. The camera itself has no internet access, and there is no cloud account for your video. The iPhone app is called Lullaby.

> **Not a safety or medical device.** This is a hobby project tested in one home, with one camera. Cry detection is experimental and off by default. Do not rely on it to keep a child safe.

<img src="docs/screenshots/live.png" width="24%" alt="Live picture with buttons for privacy, listening, recording and sound">
<img src="docs/screenshots/history.png" width="24%" alt="History with a timeline of events">
<img src="docs/screenshots/activity.png" width="24%" alt="List of events with pictures">
<img src="docs/screenshots/privacy.png" width="24%" alt="Privacy mode: no picture, sound or recording">

*The app with a drawn demo scene instead of a real room.*

## What it does

- Live video with sound, talk-back, pan and tilt, saved positions, zoom and full screen
- History with a scrolling timeline and 1x to 10x speed, time-lapse, and clips of events
- Alerts for people, motion, loud sounds and a camera that goes offline
- Privacy mode by button, or automatically while your phone is at home: the lens turns away and nothing is watched, heard or recorded
- Listening off switches off the camera's own microphone
- Off by default: face recognition, sleep tracking, cry alerts. All of it runs on the Mac.

## What you need

- A Reolink **E1 Pro**. Other Reolink cameras may work but are untested.
- A Mac with Apple Silicon that stays on. Sleep tracking uses about 6 GB of its memory.
- An iPhone with iOS 17 or later, and Xcode on the Mac to install the app on it
- A free [Tailscale](https://tailscale.com) account
- For alerts on the phone: a paid Apple Developer account. Without one, everything else works, but Apple makes you reinstall the app every 7 days.

## Set it up with Claude

Download this folder to the Mac, open [Claude Code](https://claude.com/claude-code) in it and say:

> Set this up for me.

`CLAUDE.md` tells Claude the steps and what to ask you. The same file works as a manual if you prefer to do it by hand. To look around before you own the camera, leave `CAM_HOST` empty: you get a test picture.

## What leaves your home

| What | Where it goes |
|---|---|
| Video and sound | Only to your own devices, encrypted by Tailscale. If no direct connection is possible, Tailscale relays it, still encrypted. |
| Alerts, if you set them up | Short texts such as "Someone is in the room" (with a name if you use face recognition) go through Apple, as every iPhone notification does. |
| The camera | Nothing, once `offline_camera.py off` has run. |
| Setup | Downloads the programs and models. Sleep tracking downloads its model (several GB) the first time it is on. |

**The server has no password of its own.** Every device in your Tailscale network that can reach the Mac can watch. Do not share the Mac with people you would not give the camera to, never use `tailscale funnel`, and never forward ports 8787 or 8555 in your router.

Recordings are not encrypted by this project; anyone who can use the Mac can open them. Tell the people in your home that there is a camera, and ask before you name a face.

## How it works

    E1 Pro --RTSP--> go2rtc --> recorder, cry listener, iPhone (WebRTC)
                        nursery.py: events, alerts, history, camera control

- `nursery.py`: the server. `go2rtc.yaml`: video relay settings. `config.env`: your settings.
- `vision.py`, `crib_eye.py`, `sleep.py`: faces, movement and sleep. `cry/`: feeds sound to Apple's built-in sound classifier.
- `ios/`: the iPhone app (SwiftUI). `menubar/`: status in the Mac's menu bar.

## Things we learned about the E1 Pro

- It is easily overloaded. A second viewer or the Reolink app can make video and sound drop out, so the Mac holds the only stream and passes it on.
- It returns to position 0 after 60 seconds ("guard point"). The server switches that off.
- Its web interface takes seconds per command and serves one client at a time; its own port 9000 is much faster.
- Right after a move it may accept a saved position and do nothing, so the server checks and retries.
- Without internet its clock can drift, so the time printed on the picture may be wrong. History uses the Mac's clock.

## Licence

MIT, see `LICENSE`. Setup downloads parts with their own licences: [go2rtc](https://github.com/AlexxIT/go2rtc) (MIT), [YuNet](https://github.com/opencv/opencv_zoo/tree/main/models/face_detection_yunet) (MIT) and [SFace](https://github.com/opencv/opencv_zoo/tree/main/models/face_recognition_sface) (Apache 2.0) from OpenCV, plus ffmpeg from Homebrew and the Python packages in `pyproject.toml`.

Not affiliated with or endorsed by Reolink, Apple or Tailscale.
