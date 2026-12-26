# Axon

A voice agent for your Mac that runs entirely on your Mac. Say "Axon" and what you want. It reads the screen, clicks,
types and runs commands, on your desktop or in a sandbox. Nothing leaves the computer.

![Axon opens Calculator and types 12 times 7](docs/demo.gif)

Recorded in a virtual machine with `qwen3:8b`. The request was sent as text, because the machine has no microphone.
Thinking is shown at 4× speed.

## Where it works

| Target | What happens | Asks first? |
| --- | --- | --- |
| `host_current` | Uses the screen you are looking at | Yes, before shell commands, sending, and sensitive apps |
| `host_virtual` | Uses apps on a hidden display. Your pointer and windows stay as they are | Yes, the same |
| `vm_macos` | Uses a macOS virtual machine. Watch it in a small Peek window | No |
| `vm_linux` | Uses a Linux virtual machine. Each Linux window appears as its own window on your Mac | No |

Pick one in the menu bar, or say it: "Axon, in the sandbox, download the report and unzip it."

**Command-Shift-Escape stops everything** at once and mutes the microphone.

**Dictation** types what you say straight into the app you are in, without the language model. Say "Axon, start dictation"
and end with "stop dictation", or press Option-Command-D.

The logo at the top of the screen shows what Axon is doing. It never takes the focus, and clicks go through it.

![The logo while listening, thinking, acting and waiting for a yes](docs/logo.jpg)

**It hears you over videos and music.** Axon subtracts what your Mac is playing from the microphone. The volume does not
change. Speech is turned into text on your Mac, also when it is not meant for Axon, and dropped unless it starts with
"Axon". Run `axon listen` to see what it hears.

## Programs

Some tasks take hundreds of quick, exact moves. For those Axon writes a program while it works: it looks at the window, writes
JavaScript, runs it, looks again, and corrects it until the goal is reached. Nothing is prepared for single tasks.

- **Acts or plans.** A program clicks, drags and types itself, or returns data such as a plan, which Axon then carries out step by step.
- **Reacts quickly.** It can follow a window, or a small area of it, as a stream of up to 60 pictures a second. Axon tells the
  model how fast the program really was, so that the next version can choose better.
- **Kept for a while.** A program that worked is used again for the same kind of task, and corrected when it no longer fits.
  It is a file in `~/.axon/programs` that you can read or delete. Axon deletes it after 7 days without use, and never runs one that was
  changed or added by something else. When several programs
  did a part of the task, the model joins them, and the joined program first runs at the next task.
- **Locked in.** A program runs in a process of its own without access to files, the network or other apps. It is stopped after
  10 minutes, after a minute without a click or key, or when it uses too much memory. It can only ask Axon for pictures, clicks
  and keys in the one window it works on.
- **Confirmations stay.** On your own screen Axon asks before it starts a program, and again before a button that sends,
  buys or deletes something.

Programs work on this Mac's screen and in the macOS sandbox.

## Install

You need a Mac with Apple silicon, macOS 15 or later, and about 16 GB of memory. The sandboxes need more memory and
30 to 60 GB of disk.

```bash
brew install ollama whisper-cpp
ollama pull qwen3.5:9b && ollama pull qwen2.5vl:7b
./setup.sh              # speech models and ONNX Runtime, about 700 MB
menubar/build-app.sh    # makes menubar/dist/Axon.app
```

Move `Axon.app` to Applications and open it. macOS asks for the Microphone, for System Audio Recording (to remove the
Mac's own sound), and for Accessibility. Quit Axon and open it again once all are allowed. For windows that describe nothing to screen readers, also add Axon under System Settings, Privacy &
Security, Screen Recording. The app is signed only for this Mac, so a rebuilt copy needs the permissions again.

For the command line:

```bash
ln -s /Applications/Axon.app/Contents/Helpers/axon /usr/local/bin/axon
axon --target vm "Use the Calculator to work out 61 times 3"
```

### Sandboxes (optional)

```bash
brew install openai/tools/tart
axon vm init            # macOS, about 40 GB on disk
axon vm init --linux    # Linux, about 6 GB on disk
```

`~/axon-workspace` is shared with both. A sandbox is suspended after 10 idle minutes, and `axon vm reset` wipes it.

### Hidden display (optional)

Install [cua-driver](https://github.com/trycua/cua) as `/Applications/CuaDriver.app`, then:

```bash
/Applications/CuaDriver.app/Contents/MacOS/cua-driver telemetry disable
/Applications/CuaDriver.app/Contents/MacOS/cua-driver permissions grant
```

## Settings

Environment variables, all optional:

| Name | Default | |
| --- | --- | --- |
| `AXON_MODEL` | `qwen3.5:9b` | Any Ollama model that can call tools |
| `AXON_THINK` | `0` | `1` lets the model think before each step, which is much slower and did not get more tasks right |
| `AXON_VISION_MODEL` | `qwen2.5vl:7b` | Looks at windows that describe nothing to screen readers |
| `AXON_CODE_MODEL` | the same as `AXON_MODEL` | Writes programs. It must understand pictures |
| `AXON_CODE_THINK` | `0` | `1` lets that model think before it writes |
| `AXON_PROGRAM_DAYS` | `7` | A program is deleted when it was not used for this long |
| `AXON_IDLE_MINUTES` | `10` | `0` never suspends a sandbox |
| `AXON_WORKSPACE` | `~/axon-workspace` | The shared folder |

`defaults write dev.axon.app Listen -bool false` keeps the microphone off.

## Develop

| Folder | |
| --- | --- |
| `daemon/` | Reads and operates the screen. An MCP server, also used inside the macOS sandbox |
| `engine/` | The agent loop, speech, sandboxes, and the `axon` command |
| `menubar/` | The app, the logo, Peek, and the Linux windows |
| `wakeword/` | Trains the "Axon" wake word |

```bash
./test.sh engine        # unit tests, also for daemon and menubar
AXON_GUEST_TESTS=1 AXON_CUA_ARCHIVE=cua-driver-rs-0.86.0-darwin-arm64.tar.gz ./test.sh engine --filter AxonGuestTests
```

The guest tests click, type and run real tasks inside virtual machines, never on your own desktop.

## License

[MIT](LICENSE). The wake word files are for non-commercial use only, see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
