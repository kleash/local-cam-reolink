"""Turns one reading per recorded minute into sleep blocks, a nightly report and a score. Pure functions, no I/O."""
from collections import Counter

MOVING = 0.02  # share of the crib picture that changes between half-second frames. shortcut: a guess until there are real nights, tune it then


def classify(baby: bool, eyes_open: bool, motion: float, crying: bool) -> str:
    if not baby:
        return "out"
    return "awake" if crying or eyes_open or motion >= MOVING else "asleep"


def smooth(states: list[str]) -> list[str]:
    """Each minute takes the majority of the five around it, so one odd reading does not end a sleep."""
    result = []
    for i, state in enumerate(states):
        winner, votes = Counter(states[max(0, i - 2) : i + 3]).most_common(1)[0]
        result.append(winner if votes >= 3 else state)
    return result


def blocks(minutes: list[tuple[float, str]]) -> list[dict]:
    """[(time, state)] in order -> [{state, start, end}]. More than 3 minutes without a reading ends a block."""
    result = []
    for (ts, _), state in zip(minutes, smooth([state for _, state in minutes])):
        last = result[-1] if result else None
        if last and last["state"] == state and ts - last["end"] <= 180:
            last["end"] = ts + 60
        else:
            if last and ts - last["end"] <= 180:
                last["end"] = ts
            result.append({"state": state, "start": ts, "end": ts + 60})
    return result


def report(minutes: list[tuple[float, str, bool]]) -> dict:
    """minutes: (time, state, adult in view). Times in the result are minutes unless named start/end."""
    parts = blocks([(ts, state) for ts, state, _ in minutes])
    sleeps = []
    for part in parts:
        if part["state"] == "asleep" and part["end"] - part["start"] >= 300:
            if sleeps and part["start"] - sleeps[-1][1] < 180:
                sleeps[-1][1] = part["end"]
            else:
                sleeps.append([part["start"], part["end"]])
    visits = sum(adult and (i == 0 or not any(a for _, _, a in minutes[max(0, i - 3) : i])) for i, (_, _, adult) in enumerate(minutes))
    result = {"blocks": parts, "visits": visits, "asleep": 0, "longest": 0, "wakes": 0, "to_fall_asleep": 0, "score": None}
    if not sleeps:
        return result
    in_crib = next((p["start"] for p in reversed(parts) if p["start"] <= sleeps[0][0] and p["state"] == "out"), None)
    settling = [p for p in parts if p["state"] == "awake" and p["end"] <= sleeps[0][0] + 60 and (in_crib is None or p["start"] >= in_crib)]
    asleep = round(sum(end - start for start, end in sleeps) / 60)
    latency = round((sleeps[0][0] - settling[0]["start"]) / 60) if settling else 0
    return result | {
        "asleep": asleep,
        "longest": round(max(end - start for start, end in sleeps) / 60),
        "wakes": len(sleeps) - 1,
        "to_fall_asleep": latency,
        "score": score(asleep, len(sleeps) - 1, latency),
    }


def score(asleep: int, wakes: int, to_fall_asleep: int) -> int:
    """0-100: up to 60 for ten hours asleep, 25 for no wake-ups (5 off each), 15 for falling asleep within 15 minutes."""
    return round(60 * min(1, asleep / 600) + max(0, 25 - 5 * wakes) + max(0, 15 - max(0, to_fall_asleep - 15) / 2))
