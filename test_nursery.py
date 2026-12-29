import pytest

import offline_camera
import sleep
from nursery import Episodes, Sustained, is_quiet, pieces, recording_info, segments_for


def test_sustained_needs_time_and_majority():
    rule = Sustained()
    # one loud reading is not crying
    assert not rule.update(0, 0.9, 0.4, 10)
    # ten seconds of mostly-loud readings is
    fired = [rule.update(t * 0.75, 0.2 if t % 4 == 0 else 0.7, 0.4, 10) for t in range(1, 20)]
    assert fired[-1] and not fired[0]
    # and it stops once quiet readings take over the window
    quiet = [rule.update(15 + t * 0.75, 0.0, 0.4, 10) for t in range(20)]
    assert not quiet[-1]


def test_episodes_one_event_until_quiet_gap():
    e = Episodes(gap=120)
    assert e.starts("cry", 0)
    assert not e.starts("cry", 60)
    assert not e.starts("cry", 170)  # still the same episode: only 110 s since the last trigger
    assert e.starts("cry", 300)
    assert e.starts("motion", 300)  # kinds are independent


def test_segments_for():
    starts = [0, 60, 120, 180]
    assert segments_for(starts, 70, 110) == [1]
    assert segments_for(starts, 50, 130) == [0, 1, 2]
    assert segments_for(starts, 200, 240) == [3]  # the last recording is still being written
    assert segments_for(starts, -50, -10) == []


def test_recording_info(tmp_path):
    def box(kind, body):
        return (len(body) + 8).to_bytes(4) + kind + body

    def fragment(ticks):
        def track(number, start):
            return box(b"traf", box(b"tfhd", (8).to_bytes(4) + number.to_bytes(4) + (50).to_bytes(4)) + box(b"tfdt", b"\1\0\0\0" + start.to_bytes(8)) + box(b"trun", bytes(4) + (40).to_bytes(4)))  # 40 frames of 50 ticks

        return box(b"moof", track(2, ticks * 16) + track(1, ticks)) + box(b"mdat", b"x" * 50)  # sound listed first

    header = box(b"ftyp", b"isom") + box(b"moov", box(b"mdhd", b"\0" * 12 + (1000).to_bytes(4) + b"\0" * 8))
    good, empty = tmp_path / "good.mp4", tmp_path / "empty.mp4"
    good.write_bytes(header + fragment(0) + fragment(2000) + fragment(4000))
    empty.write_bytes(header)
    info = recording_info(good)
    assert info[:2] == (len(header), 6.0)
    assert recording_info(empty) == (len(header), 0, [])
    # the pieces cover every second and every byte once
    size = good.stat().st_size
    cut = pieces(info, size, length=4)
    assert [c[0] for c in cut] == [4.0, 2.0]
    assert cut[0][2] == len(header) and cut[0][1] + cut[0][2] == cut[1][2] and cut[1][1] + cut[1][2] == size


def test_quiet_hours():
    assert is_quiet(23 * 60, 1320, 420) and is_quiet(60, 1320, 420) and not is_quiet(12 * 60, 1320, 420)
    assert is_quiet(800, 780, 840) and not is_quiet(840, 780, 840)


def test_sleep_report():
    plan = [("out", 10), ("awake", 12), ("asleep", 120), ("awake", 9), ("asleep", 200), ("out", 5)]
    states = [state for state, minutes in plan for _ in range(minutes)]
    states[60] = "awake"  # one odd reading must not count as a wake-up
    night = [(i * 60.0, state, 5 <= i < 8 or 143 <= i < 148) for i, state in enumerate(states)]
    r = sleep.report(night)
    assert (r["asleep"], r["longest"], r["wakes"], r["to_fall_asleep"], r["visits"]) == (320, 200, 1, 12, 2)
    assert r["score"] == round(60 * 320 / 600 + 20 + 15)
    assert sleep.report([])["score"] is None


def test_offline_network():
    link = {"activeLink": "WiFi", "type": "DHCP"}
    off = offline_camera.new_network(link, "192.168.1.6", "192.168.1.253")
    assert off["type"] == "Static" and off["static"]["ip"] == "192.168.1.6"  # the camera keeps its address
    assert off["static"]["gateway"] == off["dns"]["dns1"] == "192.168.1.253"
    assert offline_camera.new_network(link, "192.168.1.6", None)["type"] == "DHCP"
    for wrong in ("192.168.2.253", "192.168.1.6"):
        with pytest.raises(SystemExit):
            offline_camera.new_network(link, "192.168.1.6", wrong)
