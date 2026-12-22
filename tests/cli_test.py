#!/usr/bin/env python3
"""Names, folder rules, no-overwrite, crash recovery and "never touch other files" checks for bin/steadyrec.

Usage: cli_test.py [--live]
Default: synthetic recordings in temporary folders; nothing is captured and no permission is needed.
--live adds three short real recordings of this Mac's screen, microphone and sound in the same temporary folders.
"""
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CLI = str(ROOT / "bin/steadyrec")
TRACKS = ("-mic.m4a", "-system.m4a", "-report.md")
TMP = Path(tempfile.mkdtemp(prefix="steadyrec-test-"))
RUN, OUT, TEAM, CONFIG = TMP / "run", TMP / "out", TMP / "team", TMP / "config.json"
ENV = {**os.environ, "STEADYREC_RUN_DIR": str(RUN), "STEADYREC_CONFIG": str(CONFIG)}
ENV.pop("STEADYREC_OUTPUT_DIR", None)
RULES = [{"folder": str(TEAM), "match": ["stand-?up", "^sync\\b"]}]
fails = []


def check(label, ok, info=""):
    print(("PASS " if ok else "FAIL ") + label + ("" if ok else f"  {info}"))
    if not ok:
        fails.append(label)


def cli(*args):
    p = subprocess.run([sys.executable, CLI, *args], capture_output=True, text=True, env=ENV)
    try:
        return json.loads(p.stdout)
    except ValueError:
        return {"ok": p.returncode == 0, "text": p.stdout + p.stderr}


def configure(**kw):
    CONFIG.write_text(json.dumps({"output_dir": str(OUT), **kw}))


def snapshot(folder):
    return {p.name: (p.stat().st_ino, p.stat().st_size, p.stat().st_mtime_ns) for p in Path(folder).iterdir() if p.name != ".DS_Store"}


def complete(folder, base):
    files = [Path(folder) / (base + s) for s in (".mov", *TRACKS)]
    return all(f.exists() and f.stat().st_size > 0 for f in files)


def fake_raw(sid, part=1, name=None):
    raw = OUT / (sid + ("" if part == 1 else f"-part{part}") + ".raw.mov")
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=gray:s=320x180:r=15", "-f", "lavfi", "-i", "sine=440:r=48000",
                    "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-map", "0", "-map", "1", "-map", "2", "-t", "3", "-c:v", "hevc_videotoolbox", "-allow_sw", "1",
                    "-tag:v", "hvc1", "-c:a", "aac", str(raw)], check=True)
    Path(str(raw) + ".events.jsonl").write_text('{"event": "start", "rel": 0}\n{"event": "le')
    if part == 1:
        (RUN / "sessions").mkdir(parents=True, exist_ok=True)
        (RUN / "sessions" / f"{sid}.json").write_text(json.dumps({"id": sid, "folder": str(OUT), "dest": str(OUT), "name": name or "", "base": name or sid}))
    return raw


def wait_mixed(timeout=60):
    end = time.time() + timeout
    while time.time() < end:
        if not list((RUN / "sessions").glob("*.json")):
            return True
        time.sleep(0.3)
    return False


def streams(path):
    p = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "stream=codec_type", "-of", "csv=p=0", str(path)], capture_output=True, text=True)
    return sorted(line.strip(",") for line in p.stdout.split())


