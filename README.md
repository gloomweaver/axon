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

## What Axon never does

Web pages and emails can try to give the model orders. These rules are built into the daemon, so they hold whatever the
model asks for, and there is no tool call that changes them:

- It does not type or click in password fields, and their contents are left out of what it reads.
- It does not type or click anywhere while macOS has secure keyboard entry on. If that stays on by mistake, Axon says
  which app macOS names as the cause.
- It does not open, read, capture or operate password managers (Passwords, Keychain Access, 1Password, Bitwarden, Keeper,
  LastPass, Dashlane, Enpass, Proton Pass, NordPass, KeePassXC and a few more), or the windows in which macOS asks for a
  password or a permission. Pictures of the whole screen leave them out.
- When macOS asks for a password or a permission during a task, Axon stops and asks you to answer it.
- It does not paste a password that a password manager has marked as one on the clipboard. Typing and dictation never use the
  clipboard.

To protect another app, add a line with its bundle identifier. `allow` instead of `protect` takes a password manager off the
list. The file belongs to root, so changing it needs your password, which Axon does not have and cannot type.

```bash
osascript -e 'id of app "My Bank"'
sudo mkdir -p "/Library/Application Support/Axon"
echo "protect com.example.mybank" | sudo tee -a "/Library/Application Support/Axon/guard.conf"
```

**What this does not stop.** Shell commands do not get Axon's permission to control or record the screen, but they can still
read your files and the clipboard, and run other programs. On your own Mac, Axon shows you each command first, so read it.
Password managers inside a browser, as a website or an extension, look like any other page. A password shown as plain text
on some other page can be read too. And the rules say nothing about ordinary harm, such as sending a wrong email, which is
what the questions in the table above are for.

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

Environment variables, all optional:

| Name | Default | |
| --- | --- | --- |
| `AXON_MODEL` | `qwen3:8b` | `qwen3:30b-a3b` was faster on the same tasks, but needs about 19 GB of memory |
| `AXON_VISION_MODEL` | `qwen2.5vl:7b` | Looks at windows that describe nothing to screen readers |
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
