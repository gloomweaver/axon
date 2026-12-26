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

**Dictation** types what you say straight into the app you are in, without the language model. Say "Axon, start dictation"
and end with "stop dictation", or press Option-Command-D.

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
./setup.sh              # ONNX Runtime, about 40 MB
menubar/build-app.sh    # makes menubar/dist/Axon.app
```

Move `Axon.app` to Applications and open it. macOS asks for the Microphone, for System Audio Recording (to remove the
Mac's own sound), and for Accessibility. Quit Axon and open it again once all are allowed. For windows that describe nothing to screen readers, also add Axon under System Settings, Privacy &
Security, Screen Recording. The app is signed only for this Mac, so a rebuilt copy needs the permissions again.

Open Ollama too. When Axon first starts, it shows the size of its models, about 12 GB in all, and asks before it downloads
them. The menu bar shows the progress. You can pause at any time, and Axon goes on where it stopped, also after a lost
connection or a restart. Every file is checked before it is used, and Ollama checks its own. Models that are already in
Ollama are used as they are.

A new version of Axon can bring newer models. Axon keeps using the old ones while those download, tries each new one, and then
deletes the one it replaces. It only deletes models that it downloaded itself.

For the command line:

```bash
ln -s /Applications/Axon.app/Contents/Helpers/axon /usr/local/bin/axon
axon --target vm "Use the Calculator to work out 61 times 3"
axon models             # what is here and what is missing; "axon models download" fetches it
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

*Settings…* in the menu bar opens a window with these pages:

| Page | |
| --- | --- |
| General | Whether Axon listens, and whether it shows its logo |
| Models | Which models Axon uses, what is downloaded, and pausing a download |
| Components | Installs Ollama, whisper.cpp, Tart and the sandboxes, after showing what it will do |
| Sandbox | When an idle sandbox is suspended, and the shared folder |
| Memories | What Axon remembers |
| Debug | Every request, step by step |

**Memories** are short notes that help Axon with later requests, such as "When I say calendar, I mean the work calendar". You can
search, change and delete them, tie one to an app or site, and switch all of it off.

- Axon also learns from the requests it does itself: which controls it used in an app or site, and whether a search opens directly
  by address. It keeps only words that interfaces use, such as "Search" or "New note", and never what was typed, who somebody is or
  what a page said. It learns nothing from password managers, banks, private windows, pages with a password field, or shell commands,
  and it does not watch what you do yourself. What did not help twice in a row, or was corrected, is dropped.
- For each request, Axon looks for the few that fit, by app or site and then by words, also between English and Russian. The model
  gets at most three, with 600 characters in all, and none when nothing fits.
- They stay on this Mac in `~/.axon/memories/memories.sqlite`, always encrypted with a key in your Keychain, and out of Time
  Machine. When macOS refuses the key, which can happen after an update as long as Axon has no signing certificate, Axon works
  without memories until you press *Unlock…* on the page. The `axon` command cannot read them unless macOS allows it the key.
- You can also say it: "Remember that…" keeps a memory. "No, I meant the work calendar, remember that" does the last request
  again the right way and keeps what you meant. Axon says what it saved, and "forget that" undoes it. A plain "no" keeps nothing.
  Russian works too. Only you can do this, by voice or typing, and never a text on the screen or another program.
- A memory is only a hint. It never replaces a question to you, and Axon refuses to keep what looks like a password.

**Debug** shows what you said or typed, the route, the model's thinking, each action with its result, and how it ended, with
times. A request is written down when it ends. Recording is on until you switch it off. While it is off, nothing is recorded,
also not in memory, and switching it off during a request throws away what was recorded of it.

- The records stay on this Mac in a SQLite database, `~/.axon/traces/requests.sqlite`. Other users cannot read it, but
  programs you run can. It is left out of Time Machine. Records go after 14 days, or sooner above 1 GB, and the
  page can change both. *Delete all* removes
  them at once. What is deleted is overwritten in the file.
- What Axon types into a password field is taken out, and so is what looks like a password or a key. While a password manager is
  in the conversation, only the times and kinds of the steps are kept. Other text on the screen is recorded, so look through a
  request before you share it.
- A spoken request is kept with the sound of your voice, so you can hear what you said next to what Axon understood. It is the
  same sound that Axon read the request from. When a password was in the request, or Axon typed one, the sound is not kept.
- The pictures that a model got are kept too, and what a program watched becomes a short film. Axon takes no extra ones. None are
  kept while a password field or a password manager is on the screen, nor for a request in which Axon typed a password. Pictures
  can still show other private things.
- *Encrypt the records* protects them from other programs and from anyone who copies the file, with AES-256 and a key that Axon
  makes in your Keychain. Texts, sounds and pictures are encrypted, but not the times, kinds and sizes of the steps. Each request
  has its own key, which is deleted with it. Requests that were already there are encrypted too. If the key is gone or macOS
  refuses it, Axon goes on working but records nothing, and the page says so. It is off by default, because macOS can ask about
  the key again after each update as long as Axon has no signing certificate. Exports are not encrypted.
- Dictation and speech that was not meant for Axon are never recorded.

The `axon` command uses the same choices. These environment variables count more than the window:

| Name | Default | |
| --- | --- | --- |
| `AXON_MODEL` | `qwen3:8b` | `qwen3:30b-a3b` was faster on the same tasks, but needs about 19 GB of memory |
| `AXON_VISION_MODEL` | `qwen2.5vl:7b` | Looks at windows that describe nothing to screen readers |
| `AXON_THINK` | `1` | `0` skips the reasoning before each step |
| `AXON_TRACE` | `1` | `0` records no requests |
| `AXON_TRACE_DAYS` | `14` | How long they are kept |
| `AXON_TRACE_ENCRYPT` | `0` | `1` encrypts them, once the key was made on the Debug page |
| `AXON_TRACE_MB` | `1000` | How much space they may take |
| `AXON_MEMORIES` | `1` | `0` keeps and uses no memories |
| `AXON_IDLE_MINUTES` | `10` | `0` never suspends a sandbox |
| `AXON_WORKSPACE` | `~/axon-workspace` | The shared folder |

## Develop

| Folder | |
| --- | --- |
| `daemon/` | Reads and operates the screen. An MCP server, also used inside the macOS sandbox |
| `engine/` | The agent loop, speech, sandboxes, and the `axon` command |
| `menubar/` | The app, the logo, Peek, and the Linux windows |
| `wakeword/` | Trains the "Axon" wake word |

The models, with their addresses, sizes, checksums and licenses, are in
[ModelList.swift](engine/Sources/AxonEngine/ModelList.swift).

```bash
./test.sh engine        # unit tests, also for daemon and menubar
AXON_GUEST_TESTS=1 AXON_CUA_ARCHIVE=cua-driver-rs-0.86.0-darwin-arm64.tar.gz ./test.sh engine --filter AxonGuestTests
```

The guest tests click, type and run real tasks inside virtual machines, never on your own desktop.

## License

[MIT](LICENSE). The wake word files are for non-commercial use only, see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
