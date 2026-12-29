"""Nursery camera service.

Keeps go2rtc, the recorder and the cry listener running, turns what they and the
camera report into events and push alerts, and serves the iPhone app.

Run: uv run uvicorn nursery:app --host 127.0.0.1 --port 8787
"""
import asyncio
import base64
import gzip
import html
import ipaddress
import json
import logging
import os
import re
import signal
import sqlite3
import sys
import time
import urllib.request
from collections import deque
from contextlib import asynccontextmanager
from datetime import datetime, timedelta
from functools import lru_cache
from pathlib import Path
from urllib.parse import quote

import websockets
from fastapi import FastAPI, HTTPException, Request, WebSocket
from fastapi.responses import FileResponse, Response

import sleep

ROOT = Path(__file__).parent
log = logging.getLogger("nursery")


def load_config(path: Path) -> dict:
    cfg = {}
    for line in path.read_text().splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            key, value = line.split("=", 1)
            cfg[key.strip()] = value.strip()
    return cfg


CFG = load_config(ROOT / "config.env")
DATA = Path(CFG.get("DATA_DIR") or ROOT / "data").expanduser()
REC, CLIPS, SNAPS = DATA / "recordings", DATA / "clips", DATA / "snapshots"
LIGHT, FACES = DATA / "light", DATA / "faces"  # small copies and preview pictures of the recordings; face pictures
TAILSCALE = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
GO2RTC = "127.0.0.1:1984"
RTSP = "rtsp://127.0.0.1:8554/cam"
CLIP_BEFORE, CLIP_AFTER = 10, 30  # seconds of video kept around an event

DEFAULT_SETTINGS = {
    "cry_alert": False,  # experimental: not yet proven on a real baby, so nobody should rely on it
    "cry_threshold": 0.4,  # 0..1 confidence from Apple's classifier; lower = more sensitive
    "cry_seconds": 10,  # how long crying must go on before it counts
    "sound_alert": False,
    "sound_db": -20.0,  # dBFS; louder than this for 3 s counts as a loud sound
    "motion_alert": False,
    "person_alert": True,
    "offline_alert": True,
    "wake_alert": False,
    "listening_on": True,  # off: the camera's microphone is off, so no live sound, no cry detection, silent recordings
    "recording_on": True,
    "quiet_on": False,  # mutes sound, motion and person alerts; crying and camera problems always come through
    "quiet_from": 1320,  # minutes after midnight
    "quiet_to": 420,
    "faces_on": False,
    "sleep_on": False,
    "summary_at": 480,  # morning summary, minutes after midnight
    "crib_x": 0.0,  # the crib in the picture, as shares of its width and height
    "crib_y": 0.0,
    "crib_w": 1.0,
    "crib_h": 1.0,
}
TITLES = {
    "cry": "Crying",
    "sound": "Loud sound",
    "motion": "Motion",
    "person": "Someone is in the room",
    "camera_offline": "Camera offline",
    "camera_online": "Camera back online",
    "test": "Test alert",
    "privacy_on": "Privacy mode on",
    "privacy_off": "Privacy mode off, watching again",
    "asleep": "Fell asleep",
    "awake": "Woke up",
    "summary": "Last night",
}
ALERT_SETTING = {
    "cry": "cry_alert",
    "sound": "sound_alert",
    "motion": "motion_alert",
    "person": "person_alert",
    "camera_offline": "offline_alert",
    "camera_online": "offline_alert",
    "asleep": "wake_alert",
    "awake": "wake_alert",
}
QUIET_KINDS = {"sound", "motion", "person", "privacy_on", "privacy_off"}


# --- Pure rules (covered by test_nursery.py) ---------------------------------


class Sustained:
    """True once at least 60% of the readings in the last `seconds` were over the threshold."""

    def __init__(self):
        self.readings = deque()

    def update(self, now: float, value: float, threshold: float, seconds: float) -> bool:
        self.readings.append((now, value >= threshold))
        while self.readings[0][0] < now - seconds:
            self.readings.popleft()
        covered = now - self.readings[0][0] >= seconds * 0.8  # don't fire on the first loud reading
        return covered and sum(hit for _, hit in self.readings) >= 0.6 * len(self.readings)


class Episodes:
    """Collapses a repeating trigger into one event: a new episode starts only after `gap` quiet seconds."""

    def __init__(self, gap: float = 120):
        self.gap, self.last = gap, {}

    def starts(self, kind: str, now: float) -> bool:
        previous, self.last[kind] = self.last.get(kind), now
        return previous is None or now - previous > self.gap


def is_quiet(minute: int, start: int, end: int) -> bool:
    """Quiet hours may run past midnight."""
    return start <= minute < end if start <= end else minute >= start or minute < end


def track_ticks(track: bytes) -> int:
    """How long one track's part of a video fragment lasts, in clock ticks: the sum of its frame lengths (MP4 boxes tfhd and trun)."""
    word = lambda at: int.from_bytes(track[at : at + 4])
    head = track.find(b"tfhd") + 4
    flags, at = word(head), head + 8
    at += 8 * bool(flags & 1) + 4 * bool(flags & 2)
    usual = word(at) if flags & 8 else 0
    total, run = 0, track.find(b"trun")
    while run >= 0:
        flags, count = word(run + 4), word(run + 8)
        at = run + 12 + 4 * bool(flags & 1) + 4 * bool(flags & 4)
        step = 4 * sum(bool(flags & bit) for bit in (0x100, 0x200, 0x400, 0x800))
        total += sum(word(at + i * step) for i in range(count)) if flags & 0x100 else usual * count
        run = track.find(b"trun", at + count * step)
    return total


@lru_cache(maxsize=None)
def recording_info(path: Path) -> tuple[int, float, list[tuple[int, float]]]:
    """(bytes before the first video fragment, seconds of video, [(byte offset, start second) of each fragment]) of a finished recording.
    0 seconds if it is empty or broken."""
    init, scale, fragments, last = 0, 1, [], b""
    with path.open("rb") as f:
        at = 0
        while len(head := f.read(8)) == 8:
            size, kind = int.from_bytes(head[:4]), head[4:]
            if kind in (b"moov", b"moof"):
                box = f.read(size - 8)
                if kind == b"moov":  # clock rate of the first track, the video
                    init, scale = at + size, int.from_bytes(box[(i := box.find(b"mdhd") + 16) : i + 4])
                for track in box.split(b"traf")[1:] if kind == b"moof" else []:
                    header, i = track.find(b"tfhd"), track.find(b"tfdt")
                    if track[header + 8 : header + 12] == b"\0\0\0\1":  # the video; its start time here is 32 or 64 bits
                        fragments.append((at, int.from_bytes(track[i + 8 : i + (16 if track[i + 4] else 12)]) / scale))
                        last = track
            at += max(size, 8)
            f.seek(at)
    seconds = fragments[-1][1] - fragments[0][1] + track_ticks(last) / scale if fragments else 0
    return init, seconds if seconds < 300 else 0, fragments


