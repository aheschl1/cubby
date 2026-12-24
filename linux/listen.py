#!/usr/bin/python3 -I
"""Listens until the person stops speaking and says what it heard, as JSON lines.

    listen.py [--models DIR]                 the default microphone
    listen.py [--models DIR] --file x.wav    the same, fed with a file at the speed of speech

    {"event": "ready"}                       the microphone is open: speak
    {"event": "level", "value": 0.4}         how loud, 0 to 1, five times a second
    {"event": "partial", "text": "..."}      so far; may still change
    {"event": "text", "text": "..."}         all of it, then it ends. Empty: nothing was said
    {"event": "error", "text": "..."}        for the person to read, then it ends with 1

SIGUSR1 closes the microphone and transcribes what there is. SIGTERM ends it at
once. The sound is only ever in memory, and nothing leaves the computer.
"""
import signal
ended = []
signal.signal(signal.SIGUSR1, lambda *_: ended.append(True))    # first: unhandled, it would kill this

import argparse, fcntl, json, os, subprocess, sys, threading, time

RATE, CHUNK = 16000, 512      # the detector takes 32 ms at a time
NOTICE = 0.25                 # after this much quiet it transcribes, in case that was all
LONGEST = 60                  # seconds
MODEL = ("encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx", "tokens.txt", "silero_vad_v5.onnx")

# Stands in for the microphone: 16 bit wav, any rate, then quiet.
FEED = """
import sys, time, wave
import numpy as np
w = wave.open(sys.argv[1])
if w.getsampwidth() != 2: sys.exit(1)
x = np.frombuffer(w.readframes(w.getnframes()), np.int16).reshape(-1, w.getnchannels()).mean(1)
n = int(len(x) * 16000 / w.getframerate())
data = np.interp(np.linspace(0, len(x) - 1, n), np.arange(len(x)), x).astype(np.int16).tobytes() + bytes(32000 * 70)
start = time.monotonic()
for i in range(0, len(data) - 1023, 1024):
    time.sleep(max(0, start + (i + 1024) / 32000 - time.monotonic()))
    sys.stdout.buffer.write(data[i:i + 1024]); sys.stdout.buffer.flush()
"""

def tell(event, **more):
    print(json.dumps({"event": event, **more}, ensure_ascii=False), flush=True)

def fail(text):
    tell("error", text=text)
    # Not sys.exit: a model that is still loading would hold it up.
    os._exit(1)