def offline():
    OUT.mkdir()
    TEAM.mkdir()
    configure()
    check("without rules every name goes to output_dir", all(cli("name", n)["folder"] == str(OUT) for n in ("Standup", "Sync with Ana", "Demo")))
    configure(folder_rules=RULES)
    check("a matching name goes to the rule's folder", all(cli("name", n)["folder"] == str(TEAM) for n in ("Standup", "daily STAND-UP 3", "Sync with Ana")))
    check("other names stay in output_dir", all(cli("name", n)["folder"] == str(OUT) for n in ("Demo", "Async talk", "stand up")))
    configure(folder_rules=[{"folder": str(TEAM), "match": ["("]}])
    r = cli("name", "x")
    check("a broken rule is reported, not ignored", not r["ok"] and "not valid" in r["message"], r)
    configure(folder_rules=RULES)

    for n in ("Old demo.mov", "Old demo.md", "Recording-2020-01-01-000000.raw.mov", "Only notes.md"):
        (OUT / n).write_text("old " + n)
    (TEAM / "Standup.mov").write_text("old")
    old, team = snapshot(OUT), snapshot(TEAM)
    r = cli("name", "a/b:c.mov")
    check("illegal characters and .mov are cleaned", r["name"] == "a-b-c" and r["file"].endswith("/a-b-c.mov"), r)
    check("a stored name shows in status", cli("status")["next_name"] == "a-b-c")
    (RUN / "next_name.json").write_text(json.dumps({"name": "x", "set_at": time.time() - 24 * 3600 - 1}))
    check("a stored name expires after 24 h", cli("status")["next_name"] is None)
    check("an empty name is refused", not cli("name", " / ")["ok"])
    r = cli("name", "Old demo")
    check("a stored name that exists never returns the old file", r["ok"] and r["file"] is None, r)
    long = cli("name", "\u00fc" * 200)["name"]
    (RUN / "next_name.json").unlink()
    check("a long name is cut", len(long.encode()) <= 160 and set(long) == {"\u00fc"}, long)

    sid = "Recording-2026-01-02-030405"
    fake_raw(sid, name="Old demo")
    fake_raw(sid, part=2)
    r = cli("stop")
    check("stop finishes a recording a crash left behind", r["ok"] and wait_mixed(), r)
    base = "Old demo-2026-01-02-030405"
    check("both parts keep the planned name, a taken name gets the time", complete(OUT, base) and complete(OUT, base + "-part2"), sorted(snapshot(OUT)))
    check("the video holds one picture and three audio tracks", streams(OUT / (base + ".mov")) == ["audio"] * 3 + ["video"], streams(OUT / (base + ".mov")))
    text = (OUT / (base + "-report.md")).read_text()
    check("the report tells sound from digital silence", "| Microphone | 3 | 3 | 100% | 0 | 0 |" in text and "| System audio | 3 | 0 | 0% | 3 | 3 |" in text, text)
    check("its own raw files are gone", not list(OUT.glob(sid + "*")), sorted(snapshot(OUT)))

    fake_raw("Recording-2026-01-02-040000", name="Only notes")
    cli("post", str(OUT / "Recording-2026-01-02-040000.raw.mov"))
    check("notes with the same name also count as taken", complete(OUT, "Only notes-2026-01-02-040000"), sorted(snapshot(OUT)))
    check("post refuses a finished recording", not cli("post", str(OUT / "Old demo.mov"))["ok"])
    cli("post", str(OUT / "Recording-2020-01-01-000000.raw.mov"))
    now = snapshot(OUT)
    check("files that were there before are untouched", all(now.get(k) == v for k, v in old.items()), old)
    check("the rule's folder is untouched", snapshot(TEAM) == team)
    check("no work folder is left", not list(OUT.glob(".steadyrec-*")))


def live():
    def take(label, folder, base, *args, rename=None, crash=False):
        s = cli("start", *args)
        if not s["ok"]:
            return check(f"live: {label}", False, s)
        time.sleep(6 if crash else 3)
        if crash:
            os.kill(json.loads((RUN / "status.json").read_text())["pid"], signal.SIGKILL)
            time.sleep(5)
        if rename:
            cli("name", rename)
        e = cli("stop")
        done = wait_mixed()
        base = base or Path(s["file"]).stem
        check(f"live: {label}", done and e.get("file") == str(folder / f"{base}.mov") and complete(folder, base), (s, e))
        return base

    try:
        base = take("default name and folder", OUT, None)
        check("live: default name pattern", str(base).startswith("Recording-20"), base)
        take("named while recording, folder follows the name", TEAM, "Standup today", rename="Standup today")
        take("recorder killed midway", OUT, "Crash", "--name", "Crash", crash=True)
        check("live: recording went on in a second part", complete(OUT, "Crash-part2"), sorted(snapshot(OUT)))
    finally:
        cli("stop")
        wait_mixed()


if __name__ == "__main__":
    offline()
    if "--live" in sys.argv:
        live()
    print("FAILED: " + ", ".join(fails) if fails else "all passed", "|", TMP)
    sys.exit(bool(fails))
