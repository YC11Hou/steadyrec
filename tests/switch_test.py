#!/usr/bin/env python3
"""End-to-end continuity test: switch microphones and speakers during a recording, then look for silence in every 20 ms.

Virtual loopback devices stand in for real microphones: a tone played into one comes back out of its input, as if you were
talking into it. Each microphone has its own tone and the "other side" plays 1500 Hz as system audio. All tones are multiples
of 50 Hz, so one never leaks into the measurement of another in a 20 ms frame. Nothing is played on real speakers, and the
default devices are restored at the end. Do not run it during a call: the default input and output change for about a minute.

Usage: switch_test.py [--baseline]    --baseline records the same scenario with macOS `screencapture -v -g`
Needs numpy and three loopback devices (brew install blackhole-2ch blackhole-16ch blackhole-64ch). Other devices:
STEADYREC_TEST_DEVICES="mic A,mic B,mic C"; results go to STEADYREC_TEST_DIR (/tmp/steadyrec-test).
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
CTL = ROOT / "build/audioctl"
CLI = str(ROOT / "bin/steadyrec")
OUT = Path(os.environ.get("STEADYREC_TEST_DIR", "/tmp/steadyrec-test"))
DEVICES = os.environ.get("STEADYREC_TEST_DEVICES", "BlackHole 2ch,BlackHole 16ch,BlackHole 64ch").split(",")
A, B, C = zip(DEVICES[:3], (400, 650, 900))
OUT1, OUT2 = "SteadyRec test output 1", "SteadyRec test output 2"      # temporary, silent, on top of mic A's device
REMOTE, SR, FRAME, PHASE = 1500, 48000, 960, 6.0
PRESENT, REMOTE_PRESENT = -45, -75          # dBFS; macOS itself may turn the default output down, so its level is reported too
RAPID, LOAD = "Switch every 0.8 s", "All CPU cores busy"


def ctl(*a):
    return subprocess.run([str(CTL), *map(str, a)], capture_output=True, text=True).stdout.strip()


def switch(kind, device):
    """Change a default device and make sure macOS really did it, or the phase would prove nothing."""
    got = ctl("set-default", kind, device)
    if got != "ok":
        raise RuntimeError(f"default {kind} {device}: {got}")


def lid_closed():
    text = subprocess.run(["ioreg", "-r", "-k", "AppleClamshellState", "-d", "4"], capture_output=True, text=True).stdout
    return '"AppleClamshellState" = Yes' in text


def phases():
    """(name, default input, microphone an app holds open or None, default output, tone expected or None)"""
    got = [("Start on mic A", A, None, OUT1, A[1]), ("Switch to mic B", B, None, OUT1, B[1]), ("Switch back to mic A", A, None, OUT1, A[1])]
    built_in = re.search(r"\t(MacBook[^\t]*Microphone)\t", ctl("list"))
    if built_in and lid_closed():
        got.append(("Built-in mic selected, lid closed", (built_in[1], 0), None, OUT1, None))
    return got + [("An app uses mic C, default stays A", A, C, OUT1, C[1]), ("Switch the output device", B, None, OUT2, B[1]),
                  (LOAD, A, None, OUT1, A[1]), (RAPID, B, None, OUT1, None)]


def tone_level(x, hz):
    """dBFS of one tone in each 20 ms frame."""
    k = len(x) // FRAME
    wave = np.exp(-2j * np.pi * hz * np.arange(FRAME) / SR)
    return 20 * np.log10(np.abs((x[: k * FRAME].reshape(k, FRAME) * wave).sum(-1)) * 2 / FRAME + 1e-12)


def decode(path, stream):
    p = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-map", f"0:a:{stream}", "-ac", "1", "-ar", str(SR), "-f", "f32le", "-"], capture_output=True)
    return np.frombuffer(p.stdout, dtype=np.float32)


def audio_streams(path):
    p = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries", "stream=index", "-of", "csv=p=0", str(path)], capture_output=True, text=True)
    return len(p.stdout.split())


def cpu_of(names):
    text = subprocess.run(["ps", "-axo", "%cpu=,comm="], capture_output=True, text=True).stdout
    return sum(float(line.split(None, 1)[0]) for line in text.splitlines() if line.rsplit("/", 1)[-1].split()[-1] in names)


def scenario(plan, t0, watched):
    marks, cpu, pin, load = [], [], None, []
    try:
        for name, mic, pinned, output, want in plan:
            marks.append((time.time() - t0, name, want))
            switch("output", output)
            switch("input", mic[0])
            if pinned:
                pin = subprocess.Popen([str(CTL), "hold", pinned[0], str(PHASE)])
            if name == LOAD:
                load = [subprocess.Popen(["yes"], stdout=subprocess.DEVNULL) for _ in range(os.cpu_count())]
            end, k = time.time() + PHASE, 0
            while time.time() < end:
                if name == RAPID:
                    switch("input", (A if k % 2 else B)[0])
                    k += 1
                time.sleep(0.6)
                cpu.append(cpu_of(watched))
            while load:
                load.pop().kill()
        marks.append((time.time() - t0, "end", None))
    finally:
        for p in [*load, *([pin] if pin else [])]:
            p.kill()
    return marks, cpu


def run(baseline):
    OUT.mkdir(parents=True, exist_ok=True)
    CTL.parent.mkdir(exist_ok=True)
    if not CTL.exists():
        subprocess.run(["swiftc", "-O", "-suppress-warnings", "-o", str(CTL), str(ROOT / "tests/audioctl.swift")], check=True)
    absent = [d for d in dict.fromkeys(DEVICES) if f"\t{d}\t" not in ctl("list")]
    if absent:
        sys.exit("missing audio devices: " + ", ".join(absent))
    before = dict(line.split("=", 1) for line in ctl("get-default").splitlines())
    env = {**os.environ, "STEADYREC_OUTPUT_DIR": str(OUT), "STEADYREC_RUN_DIR": tempfile.mkdtemp(prefix="steadyrec-run-"), "STEADYREC_CONFIG": "/nonexistent",
           "STEADYREC_FAKE_TRANSPORT": f"{A[0]}=bluetooth,{B[0]}=usb,{C[0]}=usb"}
    plan = phases()
    length = len(plan) * (PHASE + 1)
    remote = OUT / "remote-1500hz.wav"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"sine={REMOTE}:r={SR}:d={length + 30}", "-af", "volume=2dB", "-ac", "2", str(remote)], check=True)
    players = []
    try:
        players = [subprocess.Popen([str(CTL), "multi-output", out, A[0], str(length + 25)]) for out in (OUT1, OUT2)]
        time.sleep(1.5)
        switch("output", OUT1)
        switch("input", A[0])
        players += [subprocess.Popen([str(CTL), "tone", d, str(hz), str(length + 25), "-20"]) for d, hz in (A, B, C)] + [subprocess.Popen(["afplay", str(remote)])]
        time.sleep(1.5)
        if baseline:
            path = OUT / f"baseline-{int(time.time())}.mov"
            rec = subprocess.Popen(["screencapture", "-v", "-g", "-x", "-V", str(int(length + 6)), str(path)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(2)
            marks, cpu = scenario(plan, time.time() - 1, {"screencapture", "replayd", "screencaptureui"})
            rec.wait(timeout=60)
        else:
            run_dir = Path(env["STEADYREC_RUN_DIR"])
            try:
                r = json.loads(subprocess.run([CLI, "start"], capture_output=True, text=True, env=env).stdout)
                if not r["ok"]:
                    sys.exit(r["message"])
                marks, cpu = scenario(plan, json.loads((run_dir / "status.json").read_text())["t0_epoch"], {"steadyrecd"})
            finally:
                ended = json.loads(subprocess.run([CLI, "stop"], capture_output=True, text=True, env=env).stdout)
            if ended["state"] != "stopped":
                sys.exit(ended["message"])
            path = Path(ended["file"])
            for _ in range(240):
                if (run_dir / "last_report.json").exists():
                    break
                time.sleep(0.25)
    finally:
        ctl("set-default", "input", before["input"])
        ctl("set-default", "output", before["output"])
        for p in players:
            p.terminate()
    return analyse(path, marks, cpu, baseline)


def share(mask):
    return round(100 * float(mask.mean()), 1) if len(mask) else None


def timeline(levels, first, last):
    """[[start s, end s, "A" | "B" | "C" | null]]: the microphone heard in the recording, frame by frame."""
    stack = np.stack(levels)[:, first:last]
    heard = np.where(stack.max(0) > PRESENT, stack.argmax(0), 3)
    edges = [0, *(np.flatnonzero(np.diff(heard)) + 1), len(heard)]
    return [[round(a * FRAME / SR, 2), round(b * FRAME / SR, 2), ("A", "B", "C", None)[heard[a]]] for a, b in zip(edges, edges[1:])]


def analyse(path, marks, cpu, baseline):
    n = audio_streams(path)
    mic = decode(path, 0 if baseline else 1)          # finished SteadyRec file: 0 mix, 1 microphone, 2 system audio
    remote_level = tone_level(decode(path, 0 if baseline else 2), REMOTE)
    remote = remote_level > REMOTE_PRESENT
    levels = [tone_level(mic, hz) for _, hz in (A, B, C)]
    tones = {hz: level > PRESENT for (_, hz), level in zip((A, B, C), levels)}
    voice = np.logical_or.reduce(list(tones.values()))
    rows = []
    for (t, name, want), (after, *_) in zip(marks, marks[1:]):
        seg = slice(max(int((t + 0.6) * SR / FRAME), 0), int((after - 0.1) * SR / FRAME))
        longest = cur = 0
        for ok in voice[seg]:
            cur = 0 if ok else cur + 1
            longest = max(longest, cur)
        rows.append({"phase": name, "any_mic_pct": share(voice[seg]), "longest_mic_silence_ms": longest * 20,
                     "selected_mic_pct": None if want is None else share(tones[want][seg]), "system_audio_pct": share(remote[seg])})
    whole = slice(int((marks[0][0] + 0.6) * SR / FRAME), int((marks[-1][0] - 0.1) * SR / FRAME))
    cores = np.array(cpu)
    first, last = (int(marks[i][0] * SR / FRAME) for i in (0, -1))
    wanted = {A[1]: "A", B[1]: "B", C[1]: "C"}
    macos = subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip()
    return {"recorder": "screencapture -v -g" if baseline else "SteadyRec", "macos": macos, "audio_streams": n, "phases": rows,
            "expected": [[round(t - marks[0][0], 2), round(after[0] - marks[0][0], 2), wanted.get(want), name] for (t, name, want), after in zip(marks, marks[1:])],
            "heard": timeline(levels, first, last),
            "overall": {"any_mic_pct": share(voice[whole]), "system_audio_pct": share(remote[whole]), "system_audio_dbfs": round(float(np.median(remote_level[whole])), 1)},
            "cpu_pct_of_one_core": {"mean": round(float(cores.mean()), 1), "max": round(float(cores.max()), 1)}}


if __name__ == "__main__":
    mode = "baseline" if "--baseline" in sys.argv else "steadyrec"
    text = json.dumps(run(mode == "baseline"), indent=1)
    (OUT / f"result-{mode}.json").write_text(text + "\n")
    print(text)