def pieces(info: tuple, size: int, length: float = 6) -> list[tuple[float, int, int]]:
    """Cuts a recording into (seconds, bytes, offset) pieces of about `length` seconds, so a jump loads little."""
    init, seconds, fragments = info
    starts = [(init, fragments[0][1])]
    for at, second in fragments[1:]:
        if second - starts[-1][1] >= length:
            starts.append((at, second))
    ends = [*starts[1:], (size, fragments[0][1] + seconds)]
    return [(end - second, following - at, at) for (at, second), (following, end) in zip(starts, ends)]


def segments_for(starts: list[float], t0: float, t1: float) -> list[int]:
    """Indexes of the recordings overlapping [t0, t1]. Each recording runs until the next one starts."""
    return [i for i, s in enumerate(starts) if s <= t1 and (i + 1 == len(starts) or starts[i + 1] > t0)]


# --- State -------------------------------------------------------------------

db: sqlite3.Connection = None
cam = None  # reolink_aio Host while camera control is connected
tasks = set()
episodes = Episodes()
audio = {"cry": 0.0, "db": -100.0}
recorder_alive = listener_alive = time.time()
helpers = {}  # running helper programs by name
online = True


def spawn(coro):
    task = asyncio.ensure_future(coro)
    tasks.add(task)
    task.add_done_callback(tasks.discard)


def settings() -> dict:
    stored = {k: json.loads(v) for k, v in db.execute("select key, value from settings") if k in DEFAULT_SETTINGS}
    return DEFAULT_SETTINGS | stored


def remember(key: str, value):
    db.execute("insert or replace into settings(key, value) values (?, ?)", ("_" + key, json.dumps(value)))
    db.commit()


def recall(key: str, default=None):
    row = db.execute("select value from settings where key = ?", ("_" + key,)).fetchone()
    return json.loads(row[0]) if row else default


def crib(s: dict) -> tuple[float, float, float, float]:
    return s["crib_x"], s["crib_y"], s["crib_w"], s["crib_h"]


# --- Events and push ---------------------------------------------------------


def fetch_frame() -> bytes:
    with urllib.request.urlopen(f"http://{GO2RTC}/api/frame.jpeg?src=cam", timeout=10) as r:
        frame = r.read()
    if not frame:
        raise RuntimeError("empty frame")
    return frame


async def record(kind: str, detail: str = ""):
    event_id = db.execute("insert into events(ts, kind, detail) values (?, ?, ?)", (time.time(), kind, detail)).lastrowid
    db.commit()
    log.info("event %s: %s %s", event_id, kind, detail)
    try:
        if not kind.startswith("privacy"):
            (SNAPS / f"{event_id}.jpg").write_bytes(await asyncio.to_thread(fetch_frame))
    except Exception as e:
        log.info("no snapshot for event %s: %s", event_id, e)
    key, s, now = ALERT_SETTING.get(kind), settings(), datetime.now()
    if s["quiet_on"] and kind in QUIET_KINDS and is_quiet(now.hour * 60 + now.minute, s["quiet_from"], s["quiet_to"]):
        return
    if key is None or s[key]:
        await push(TITLES[kind], detail, event_id)


async def trigger(kind: str, detail: str = ""):
    if episodes.starts(kind, time.time()):
        if kind == "person" and settings()["faces_on"]:
            detail = await who_is_there()
        await record(kind, detail)


_faces = None


def look_for_faces(known: list[tuple[str, bytes]]) -> tuple[set[str], list]:
    """Looks at the live picture for up to 6 seconds: (names recognised, new faces as (vector, picture))."""
    global _faces
    import vision

    _faces = _faces or vision.Faces()
    names, strangers = set(), []
    for _ in range(4):
        for vector, picture in _faces.find(fetch_frame()):
            if name := vision.best_match(vector, known):
                names.add(name)
            else:
                strangers.append((vector.astype("float32").tobytes(), picture))
        if names:
            break
        time.sleep(1)
    return names, strangers


async def who_is_there() -> str:
    """Names people already named in the app, and keeps one picture of an unknown face so it can be named. Never delays an alert for long, never stops one."""
    known = db.execute("select coalesce(name, ''), vector from faces").fetchall()
    try:
        names, strangers = await asyncio.wait_for(asyncio.to_thread(look_for_faces, known), 12)
    except Exception as e:
        log.warning("face check failed: %r", e)
        return ""
    names.discard("")  # seen before, not named yet
    if strangers and not names:
        vector, picture = strangers[0]
        face_id = db.execute("insert into faces(ts, vector) values (?, ?)", (time.time(), vector)).lastrowid
        db.commit()
        (FACES / f"{face_id}.jpg").write_bytes(picture)
    return "Looks like " + " and ".join(sorted(names)) if names else ""


_apns = {}


async def push(title: str, body: str, event_id: int):
    if not CFG.get("APNS_KEY_FILE"):
        return
    from aioapns import APNs, NotificationRequest

    message = {
        "aps": {"alert": {"title": title, "body": body}, "sound": "default", "interruption-level": "time-sensitive"},
        "event_id": event_id,
    }
    for token, sandbox in db.execute("select token, sandbox from devices").fetchall():
        if sandbox not in _apns:
            _apns[sandbox] = APNs(
                key=Path(CFG["APNS_KEY_FILE"]).expanduser().read_text(),  # aioapns 4 takes the key text, not a path
                key_id=CFG["APNS_KEY_ID"],
                team_id=CFG["APNS_TEAM_ID"],
                topic=CFG["APNS_BUNDLE_ID"],
                use_sandbox=bool(sandbox),
            )
        request = NotificationRequest(device_token=token, message=message)
        try:
            try:
                result = await _apns[sandbox].send_notification(request)
            except Exception as e:  # an idle connection to Apple goes stale; the second try opens a new one
                log.info("push retry after %r", e)
                result = await _apns[sandbox].send_notification(request)
        except Exception as e:
            log.warning("push failed: %r", e)
            continue
        if not result.is_successful:
            log.warning("push rejected: %s", result.description)
            if result.description in ("BadDeviceToken", "Unregistered"):
                db.execute("delete from devices where token = ?", (token,))
                db.commit()


# --- Background work ---------------------------------------------------------


