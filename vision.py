"""Local picture analysis with OpenCV: faces, movement in the crib, and an experimental breathing rhythm."""
from pathlib import Path

import cv2
import numpy as np

MODELS = Path(__file__).parent / "models"
SAME_PERSON = 0.363  # cosine similarity threshold published with the SFace model


class Faces:
    def __init__(self):
        self.detector = cv2.FaceDetectorYN.create(str(MODELS / "face_detection_yunet_2023mar.onnx"), "", (320, 320), 0.8)
        self.recognizer = cv2.FaceRecognizerSF.create(str(MODELS / "face_recognition_sface_2021dec.onnx"), "")

    def find(self, jpeg: bytes) -> list[tuple[np.ndarray, bytes]]:
        """(face vector, cropped picture) for every face big enough to recognise."""
        image = cv2.imdecode(np.frombuffer(jpeg, np.uint8), cv2.IMREAD_COLOR)
        scale = 1440 / image.shape[1]
        image = cv2.resize(image, (1440, round(image.shape[0] * scale)))
        self.detector.setInputSize((image.shape[1], image.shape[0]))
        _, found = self.detector.detect(image)
        faces = []
        for face in found if found is not None else []:
            x, y, w, h = (int(v) for v in face[:4])
            if w < 50:
                continue
            vector = self.recognizer.feature(self.recognizer.alignCrop(image, face))[0]
            pad = w // 3
            crop = image[max(0, y - pad) : y + h + pad, max(0, x - pad) : x + w + pad]
            faces.append((vector / np.linalg.norm(vector), cv2.imencode(".jpg", crop)[1].tobytes()))
        return faces


def best_match(vector: np.ndarray, known: list[tuple[str, bytes]]) -> str | None:
    """known: (name, stored vector). The closest one, if close enough."""
    scored = [(float(vector @ np.frombuffer(v, np.float32)), name) for name, v in known]
    return max(scored)[1] if scored and max(scored)[0] >= SAME_PERSON else None


def cut(frame: np.ndarray, area: tuple[float, float, float, float]) -> np.ndarray:
    """area: x, y, width, height as shares of the picture."""
    h, w = frame.shape[:2]
    x, y, aw, ah = area
    return frame[int(y * h) : max(int((y + ah) * h), int(y * h) + 16), int(x * w) : max(int((x + aw) * w), int(x * w) + 16)]


def frames(path: Path, per_second: float, seconds: float = 60, skip: float = 0):
    video = cv2.VideoCapture(str(path))
    fps = video.get(cv2.CAP_PROP_FPS) or 20
    step, index = max(1, round(fps / per_second)), 0
    while index < (skip + seconds) * fps and video.grab():
        if index >= skip * fps and index % step == 0:
            yield video.retrieve()[1]
        index += 1
    video.release()


def motion(path: Path, area) -> float:
    """Average share of the crib area that changes between frames half a second apart."""
    previous, shares = None, []
    for frame in frames(path, 2):
        gray = cv2.GaussianBlur(cv2.resize(cv2.cvtColor(cut(frame, area), cv2.COLOR_BGR2GRAY), (320, 180)), (5, 5), 0)
        if previous is not None:
            shares.append(float((cv2.absdiff(gray, previous) > 12).mean()))
        previous = gray
    return sum(shares) / len(shares) if shares else 0.0


def crib_picture(path: Path, area) -> bytes | None:
    for frame in frames(path, 1, seconds=1, skip=20):
        crop = cut(frame, area)
        scale = min(1, 1024 / crop.shape[1])
        return cv2.imencode(".jpg", cv2.resize(crop, None, fx=scale, fy=scale))[1].tobytes()


def breathing(path: Path, area) -> int | None:
    """Breaths per minute if a clear 20-70/min rhythm shows in a still picture, else None. Experimental: never use it to raise or silence an alert."""
    rate = 10
    rows = [cv2.resize(cv2.cvtColor(cut(f, area), cv2.COLOR_BGR2GRAY), (480, 270), interpolation=cv2.INTER_AREA).astype(np.float32) for f in frames(path, rate, 40)]
    if len(rows) < 300:
        return None
    clip = np.stack(rows)
    # brightness of 15x15 px blocks over time; breathing nudges edges back and forth inside some of them
    small = clip.reshape(len(clip), 18, 15, 32, 15).mean(axis=(2, 4)).reshape(len(clip), -1)
    small = (small - small.mean(0)) * np.hanning(len(small))[:, None]
    power = np.abs(np.fft.rfft(small, n=2048, axis=0)) ** 2
    per_minute = np.fft.rfftfreq(2048, 1 / rate) * 60
    band = (per_minute >= 20) & (per_minute <= 70)
    peaks = power[band].max(0) / (np.median(power[band], 0) + 1e-6)
    best = np.argsort(peaks)[-12:]  # the blocks with the clearest rhythm must agree on the rate
    rates = per_minute[band][power[band][:, best].argmax(0)]
    middle = float(np.median(rates))
    return round(middle) if (np.abs(rates - middle) <= 3).sum() >= 9 and np.median(peaks[best]) > 40 else None
