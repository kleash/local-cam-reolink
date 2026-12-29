"""Looks at crib pictures with a local vision model (nothing leaves this Mac). Reads one picture path per line, answers one JSON line each."""
import json
import re
import sys

from mlx_vlm import generate, load
from mlx_vlm.prompt_utils import apply_chat_template

MODEL = "mlx-community/Qwen3-VL-8B-Instruct-4bit"
QUESTION = """This is a baby monitor picture, possibly in black and white infrared. Look carefully and answer only with JSON:
{"baby_in_bed": true or false, "baby_eyes": "open", "closed" or "unclear", "adult": true or false}
"baby_in_bed": a real baby (not a doll, toy or blanket) is in a crib, cot, bassinet or bed.
"adult": an adult person or part of one is visible."""

model, processor = load(MODEL)
prompt = apply_chat_template(processor, model.config, QUESTION, num_images=1)
print(json.dumps({"ready": True}), flush=True)
for line in sys.stdin:
    try:
        answer = generate(model, processor, prompt, image=[line.strip()], max_tokens=60, temperature=0.0, verbose=False)
        found = json.loads(re.search(r"\{.*\}", getattr(answer, "text", answer), re.S)[0])
        reply = {"baby": found["baby_in_bed"] is True, "eyes_open": found["baby_eyes"] == "open", "adult": found["adult"] is True}
    except Exception as e:
        reply = {"error": repr(e)[:200]}
    print(json.dumps(reply), flush=True)