async def keep_running(name: str, cmd, env: dict = None, on_line=None):
    """Run a helper program forever, restarting it when it exits. cmd: a list, or a function giving the list for the current settings (None = don't run now)."""
    while True:
        while not (current := cmd() if callable(cmd) else cmd):
            await asyncio.sleep(1)
        proc = await asyncio.create_subprocess_exec(*current, env=env, stdout=asyncio.subprocess.PIPE if on_line else None)
        helpers[name] = proc
        if on_line:
            async for line in proc.stdout:
                on_line(line.decode(errors="replace").strip())
        code = await proc.wait()
        log.warning("%s exited (%s); restarting in 3 s", name, code)
        await asyncio.sleep(3)


def restart_helper(name: str):
    """keep_running starts it again."""
    if name in helpers and helpers[name].returncode is None:
        try:
            helpers[name].terminate()
        except ProcessLookupError:
            pass  # it stopped by itself just now


cry_rule, sound_rule = Sustained(), Sustained()


def on_audio(line: str):
    try:
        reading = json.loads(line)
    except ValueError:
        return
    global listener_alive
    listener_alive = time.time()
    audio.update(reading)
    now, s = time.time(), settings()
    if cry_rule.update(now, reading["cry"], s["cry_threshold"], s["cry_seconds"]):
        spawn(trigger("cry"))
    if sound_rule.update(now, reading["db"], s["sound_db"], 3):
        spawn(trigger("sound"))


def on_recorder(line: str):
    # ffmpeg -progress prints "frame=N" twice a second while video is arriving
    global recorder_alive
    if line.startswith("frame=") and line != on_recorder.last:
        on_recorder.last, recorder_alive = line, time.time()


on_recorder.last = ""


def privacy() -> bool:
    return bool(cam and cam.baichuan.privacy_mode(0))


async def set_privacy(on: bool):
    await camera_do(lambda c: c.baichuan.set_privacy_mode(0, on))
    if not on:
        restart_helper("recorder")  # the camera's clock jumps here; a fresh file keeps the recording playable
        await camera_do(match_microphone)  # Listening may have been switched while it slept


async def match_microphone(c):
    """Listening off = the camera's own microphone is off, so no sound leaves the camera, not even to this Mac. (It keeps sending a sound track, with pure silence in it.)"""
    want = int(settings()["listening_on"])

    async def matches() -> bool:
        await c.baichuan.GetEnc(0)
        found = c._enc_settings.get(0, {})  # the library's own audio flag only says whether all streams have sound
        return all(found.get(stream, {}).get("audio") == want for stream in ("mainStream", "subStream"))

    if await matches():
        return
    await c.baichuan.SetEnc(Enc={"channel": 0, "audio": want})
    if not await matches():
        raise ValueError("The camera did not switch its microphone. Try again.")
    log.info("camera microphone %s", "on" if want else "off")


async def run(*cmd: str) -> str:
    env = os.environ | {"TAILSCALE_BE_CLI": "1"}  # without it, Tailscale's program tries to open its window
    proc = await asyncio.create_subprocess_exec(*cmd, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL, env=env)
    return (await proc.communicate())[0].decode(errors="replace")


async def phone_is_home(tailscale_ip: str) -> bool | None:
    """True: on this Mac's Wi-Fi network. False: certainly elsewhere. None: no sign either way (a sleeping phone may skip an answer)."""
    route = re.search(r" via (\d+\.\d+\.\d+\.\d+):", await run(TAILSCALE, "ping", "-c", "3", "--timeout", "3s", tailscale_ip))
    if not route:  # asleep, off, or only reachable through a relay
        return None
    return ipaddress.ip_address(route[1]) in ipaddress.ip_network(CFG["CAM_HOST"] + "/24", strict=False)


async def auto_privacy():
    """Privacy mode while a phone that asked for it is on the home Wi-Fi. Acts only on arriving and leaving, so the button still works in between."""
    last_seen = {}
    while True:
        await asyncio.sleep(20)
        phones = [ip for ip, in db.execute("select tailscale_ip from devices where auto_privacy = 1 and tailscale_ip is not null")]
        home = False
        if phones:
            try:
                for ip in phones:
                    seen = await phone_is_home(ip)
                    if seen is not None:
                        last_seen[ip] = time.time() if seen else 0
                # after a restart, believe the last known state until the phone has had 15 minutes to show itself
                home = any(time.time() - last_seen.setdefault(ip, time.time() if recall("home") else 0) < 900 for ip in phones)
            except Exception as e:
                log.warning("home check failed: %r", e)
                continue
        if home == bool(recall("home")):
            continue
        try:
            if home and not privacy():
                await set_privacy(True)
                remember("auto_private", True)
                await record("privacy_on", "You're home. The camera is not watching or listening.")
            elif not home and recall("auto_private"):
                if phones and privacy():  # switching the setting off never wakes the camera; the Privacy button does
                    await set_privacy(False)
                    await record("privacy_off", "You left home.")
                remember("auto_private", False)
        except HTTPException as e:
            log.warning("at-home privacy: %s; trying again", e.detail)
            continue
        remember("home", home)


async def heartbeat():
    """Pings an outside service every minute while the monitor is healthy; that service alerts when the pings stop (Mac, power or internet down)."""
    while CFG.get("HEARTBEAT_URL"):
        if online:
            try:
                await asyncio.to_thread(lambda: urllib.request.urlopen(CFG["HEARTBEAT_URL"], timeout=10).close())
            except Exception as e:
                log.info("heartbeat not delivered: %r", e)
        await asyncio.sleep(60)


# --- Previews, light copies and sleep: work done on each finished recording ---


class CribEye:
    """The local vision model, in its own process and only while sleep tracking is on (it takes about 6 GB of memory)."""

    proc = None

    async def look(self, picture: Path) -> dict:
        if self.proc is None or self.proc.returncode is not None:
            self.proc = await asyncio.create_subprocess_exec(
                sys.executable, str(ROOT / "crib_eye.py"), stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL
            )
            await asyncio.wait_for(self.proc.stdout.readline(), 600)
        self.proc.stdin.write(f"{picture}\n".encode())
        try:
            return json.loads(await asyncio.wait_for(self.proc.stdout.readline(), 60))
        except Exception:
            self.stop()
            raise

    def stop(self):
        if self.proc and self.proc.returncode is None:
            self.proc.kill()
        self.proc = None


crib_eye = CribEye()