def main():
    p = argparse.ArgumentParser()
    p.add_argument("--models", default=os.path.expanduser("~/.local/lib/skyfall/voice"))
    p.add_argument("--file")
    p.add_argument("--pause", type=float, default=0.7, help="this much quiet ends it, in seconds")
    p.add_argument("--patience", type=float, default=6, help="ends when nothing was said for this long, in seconds")
    p.add_argument("--threads", type=int, default=max(1, min(4, (os.cpu_count() or 2) // 2)))
    a = p.parse_args()
    if not all(os.path.isfile(f"{a.models}/{name}") for name in MODEL):
        fail("The speech model is not installed. Run install.sh again.")
    if a.file and not os.path.isfile(a.file): fail(f"There is no file {a.file}.")

    # The microphone comes first. What is said while the rest loads waits in the pipe.
    # --raw: without it PipeWire 1.6 puts a header before the sound.
    source = [sys.executable, "-I", "-c", FEED, a.file] if a.file else [
        "/usr/bin/pw-record", "--raw", "--rate", str(RATE), "--channels", "1", "--format", "s16", "--latency", "30ms", "-"]
    try:
        # It goes when this goes, however that happens.
        mic = subprocess.Popen(["/usr/bin/setpriv", "--pdeathsig", "KILL"] + source,
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        fcntl.fcntl(mic.stdout, fcntl.F_SETPIPE_SZ, 1 << 20)    # half a minute
    except OSError: fail("The microphone can't be opened: pw-record is missing.")
    late = threading.Timer(4, fail, ["The microphone gives no sound. Is one connected, and chosen in Settings > Sound?"])
    late.daemon = True; late.start()

    # Where install.sh unpacks it, since -I leaves out everything of the person's own.
    sys.path.insert(0, f"{a.models}/python")
    try:
        import numpy as np, sherpa_onnx
    except ImportError as e: fail(f"Speech recognition is not installed properly ({e}). Run install.sh again.")
    box = {}
    def load():
        try:
            box["model"] = sherpa_onnx.OfflineRecognizer.from_transducer(
                **{n: f"{a.models}/{n}.int8.onnx" for n in ("encoder", "decoder", "joiner")}, tokens=f"{a.models}/tokens.txt",
                num_threads=a.threads, model_type="nemo_transducer")
        except Exception as e: box["error"] = e
    loading = threading.Thread(target=load, daemon=True); loading.start()
    c = sherpa_onnx.VadModelConfig()
    c.silero_vad.model = f"{a.models}/silero_vad_v5.onnx"
    c.silero_vad.threshold, c.silero_vad.min_silence_duration, c.silero_vad.min_speech_duration = 0.5, NOTICE, 0.1
    c.sample_rate, c.num_threads = RATE, 1
    detector = sherpa_onnx.VoiceActivityDetector(c, buffer_size_in_seconds=LONGEST + 5)

    def transcribe():
        loading.join()
        if "model" not in box: fail("The speech model can't be loaded. Its files may be damaged: run install.sh again.")
        began, s = time.monotonic(), box["model"].create_stream()
        # A word's first sound is noticed a little late.
        s.accept_waveform(RATE, np.concatenate(heard)[max(0, int((spoke - 0.6) * RATE)):])
        box["model"].decode_stream(s)
        box["took"] = time.monotonic() - began
        return s.result.text.strip()

    heard, spoke, last, text, shown, loud, now = [], None, 0, None, 0, 0, 0
    while not ended:
        data = mic.stdout.read(CHUNK * 2)
        if len(data) < CHUNK * 2:
            if ended: break
            if a.file: fail(f"{a.file} can't be read. It has to be a 16 bit wav file.")
            fail("The recording broke off. Was the microphone unplugged?" if heard else
                 "The microphone can't be opened. Is one connected, and chosen in Settings > Sound?")
        if not heard: late.cancel(); tell("ready")
        x = np.frombuffer(data, np.int16).astype(np.float32) / 32768
        heard.append(x); detector.accept_waveform(x)
        now = len(heard) * CHUNK / RATE
        loud = max(loud, float(np.sqrt(np.mean(x * x))))
        if len(heard) % 6 == 0:
            # From -55 dB, a quiet room, to -15, close and loud.
            tell("level", value=round(min(1, max(0, (20 * np.log10(loud + 1e-9) + 55) / 40)), 2)); loud = 0
        if detector.is_speech_detected():
            if spoke is None: spoke = now
            last, text = now, None
            # Only where that is quick: it must not fall behind.
            if now - max(shown, spoke) >= 0.7 and not loading.is_alive() and box.get("took", 0) < 0.35:
                shown, so_far = now, transcribe()
                if so_far: tell("partial", text=so_far)
        elif spoke is not None:
            if text is None: text = transcribe()
            if now - last >= a.pause - NOTICE: break
        elif now >= a.patience: break
        if now >= LONGEST: break

    mic.terminate()
    if ended:
        # What was said before the key press may still be in the pipe.
        rest = mic.stdout.read()
        rest = np.frombuffer(rest[:len(rest) // 2 * 2], np.int16).astype(np.float32) / 32768
        if len(rest): heard.append(rest)
        # The person says that was a request, so the detector has no say.
        if heard: spoke, text = spoke or 0, None
    mic.wait()
    if spoke is not None and text is None: text = transcribe()
    tell("text", text=text or "")
    sys.stdout.flush(); os._exit(0)

try: main()
except BrokenPipeError: os._exit(1)      # nobody is listening to this any more
