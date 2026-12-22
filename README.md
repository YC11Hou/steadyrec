# SteadyRec

[![CI](https://github.com/YC11Hou/steadyrec/actions/workflows/ci.yml/badge.svg)](https://github.com/YC11Hou/steadyrec/actions/workflows/ci.yml) ![macOS 14.4+](https://img.shields.io/badge/macOS-14.4%2B-black) ![Apple silicon](https://img.shields.io/badge/chip-Apple%20silicon-black) [![MIT](https://img.shields.io/badge/license-MIT-black)](LICENSE)

**Screen recording from the command line. Switch mics anytime, keep every word.**

SteadyRec is a macOS command-line tool that records your **screen**, your **microphone** and the **sound your Mac plays**. Put in AirPods, plug in a headset, change the input in your meeting app: the recording moves to the new microphone by itself, and both sides of the conversation are kept on separate tracks.

```console
$ steadyrec start --name "Design review"
$ steadyrec stop
```

![Timeline of a 54-second test. SteadyRec follows every microphone switch; screencapture stays on the first microphone.](docs/switching.svg)

`screencapture -v -g` is the recorder built into macOS. The test used virtual audio devices as microphones on macOS 27.0.1. SteadyRec left mic C about a second early because the app using it had closed it, and it stayed on mic A while the lid was closed because the built-in microphone is off then. Full results are in [Measured](#4-measured).

## 1. Install

You need a Mac with Apple silicon, macOS 14.4 or later, and [Homebrew](https://brew.sh). Recording is tested on macOS 27. Every change is also built and checked on macOS 15 and 26, without a real recording. The build targets macOS 14.4, but macOS 14 itself is untested.

```bash
xcode-select --install        # Swift compiler, skip if you have Xcode
brew install ffmpeg
git clone https://github.com/YC11Hou/steadyrec.git
cd steadyrec
./install.sh
```

`install.sh` builds the app on your Mac, links the command to `~/.local/bin/steadyrec`, and asks macOS for two permissions through the normal system dialogs. It uses no `sudo` and changes no system files or security settings.

| Permission | Why |
|---|---|
| Screen Recording | The screen and the sound your Mac plays |
| Microphone | Your voice |

If your shell does not find `steadyrec`, add `~/.local/bin` to your `PATH`; `install.sh` prints the line to add. If you closed a dialog, switch SteadyRec on in **System Settings > Privacy & Security**, then run `steadyrec setup`.

## 2. Use

| Command | What it does |
|---|---|
| `steadyrec start [--name "Name"]` | Start recording |
| `steadyrec name "Name"` | Name the running recording, or the next one if nothing is running |
| `steadyrec stop` | Stop, then mix in the background |
| `steadyrec status` | Show what is running, or the last recording |
| `steadyrec setup` | Ask for the permissions again |

Each recording gives you four files in `~/Movies/SteadyRec`:

| File | Content |
|---|---|
| `Name.mov` | Video with a mixed track (plays by default), plus the microphone and system audio as separate tracks |
| `Name-mic.m4a` | Your microphone only |
| `Name-system.m4a` | The sound your Mac played only |
| `Name-report.md` | How much sound each track has, and every microphone switch with its time |

Existing files are never overwritten. If the name is taken, the time is added.

## 3. How it keeps the sound

1. **It follows the microphone in use.** If an app is recording from a microphone, SteadyRec uses the same one. Otherwise it uses the system default input.
2. **The new microphone starts before the old one stops.** Any gap that remains is filled with silence, so sound and picture stay aligned.
3. **It leaves a dead microphone.** If a device disappears, stops responding, or sends only digital zeros for 3 seconds while no app is using it, SteadyRec moves to another physical one.
4. **System audio is captured from macOS itself**, not from a speaker or a virtual device, so it does not depend on which output you use.
5. **A crash does not cost you the recording.** The file is written in 5-second pieces. If the recorder is killed, it restarts and continues in a second part.

## 4. Measured

`tests/switch_test.py` plays a different tone into each of three microphones and a fourth tone as system audio, switches devices during the recording, and checks every 20 ms of the finished file. `--baseline` repeats it with the recorder built into macOS, `screencapture -v -g`. Results from macOS 27.0.1 on a MacBook Air:

| During the recording | SteadyRec: selected mic recorded | SteadyRec: longest mic silence | SteadyRec: system audio recorded | `screencapture`: selected mic recorded |
|---|---|---|---|---|
| Start on mic A | 100% | 0 ms | 100% | 100% |
| Switch to mic B | 99.7% | 0 ms | 100% | 0% |
| Switch back to mic A | 99.7% | 0 ms | 100% | 100% |
| Built-in mic selected, lid closed | stays on mic A | 0 ms | 100% | stays on mic A |
| An app uses mic C, default stays A | 84.8% | 0 ms | 100% | 0% |
| Switch the output device | 99.1% | 0 ms | 92.6% ¹ | 0% |
| All CPU cores busy | 98.7% | 0 ms | 91.7% ¹ | 100% |
| Switch mics every 0.8 s | not measured | 0 ms | 100% | not measured |

¹ The player went silent for 1.0 second each time the output changed. A copy taken straight from the output device shows the same pause, so it is not a gap in the recording.

How to read it:

1. The first 0.6 seconds after each switch are left out of the percentages. Below 100% means the old microphone was still being recorded while the new one started. For mic C it also includes the last second, when the app had already let go of it.
2. `screencapture` had no silence either: it kept recording mic A, whatever was selected.
3. SteadyRec used 4.2% of one CPU core on average, 9.1% at most, not counting the encoding macOS does in hardware.
4. The microphones here are virtual loopback devices, which play a tone back as if it were your voice. The test does not cover unplugging a real headset or losing a Bluetooth connection.

## 5. Settings

Copy `config.example.json` to `config.local.json` and change what you need:

| Key | Default | Meaning |
|---|---|---|
| `output_dir` | `~/Movies/SteadyRec` | Where recordings go |
| `file_prefix` | `Recording-` | Start of the name when you give none |
| `fps`, `max_width`, `video_bitrate` | 15, 1920, 2500000 | Picture quality |
| `ignore_processes` | `[]` | Apps whose microphone use should not be followed, for example a dictation tool |
| `folder_rules` | `[]` | Folders chosen by name, see below |

By default everything goes to one folder. To sort recordings by name, add rules. `match` is a list of regular expressions, upper and lower case are the same, and the first matching rule wins:

```json
{
  "folder_rules": [
    { "folder": "~/Movies/Lectures", "match": ["lecture", "^CS\\d+"] }
  ]
}
```

## 6. Scripts and AI agents

Every command prints one line of JSON and exits with 0 on success, so any script, launcher or AI agent that can run a command can start and stop recordings:

```json
{"ok": true, "state": "recording", "name": "Design review", "file": ".../Movies/SteadyRec/Design review.mov", "message": "..."}
```

SteadyRec itself contains no AI and never connects to the network.

## 7. Limits

1. It records the main display only.
2. All system audio lands on one track, including music and notification sounds.
3. A Bluetooth headset may lower its own sound quality while its microphone is on. SteadyRec records what the headset delivers.
4. A switch takes about a second. Until the new microphone delivers sound, the old one is still recorded.
5. If a microphone fails without a system event, up to about 3 seconds can pass before SteadyRec leaves it.
6. If macOS cuts the power or crashes, the last few seconds may be missing. The next `steadyrec stop` finishes the file.
7. macOS shows its own recording indicator, and may ask from time to time whether SteadyRec may keep recording the screen.
8. The permissions belong to one exact build. After an update that changes the recorder, `install.sh` asks for them again.
9. The app stays inside the cloned folder. If you move the folder, run `install.sh` again.
10. Intel Macs are not supported.

## 8. Recording other people

Laws on recording conversations differ by place, and many require everyone's consent. Tell the people you record, get their consent, and follow the law and the rules of your workplace or school.

## 9. Tests

```bash
python3 tests/cli_test.py          # names, folders, recovery; records nothing
python3 tests/cli_test.py --live   # adds three short real recordings in a temporary folder
python3 tests/switch_test.py       # the switching test above; needs numpy and three BlackHole devices
```

## 10. Uninstall

```bash
tccutil reset All io.github.yc11hou.steadyrec
rm ~/.local/bin/steadyrec
rm -r ~/Library/Application\ Support/steadyrec
```

Then delete the cloned folder. Your recordings stay where they are.

## 11. License

[MIT](LICENSE). Copyright (c) 2026 Yuchen Hou.