async def make_light(path: Path):
    """The small copy (one eighth of the size), one preview picture for the minute, and a strip of six.
    Its sound always runs as long as the picture, silent where the camera sent none: iPhone players get stuck on recordings with missing sound."""
    name, partial = path.stem, LIGHT / f"{path.stem}.partial.mp4"
    with path.open("rb") as f:
        sound = "0:a" if b"mp4a" in f.read(recording_info(path)[0]) else "1:a"
    proc = await asyncio.create_subprocess_exec(
        "nice", "ffmpeg", "-y", "-loglevel", "error", "-dts_error_threshold", "15", "-i", str(path), "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono",
        "-filter_complex", "[0:v]split=3[a][b][c];[a]scale=896:504,setsar=1[light];[b]scale=160:-2[one];[c]fps=1/10:round=down,scale=240:-2,tile=6x1[strip];"
        f"[{sound}]aresample=async=1000:first_pts=0,apad[sound]",
        "-map", "[light]", "-map", "[sound]", "-c:v", "h264_videotoolbox", "-b:v", "500k", "-g", "40", "-c:a", "aac", "-b:a", "48k", "-shortest",
        "-movflags", "+frag_keyframe+empty_moov+default_base_moof", str(partial),
        "-map", "[one]", "-frames:v", "1", "-q:v", "7", "-update", "1", str(LIGHT / f"{name}.jpg"),
        "-map", "[strip]", "-frames:v", "1", "-q:v", "6", "-update", "1", str(LIGHT / f"{name}.strip.jpg"),
    )
    if await proc.wait():
        partial.unlink(missing_ok=True)
        (LIGHT / f"{name}.failed").touch()  # a broken recording; don't try it again every time
    else:
        partial.rename(LIGHT / f"{name}.mp4")


async def watch_sleep(path: Path):
    import vision

    s, ts = settings(), recorded_at(path)
    motion = await asyncio.to_thread(vision.motion, LIGHT / path.name, crib(s))
    picture = await asyncio.to_thread(vision.crib_picture, path, crib(s))
    if not picture:
        return
    shot = DATA / "crib-now.jpg"
    shot.write_bytes(picture)
    seen = await crib_eye.look(shot)
    if "error" in seen:
        log.warning("crib check: %s", seen["error"])
        return
    crying = db.execute("select 1 from events where kind = 'cry' and ts between ? and ?", (ts - 60, ts + 60)).fetchone() is not None
    state = sleep.classify(seen["baby"], seen["eyes_open"], motion, crying)
    breaths = await asyncio.to_thread(vision.breathing, path, crib(s)) if state == "asleep" else None
    db.execute("insert or replace into minutes(ts, state, adult, motion, breaths) values (?, ?, ?, ?, ?)", (ts, state, seen["adult"], motion, breaths))
    db.commit()
    now = current_sleep()
    before = recall("sleep_state")
    if now and now["state"] != before:
        remember("sleep_state", now["state"])
        if now["state"] == "asleep":
            await record("asleep")
        elif before == "asleep":
            await record("awake")


def readings(start: float, end: float) -> list[tuple]:
    return db.execute("select ts, state, adult, breaths from minutes where ts >= ? and ts < ? order by ts", (start, end)).fetchall()


def current_sleep() -> dict | None:
    """What the crib shows now, once it has been the same for 5 minutes."""
    now = time.time()
    parts = [b for b in sleep.blocks([(ts, state) for ts, state, _, _ in readings(now - 86400, now)]) if b["end"] - b["start"] >= 300]
    if not parts or now - parts[-1]["end"] > 600 or not settings()["sleep_on"]:
        return None
    return {"state": parts[-1]["state"], "since": parts[-1]["start"]}


async def process_recordings():
    waiting = []
    while True:
        await asyncio.sleep(0.2 if waiting else 5)
        try:
            waiting = [p for p in sorted(REC.glob("*.mp4"))[:-1] if not (LIGHT / p.name).exists() and not (LIGHT / f"{p.stem}.failed").exists()]
            if waiting:  # newest first, so today's timeline is ready before any backlog
                if recording_info(waiting[-1])[1]:
                    await make_light(waiting[-1])
                    if settings()["sleep_on"] and time.time() - recorded_at(waiting[-1]) < 600 and (LIGHT / waiting[-1].name).exists():
                        await watch_sleep(waiting[-1])
                else:
                    (LIGHT / f"{waiting[-1].stem}.failed").touch()
            if not settings()["sleep_on"]:
                crib_eye.stop()
            await morning_summary()
        except Exception as e:
            log.warning("processing recordings: %r", e)
            await asyncio.sleep(30)


def night_bounds(day: str) -> tuple[float, float]:
    """The night that starts on this day: noon to noon."""
    noon = datetime.strptime(day, "%Y%m%d") + timedelta(hours=12)
    return noon.timestamp(), (noon + timedelta(days=1)).timestamp()


def night_report(day: str) -> dict:
    rows = readings(*night_bounds(day))
    breaths = [b for *_, b in rows if b]
    return {"day": day, **sleep.report([(ts, state, bool(adult)) for ts, state, adult, _ in rows]), "breaths": round(sum(breaths) / len(breaths)) if len(breaths) >= 10 else None}


async def morning_summary():
    now, s = datetime.now(), settings()
    today = now.strftime("%Y%m%d")
    if not s["sleep_on"] or recall("summary_day") == today or not 0 <= now.hour * 60 + now.minute - s["summary_at"] < 180:
        return
    remember("summary_day", today)
    night = night_report((now - timedelta(days=1)).strftime("%Y%m%d"))
    if night["asleep"] >= 120:
        await record("summary", f"Slept {night['asleep'] // 60} h {night['asleep'] % 60} min, longest stretch {night['longest'] // 60} h {night['longest'] % 60} min, {night['wakes']} wake-ups. Score {night['score']}.")


async def watchdog():
    """The recorder sits at the end of camera -> go2rtc -> ffmpeg, so if it stalls, the monitor is blind."""
    global online, recorder_alive, listener_alive
    restarted = 0
    while True:
        await asyncio.sleep(15)
        if privacy():
            recorder_alive = listener_alive = time.time()  # no video on purpose, not a fault
        if not settings()["listening_on"]:
            listener_alive = time.time()
        # After a camera dropout go2rtc can reconnect with video and sound mixed up, and never recovers by itself.
        if time.time() - max(min(recorder_alive, listener_alive), restarted) > 60:
            log.warning("no video or no sound for a minute: restarting go2rtc")
            restart_helper("go2rtc")
            restarted = time.time()
        now_online = time.time() - recorder_alive < 60
        if now_online != online:
            online = now_online
            await record("camera_online" if online else "camera_offline")


async def retention():
    while True:
        # The fake camera's test pattern is only worth keeping for about an hour.
        days = float(CFG.get("RETENTION_DAYS") or 14) if CFG.get("CAM_HOST") else 0.05
        cutoff = time.time() - days * 86400
        for folder in (REC, CLIPS, SNAPS, LIGHT):
            for path in folder.iterdir():
                if path.stat().st_mtime < cutoff:
                    path.unlink(missing_ok=True)
        db.execute("delete from events where ts < ?", (cutoff,))  # their clips and snapshots are gone
        for face_id, in db.execute("select id from faces where name is null and ts < ?", (cutoff,)).fetchall():  # faces nobody named
            (FACES / f"{face_id}.jpg").unlink(missing_ok=True)
            db.execute("delete from faces where id = ?", (face_id,))
        db.commit()
        await asyncio.sleep(3600)


