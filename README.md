# Axon

A voice agent for your Mac that runs entirely on your Mac. Say "Axon" and what you want. It reads the screen, clicks,
types and runs commands, on your desktop or in a sandbox. Nothing leaves the computer.

![Axon opens Calculator and types 12 times 7](docs/demo.gif)

Recorded in a virtual machine with `qwen3:8b` on an M5 Pro. The request was sent as text, because the machine has no
microphone. Thinking is shown at 4× speed, and the task took 16 seconds in all.

## Where it works

| Target | What happens | Asks first? |
| --- | --- | --- |
| `host_current` | Uses the screen you are looking at | Yes, before shell commands, sending, and sensitive apps |
| `host_virtual` | Uses apps on a hidden display. Your pointer and windows stay as they are | Yes, the same |
| `vm_macos` | Uses a macOS virtual machine. Watch it in a small Peek window | No |
| `vm_linux` | Uses a Linux virtual machine. Each Linux window appears as its own window on your Mac | No |

Pick one in the menu bar, or say it: "Axon, in the sandbox, download the report and unzip it."

**Command-Shift-Escape stops everything** at once and mutes the microphone.

**Answer with your voice.** When Axon asks before a risky step, say "yes", "no" or "cancel", or use the buttons. No answer
within 15 seconds counts as no. While your Mac plays sound or other people talk, "yes" alone is not enough, so that a video
cannot allow anything: say "Axon, yes". The question shows which one it needs. Somebody else in a quiet room can still say
yes for you, so mute the microphone if that matters.

**Change your mind halfway.** "Axon, stop" ends the task. "Axon, actually do that in the sandbox" stops it and starts the
same request there, and tells you what was already done, because that is not undone. "Стоп", "да" and "нет" work too.

**Dictation** types what you say straight into the app you are in, without the language model. Say "Axon, start dictation"
and end with "stop dictation", or press Option-Command-D.

**Axon talks back.** It speaks a short version of its answer when you asked by voice. Requests you type are answered on the
screen. Say "read it aloud" to hear more, also as the last step of a task: "Axon, look up tomorrow's weather and read it
aloud". That works with spoken answers switched off too.

- It uses the voices that come with macOS, on your Mac, and picks one for the language of the text. You can download better
  ones in System Settings, Accessibility, Read & Speak (called Spoken Content in older versions).
- "Axon, stop", "Axon, be quiet", a new request, *Stop speaking* in the menu and Command-Shift-Escape cut it off at once.
- It does not take orders from its own voice. A question waits until Axon is silent, and while it reads a text that contains
  its name, only "stop" and "be quiet" work.
- It leaves out what looks like a password, a key or a card number, and reads nothing aloud after a password manager was open.

The logo at the top of the screen shows what Axon is doing. It never takes the focus, and clicks go through it.

![The logo while listening, thinking, acting and waiting for a yes](docs/logo.jpg)

**It hears you over videos and music.** Axon subtracts what your Mac is playing from the microphone. The volume does not
change. Speech is turned into text on your Mac, also when it is not meant for Axon, and dropped unless it starts with
"Axon". Run `axon listen` to see what it hears.

## Install

You need a Mac with Apple silicon, macOS 15 or later, and about 16 GB of memory. The sandboxes need more memory and
30 to 60 GB of disk.

```bash
brew install ollama whisper-cpp
ollama pull qwen3:8b && ollama pull qwen2.5vl:7b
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

Say it, type it, or use *Settings* in the menu bar. These need no language model:

| Setting | At first | For example |
| --- | --- | --- |
| Speak answers | on | "turn your voice off", "talk to me" |
| Voice | automatic | "use another voice", "use the Daniel voice", "use your normal voice" |
| Speaking speed | normal | "speak slower", "speak faster", "speak normally" |
| Show the logo | on | "hide the logo", "show the logo" |
| Suspend an idle sandbox | after 10 minutes | "suspend the sandbox after 30 minutes", "never suspend the sandbox" |
| Microphone | on | "mute the microphone". Turn it on again in the menu, since Axon cannot hear you then |

"What are your settings?" lists them. Russian works too: "говори медленнее", "выключи голос". Other ways to say it go to the
model. They are kept in `~/.axon/settings.json`.

Environment variables, all optional:

| Name | Default | |
| --- | --- | --- |
| `AXON_MODEL` | `qwen3:8b` | `qwen3:30b-a3b` was faster on the same tasks, but needs about 19 GB of memory |
| `AXON_VISION_MODEL` | `qwen2.5vl:7b` | Looks at windows that describe nothing to screen readers |
| `AXON_IDLE_MINUTES` | `10` | Used until you choose a time in the settings. `0` never suspends a sandbox |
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