async def camera_control():
    """Camera events (motion, person) and controls (pan/tilt, night vision) over Reolink's local protocol."""
    global cam
    from reolink_aio.api import Host
    from reolink_aio.exceptions import LoginPrivacyModeError

    # Motion and person are always included. Reading all settings chokes the E1 Pro: video and sound drop out for ~20 s each time.
    only = {"GetIrLights": {0: 1}}
    while True:
        host = Host(CFG["CAM_HOST"], CFG.get("CAM_USER") or "admin", CFG["CAM_PASSWORD"])
        seen, pause = {}, 30

        def on_push():
            for kind, active in (("motion", host.motion_detected(0)), ("person", host.ai_detected("people", 0))):
                if active and not seen.get(kind):
                    spawn(trigger(kind))
                seen[kind] = active

        try:
            await host.get_host_data()
            await host.get_states(only)
            await host.baichuan.get_ptz_guard(0)
            if host.ptz_guard_enabled(0):  # on from the factory: 60 s after every move the camera would turn back to its first position
                await host.baichuan.set_ptz_guard(PtzGuard={"channel": 0, "benable": 0})
                log.info("the camera's automatic return to its first position is now off")
            await match_microphone(host)
            host.baichuan.register_callback("nursery", on_push)
            await host.baichuan.subscribe_events()
            cam = host
            log.info("camera control connected: %s", host.nvr_name)
            while True:  # polling doubles as keep-alive and as a fallback if pushes stop
                await asyncio.sleep(60)
                await host.get_states(only)
                on_push()
        except LoginPrivacyModeError:
            # Started while privacy mode is on: the camera refuses the full login, but its own port still takes the privacy switch.
            log.info("camera is in privacy mode; only the privacy switch works until it ends")
            try:
                await host.baichuan.get_privacy_mode(0)
                cam = host
                while host.baichuan.privacy_mode(0):
                    await asyncio.sleep(3)
                    await host.baichuan.get_privacy_mode(0)
                pause = 0  # full login right away
            except Exception as e:
                log.warning("camera control in privacy mode: %r; retrying in 30 s", e)
        except Exception as e:
            log.warning("camera control: %s; retrying in 30 s", e)
        cam = None
        try:
            await host.logout()
        except Exception:
            pass
        await asyncio.sleep(pause)


@asynccontextmanager
async def lifespan(app):
    global db
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(message)s")
    try:
        os.setpgid(0, 0)  # own process group, so shutdown below takes down only us and our helpers
    except PermissionError:
        pass  # already a group leader (launchd)
    for folder in (REC, CLIPS, SNAPS, LIGHT, FACES):
        folder.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(DATA / "nursery.db")
    db.executescript(
        """create table if not exists events(id integer primary key, ts real, kind text, detail text);
           create table if not exists devices(token text primary key, sandbox integer);
           create table if not exists settings(key text primary key, value text);
           create table if not exists faces(id integer primary key, ts real, name text, vector blob);
           create table if not exists minutes(ts real primary key, state text, adult integer, motion real, breaths integer);"""
    )
    if "auto_privacy" not in [column[1] for column in db.execute("pragma table_info(devices)")]:
        for column in ("tailscale_ip text", "auto_privacy integer default 0"):
            db.execute(f"alter table devices add column {column}")

    if CFG.get("CAM_HOST"):
        login = f"{quote(CFG.get('CAM_USER') or 'admin', safe='')}:{quote(CFG['CAM_PASSWORD'], safe='')}"
        base = f"rtsp://{login}@{CFG['CAM_HOST']}:554/h264Preview_01_"
        # Talk gets its own small connection. On the main one, go2rtc reopens it for every talk and the camera's video and sound stall.
        sources = {"CAM_MAIN": base + "main#backchannel=0", "CAM_SUB": base + "sub#backchannel=0", "CAM_TALK": base + "sub"}
        spawn(camera_control())
        spawn(auto_privacy())
    else:
        log.warning("CAM_HOST is empty: using the fake camera in testdata/")
        fake = f"ffmpeg:{ROOT / 'testdata/fake-camera.mp4'}#input=loop"
        # The fake camera's "speaker" is this Mac's speaker, so the Talk button can be tested without a camera.
        speaker = "exec:ffplay -nodisp -fflags nobuffer -f alaw -ar 8000 -i -#backchannel=1"
        sources = {"CAM_MAIN": fake, "CAM_SUB": fake, "CAM_TALK": speaker}
    env = os.environ | sources | {"WEBRTC_CANDIDATE": CFG.get("WEBRTC_CANDIDATE", "")}

    spawn(keep_running("go2rtc", [str(ROOT / "bin/go2rtc"), "-config", str(ROOT / "go2rtc.yaml")], env=env))
    ffmpeg = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-rtsp_transport", "tcp"]

    def recorder():
        s = settings()
        sound = [] if s["listening_on"] else ["-an"]
        # "-f null": with recording off the video is still read, because the offline alert depends on it
        target = ["-f", "segment", "-segment_time", "60", "-segment_atclocktime", "1", "-reset_timestamps", "1", "-strftime", "1",
                  "-segment_format_options", "movflags=+frag_keyframe+empty_moov+default_base_moof"] if s["recording_on"] else ["-f", "null"]
        # dts_error_threshold: after a dropout the camera's clock can leap by hours; ignore leaps over 15 s
        return [*ffmpeg, "-dts_error_threshold", "15", "-i", RTSP + "?mp4", "-c", "copy", *sound, *target,
                "-progress", "pipe:1", "-nostats", str(REC / "%Y%m%d-%H%M%S.mp4") if s["recording_on"] else "-"]

    spawn(
        keep_running(
            "recorder",
            recorder,  # fragmented mp4, so the minute being written is already readable for clips
            on_line=on_recorder,
        )
    )
    # asetpts: the sound feed restarts after a camera hiccup, and its old timestamps would flood the log with warnings
    listen = " ".join([*ffmpeg, "-i", f"'{RTSP}?audio=opus'", "-vn", "-af", "asetpts=N/SR/TB", "-f", "s16le", "-ar", "16000", "-ac", "1", "-"])
    listener = ["/bin/sh", "-c", f"{listen} | '{ROOT / 'bin/cry-listener'}'"]
    spawn(keep_running("cry listener", lambda: listener if settings()["listening_on"] else None, on_line=on_audio))
    spawn(watchdog())
    spawn(retention())
    spawn(process_recordings())
    spawn(heartbeat())
    yield
    # helpers share our process group; take them down with us
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    os.killpg(0, signal.SIGTERM)


app = FastAPI(lifespan=lifespan)


# --- API for the app ---------------------------------------------------------


@app.get("/status")
async def status():
    return {
        "camera_online": online,
        "camera_control": cam is not None,
        "push_configured": bool(CFG.get("APNS_KEY_FILE")),
        "audio": audio,
        "sleep": current_sleep(),
        "at_home": bool(recall("home")),
        "outage_alert": bool(CFG.get("HEARTBEAT_URL")),
    }


@app.websocket("/rtc")
async def rtc(ws: WebSocket, src: str = "cam"):
    """WebRTC signalling, passed straight through to go2rtc. Media itself flows phone <-> go2rtc on port 8555."""
    if src not in ("cam", "cam_sub"):
        return await ws.close(code=1008)
    await ws.accept()
    async with websockets.connect(f"ws://{GO2RTC}/api/ws?src={src}") as upstream:

        async def up():
            async for message in ws.iter_text():
                await upstream.send(message)

        async def down():
            async for message in upstream:
                await ws.send_text(message)

        pumps = [asyncio.ensure_future(up()), asyncio.ensure_future(down())]
        await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
        for pump in pumps:
            pump.cancel()


@app.get("/snapshot.jpg")
async def snapshot():
    try:
        return Response(await asyncio.to_thread(fetch_frame), media_type="image/jpeg")
    except Exception:
        raise HTTPException(503, "No picture from the camera right now")


@app.get("/events")
async def events(limit: int = 50, before: float = None):
    rows = db.execute(
        "select id, ts, kind, detail from events where ts < ? order by ts desc limit ?",
        (before or time.time() + 1, min(limit, 200)),
    )
    return [{"id": i, "ts": ts, "kind": kind, "title": TITLES.get(kind, kind), "detail": detail} for i, ts, kind, detail in rows]


@app.get("/events/{event_id}/snapshot.jpg")
async def event_snapshot(event_id: int):
    path = SNAPS / f"{event_id}.jpg"
    if not path.exists():
        raise HTTPException(404, "No snapshot for this event")
    return FileResponse(path)


@app.get("/events/{event_id}/clip.mp4")
async def event_clip(event_id: int):
    row = db.execute("select ts from events where id = ?", (event_id,)).fetchone()
    if not row:
        raise HTTPException(404, "No such event")
    t0, t1 = row[0] - CLIP_BEFORE, row[0] + CLIP_AFTER
    out = CLIPS / f"{event_id}.mp4"
    if out.exists():
        return FileResponse(out)

    days = {datetime.fromtimestamp(t).strftime("%Y%m%d") for t in (t0 - 120, t1)}
    files = sorted(p for day in days for p in REC.glob(f"{day}-*.mp4"))
    starts = [datetime.strptime(p.stem, "%Y%m%d-%H%M%S").timestamp() for p in files]
    picked = segments_for(starts, t0, t1)
    if not picked:
        raise HTTPException(404, "No recording for this moment")
    finished = time.time() > t1 + 5
    target = out if finished else CLIPS / f"{event_id}.partial.mp4"  # only a complete clip is kept for reuse
    playlist = CLIPS / f"{event_id}.txt"
    playlist.write_text("".join(f"file '{files[i]}'\n" for i in picked))
    proc = await asyncio.create_subprocess_exec(
        "ffmpeg", "-y", "-loglevel", "error", "-f", "concat", "-safe", "0", "-i", str(playlist),
        "-ss", str(max(0, t0 - starts[picked[0]])), "-t", str(t1 - t0), "-c", "copy", "-movflags", "+faststart", str(target),
    )
    await proc.wait()
    playlist.unlink()
    if not target.exists() or target.stat().st_size < 1000:
        target.unlink(missing_ok=True)
        raise HTTPException(404, "No recording for this moment")
    return FileResponse(target)


def recorded_at(path: Path) -> float:
    return datetime.strptime(path.stem, "%Y%m%d-%H%M%S").timestamp()


def recordings_of(day: str) -> list[tuple[Path, tuple]]:
    """The day's finished, playable recordings with their recording_info."""
    if not re.fullmatch(r"\d{8}", day):
        raise HTTPException(404, "No such day")
    files = [p for p in sorted(REC.glob("*.mp4"))[:-1] if p.stem.startswith(day)]  # the newest one is still being written
    found = [(p, info) for p in files if (info := recording_info(p))[1]]
    if not found:
        raise HTTPException(404, "No recordings for this day")
    return found


@app.get("/{quality}/{day}.m3u8")
def day_playlist(quality: str, day: str, request: Request):
    """One day as an HLS playlist, so the phone can jump to any time without downloading the day. quality: recordings (full) or light."""
    if quality not in ("recordings", "light"):
        raise HTTPException(404)
    lines, longest = [], 1
    for path, info in recordings_of(day):
        source, address, full = path, f"../recordings/{path.name}", info[1]
        if quality == "light" and (LIGHT / path.name).exists() and (small := recording_info(LIGHT / path.name))[1]:
            source, address, info = LIGHT / path.name, path.name, small
        lines += [
            "#EXT-X-DISCONTINUITY",  # every file starts its clock at zero
            f'#EXT-X-MAP:URI="{address}",BYTERANGE="{info[0]}@0"',
            f"#EXT-X-PROGRAM-DATE-TIME:{datetime.fromtimestamp(recorded_at(path)).astimezone().isoformat(timespec='milliseconds')}",
        ]
        cuts = pieces(info, source.stat().st_size)
        if info[1] != full:  # both qualities must run equally long, or the timeline drifts
            cuts[-1] = (max(0.1, cuts[-1][0] + full - info[1]), *cuts[-1][1:])
        for seconds, size, at in cuts:
            longest = max(longest, seconds)
            lines += [f"#EXTINF:{seconds:.3f},", f"#EXT-X-BYTERANGE:{size}@{at}", address]
    head = ["#EXTM3U", "#EXT-X-VERSION:7", f"#EXT-X-TARGETDURATION:{int(longest) + 1}", "#EXT-X-PLAYLIST-TYPE:VOD"]
    body, headers = "\n".join([*head, *lines, "#EXT-X-ENDLIST", ""]).encode(), {}
    if "gzip" in request.headers.get("accept-encoding", ""):  # a full day is about 1 MB, and shrinks tenfold
        body, headers = gzip.compress(body, 5), {"Content-Encoding": "gzip"}
    return Response(body, media_type="application/vnd.apple.mpegurl", headers=headers)


@app.get("/days/{day}")
def day_overview(day: str):
    """What the timeline draws: [start, seconds] of every recording, in playlist order, and the day's events."""
    start = datetime.strptime(day, "%Y%m%d").timestamp() if re.fullmatch(r"\d{8}", day) else 0
    with sqlite3.connect(DATA / "nursery.db") as own:  # this runs in a worker thread, which needs its own connection
        found = own.execute("select ts, kind from events where ts >= ? and ts < ? order by ts", (start, start + 86400)).fetchall()
    return {"recordings": [[recorded_at(p), info[1]] for p, info in recordings_of(day)], "events": [{"ts": ts, "kind": kind} for ts, kind in found]}


@app.get("/previews/{hour}")
def previews(hour: str):
    """The hour's preview pictures by minute, in one answer, so dragging the timeline needs no waiting."""
    if not re.fullmatch(r"\d{10}", hour):
        raise HTTPException(404, "No such hour")
    found = sorted(p for p in LIGHT.glob(f"{hour[:8]}-{hour[8:]}*.jpg") if not p.name.endswith(".strip.jpg"))
    return {str(int(recorded_at(p))): base64.b64encode(p.read_bytes()).decode() for p in found}


@app.get("/light/{name}.mp4")
def light_recording(name: str):
    return kept_file(LIGHT, name, ".mp4")


@app.get("/light/{name}.strip.jpg")
def preview_strip(name: str):
    return kept_file(LIGHT, name, ".strip.jpg")


def kept_file(folder: Path, name: str, ending: str) -> FileResponse:
    path = folder / (name + ending)
    if not re.fullmatch(r"\d{8}-\d{6}", name) or not path.exists():
        raise HTTPException(404, "No such recording")
    return FileResponse(path)


@app.get("/recordings/{name}.mp4")
def recording(name: str):
    return kept_file(REC, name, ".mp4")


making_timelapse, making_reel = asyncio.Lock(), asyncio.Lock()  # two phones asking at once must not write the same file


@app.get("/timelapse/{start}-{end}.mp4")
async def timelapse(start: int, end: int):
    """One picture every 10 seconds, 24 a second: 12 hours become 3 minutes. Made from the small copies: the full recordings take several times longer."""
    if not 0 < end - start <= 2 * 86400:
        raise HTTPException(400, "A time-lapse covers up to two days")
    out = CLIPS / f"timelapse-{start}-{end}.mp4"
    async with making_timelapse:
        if out.exists():
            return FileResponse(out)
        files = [p for p in sorted(LIGHT.glob("*.mp4")) if not p.name.endswith(".partial.mp4") and start <= recorded_at(p) < end]
        if len(files) < 5:
            raise HTTPException(404, "Not enough recordings for a time-lapse of this period yet")
        # written under a temporary name, and only kept for reuse once the period is over
        target = CLIPS / f"timelapse-{start}-{end}.partial.mp4"
        playlist = CLIPS / f"timelapse-{start}-{end}.txt"
        playlist.write_text("".join(f"file '{p}'\n" for p in files))
        proc = await asyncio.create_subprocess_exec(
            "ffmpeg", "-y", "-loglevel", "error", "-skip_frame", "nokey", "-f", "concat", "-safe", "0", "-i", str(playlist), "-an",
            "-vf", "select=not(mod(n\\,5)),setpts=N/24/TB",  # the small copies have a key frame every 2 seconds
            "-r", "24", "-c:v", "h264_videotoolbox", "-b:v", "4M", "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(target),
        )
        code = await proc.wait()
        playlist.unlink(missing_ok=True)
        if code:
            target.unlink(missing_ok=True)
            raise HTTPException(500, "Could not make the time-lapse")
        return FileResponse(target.rename(out) if time.time() > end + 60 else target)


@app.get("/reel/{start}-{end}.mp4")
async def highlight_reel(start: int, end: int):
    async with making_reel:
        return await make_reel(start, end)


async def make_reel(start: int, end: int) -> FileResponse:
    """The period's time-lapse followed by 6 seconds of each of its main moments, without sound."""
    out = CLIPS / f"reel-{start}-{end}.mp4"
    if out.exists():
        return FileResponse(out)
    lapse = (await timelapse(start, end)).path
    marks = db.execute("select ts, kind from events where ts >= ? and ts < ? and kind in ('cry', 'awake', 'asleep', 'sound', 'person', 'motion')", (start, end)).fetchall()
    order = ["cry", "awake", "asleep", "sound", "person", "motion"]
    marks = sorted(sorted(marks, key=lambda m: order.index(m[1]))[:12])  # the twelve that matter most, in order of time
    files = [p for p in sorted(REC.glob("*.mp4"))[:-1] if start - 120 <= recorded_at(p) < end and recording_info(p)[1]]
    inputs = ["-i", str(lapse)]
    for ts, _ in marks:
        path = next((p for p in reversed(files) if recorded_at(p) <= ts), None)
        if path and ts - recorded_at(path) < recording_info(path)[1] - 1:
            inputs += ["-ss", str(max(0, ts - recorded_at(path) - 2)), "-t", "6", "-i", str(path)]
    count = inputs.count("-i")
    # the time-lapse part runs 6 times faster here: it only introduces the moments
    shapes = "".join(f"[{i}:v]{'' if i else 'setpts=PTS/6,'}scale=1280:720,fps=24,setsar=1,format=yuv420p[v{i}];" for i in range(count))
    target = CLIPS / f"reel-{start}-{end}.partial.mp4"
    proc = await asyncio.create_subprocess_exec(
        "ffmpeg", "-y", "-loglevel", "error", *inputs, "-filter_complex", shapes + "".join(f"[v{i}]" for i in range(count)) + f"concat=n={count}:v=1[out]",
        "-map", "[out]", "-c:v", "h264_videotoolbox", "-b:v", "4M", "-movflags", "+faststart", str(target),
    )
    if await proc.wait():
        target.unlink(missing_ok=True)
        raise HTTPException(500, "Could not make the highlight reel")
    return FileResponse(target.rename(out) if time.time() > end + 60 else target)


@app.get("/sleep/{day}")
async def sleep_night(day: str):
    if not re.fullmatch(r"\d{8}", day):
        raise HTTPException(404, "No such day")
    return night_report(day)


@app.get("/sleep")
async def sleep_trend():
    """The last 30 nights that have readings, oldest first, without their blocks."""
    nights = [night_report((datetime.now() - timedelta(days=n)).strftime("%Y%m%d")) for n in range(30, -1, -1)]
    return [{k: v for k, v in night.items() if k != "blocks"} for night in nights if night["asleep"]]


@app.get("/faces")
async def faces():
    return [{"id": i, "ts": ts, "name": name} for i, ts, name in db.execute("select id, ts, name from faces order by name is not null, name, ts desc")]


@app.get("/faces/{face_id}.jpg")
async def face_picture(face_id: int):
    path = FACES / f"{face_id}.jpg"
    if not path.exists():
        raise HTTPException(404, "No such face")
    return FileResponse(path)


@app.put("/faces/{face_id}")
async def name_face(face_id: int, change: dict):
    name = change.get("name")
    if not isinstance(name, str) or not 0 < len(name.strip()) <= 40:
        raise HTTPException(400, "Give a name of up to 40 letters")
    db.execute("update faces set name = ? where id = ?", (name.strip(), face_id))
    db.commit()
    return {"ok": True}


@app.delete("/faces/{face_id}")
async def forget_face(face_id: int):
    (FACES / f"{face_id}.jpg").unlink(missing_ok=True)
    db.execute("delete from faces where id = ?", (face_id,))
    db.commit()
    return {"ok": True}


@app.get("/settings")
async def get_settings():
    return settings()


@app.put("/settings")
async def put_settings(changes: dict):
    for key, value in changes.items():
        if key not in DEFAULT_SETTINGS or type(value) not in (bool, int, float) or isinstance(value, bool) != isinstance(DEFAULT_SETTINGS[key], bool):
            raise HTTPException(400, f"Unknown or invalid setting: {key}")
    before = settings()
    for key, value in changes.items():
        db.execute("insert or replace into settings(key, value) values (?, ?)", (key, json.dumps(value)))
    db.commit()
    after = settings()
    if before["listening_on"] != after["listening_on"] and CFG.get("CAM_HOST") and not privacy():
        try:
            await camera_do(match_microphone)
        except HTTPException:  # never show the microphone as off while it is on
            db.execute("insert or replace into settings(key, value) values ('listening_on', ?)", (json.dumps(before["listening_on"]),))
            db.commit()
            raise
    if (before["listening_on"], before["recording_on"]) != (after["listening_on"], after["recording_on"]):
        restart_helper("recorder")
    if before["listening_on"] and not after["listening_on"]:
        await run("/usr/bin/pkill", "-f", str(ROOT / "bin/cry-listener"))  # ends the whole pipe, which the shell alone would not
        audio.update(cry=0.0, db=-100.0)
    return after


@app.post("/devices")
async def register_device(device: dict, request: Request):
    token = device.get("token")
    if not isinstance(token, str) or not token:
        raise HTTPException(400, "token is required")
    address = request.headers.get("x-forwarded-for", "").split(",")[0].strip() or None  # the phone's Tailscale address, set by Tailscale Serve
    # one row per phone: Apple changes the token now and then
    db.execute("delete from devices where token = ? or tailscale_ip = ?", (token, address))
    db.execute(
        "insert into devices(token, sandbox, tailscale_ip, auto_privacy) values (?, ?, ?, ?)",
        (token, int(bool(device.get("sandbox"))), address, int(bool(device.get("auto_privacy")))),
    )
    db.commit()
    return {"ok": True}


@app.post("/test-alert")
async def test_alert():
    await record("test", "If you can read this on your phone, alerts work.")
    return {"ok": True}


async def camera_do(action):
    """Run a camera command, turning the library's errors into readable HTTP errors."""
    if cam is None:
        raise HTTPException(503, "Camera control is not connected")
    try:
        return await action(cam)
    except Exception as e:
        raise HTTPException(400, str(e))


@app.get("/camera")
async def camera_info():
    return {
        "connected": cam is not None,
        "presets": list(cam.ptz_presets(0)) if cam and not privacy() else [],
        "night_vision": cam.ir_enabled(0) if cam and not privacy() else None,
        "privacy": privacy(),
    }


def refuse_in_privacy():
    if privacy():
        raise HTTPException(409, "The camera is in privacy mode. Switch that off first.")


@app.post("/ptz/preset/{name}")
async def ptz_preset(name: str):
    refuse_in_privacy()
    await camera_do(lambda c: c.baichuan.set_ptz_command(0, "ToPos", id=c.ptz_presets(0)[name]))
    return {"ok": True}


async def edit_preset(preset_id: int, name: str, command: str):
    """reolink_aio can only move to a position; saving and deleting use the same message with another command."""
    body = f"""<?xml version="1.0" encoding="UTF-8" ?>
<body>
<PtzPreset version="1.1">
<channelId>0</channelId>
<presetList>
<preset>
<id>{preset_id}</id>
<name>{html.escape(name)}</name>
<command>{command}</command>
</preset>
</presetList>
</PtzPreset>
</body>"""

    async def change(c):
        for _ in range(4):  # for some seconds after a move the camera says OK but does nothing
            await c.baichuan.send(cmd_id=19, channel=0, body=body)
            await c.baichuan.get_ptz_preset(0)
            if (name in c.ptz_presets(0)) == (command == "setPos"):
                return
            await asyncio.sleep(2)
        raise ValueError("The camera did not accept this. Try again in a few seconds, or with a shorter name.")

    await camera_do(change)


@app.put("/ptz/preset")
async def save_preset(position: dict):
    """Saves where the camera looks now. A name that exists already is moved to here."""
    refuse_in_privacy()
    name = position.get("name")
    if not isinstance(name, str) or not 0 < len(name := name.strip()) <= 20 or "/" in name or not name.isprintable():
        raise HTTPException(400, "Give a name of up to 20 letters, without /")
    known = cam.ptz_presets(0) if cam else {}
    preset_id = known.get(name, next((i for i in range(64) if i not in known.values()), None))
    if preset_id is None:
        raise HTTPException(400, "The camera holds 64 positions. Delete one first.")
    if name in known:
        await edit_preset(preset_id, name, "delPos")
    await edit_preset(preset_id, name, "setPos")
    return {"ok": True}


@app.delete("/ptz/preset/{name}")
async def delete_preset(name: str):
    refuse_in_privacy()
    if not cam or name not in cam.ptz_presets(0):
        raise HTTPException(404, "No such position")
    await edit_preset(cam.ptz_presets(0)[name], name, "delPos")
    return {"ok": True}


@app.post("/ptz/{command}")
async def ptz(command: str):
    """The camera keeps moving until it gets Stop."""
    refuse_in_privacy()
    if command not in ("Left", "Right", "Up", "Down", "Stop"):
        raise HTTPException(400, "Unknown direction")
    # Over the camera's own port: HTTPS takes 7-10 s per command on the E1 Pro, so Stop would come far too late.
    await camera_do(lambda c: c.baichuan.set_ptz_command(0, command))
    return {"ok": True}


@app.post("/privacy/{on}")
async def privacy_mode(on: bool):
    """true = the camera turns its lens away and sends no picture or sound"""
    await set_privacy(on)
    return {"ok": True}


@app.post("/night-vision/{on}")
async def night_vision(on: bool):
    """true = automatic infrared, false = off"""
    await camera_do(lambda c: c.set_ir_lights(0, on))
    return {"ok": True}
