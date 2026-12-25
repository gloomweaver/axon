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

### Profiles (optional)

A profile gives a sandbox a few things from your Mac, and nothing else: signed-in websites, secrets, single files or
folders, and apps.

```bash
axon profile create billing
axon profile setup billing                                       # sign in to sites in a clean browser
axon profile secret set billing STRIPE_API_KEY --domains api.stripe.com
axon --profile billing "download the latest invoice"
```

Or say it: "Axon, using the billing profile, download the latest invoice." Sandboxes built before profiles existed have no
Chrome. Build them again with `axon vm init --force`, and `--linux` for Linux.

The rest is set in `~/.axon/profiles/billing/profile.json`:

```json
{
  "name": "billing",
  "target": "vm_macos",
  "browser": { "enabled": true, "engine": "chromium" },
  "mounts_ro": [{ "host": "~/.gitconfig", "guest": "/Users/admin/.gitconfig" }],
  "apps": ["/Applications/SomeTool.app"],
  "secrets": [
    { "env": "STRIPE_API_KEY", "keychain_account": "stripe_api_key", "mode": "proxy", "allow_domains": ["api.stripe.com"] },
    { "env": "GH_TOKEN", "keychain_account": "gh_token", "mode": "env" }
  ],
  "egress_allowlist": ["api.stripe.com", "dashboard.stripe.com"]
}
```

- **Every run gets a new VM** with a copy of the saved browser. Both are deleted when the run ends, when it is idle, and when
  Axon crashes. Signing in to more sites during a run is not saved. Only `~/axon-workspace` is kept.
- **`proxy` secrets never enter the sandbox.** Commands there see a placeholder. Axon puts the real value into https requests
  to the listed domains, on your Mac, and blanks it out in the answers. It has to decrypt the traffic to those domains for
  this, with a certificate made for that one run. A site that sends a value back in a changed form could still reveal it, so
  list only domains you trust with the secret.
- **`env` secrets do enter the sandbox**, as a variable of each command Axon runs. Anything such a command starts can read
  them. Axon hides them in the output, the log and from the model.
- **`egress_allowlist` cuts the sandbox off the network.** The proxy is then the only way out, and it lets through only these
  hosts. `*.example.com` allows subdomains. A site can still pass data on, and hosts behind one large provider may not be
  fully apart. Without the list, the sandbox can reach everything. `axon profile setup` always has an open network, because
  signing in often leads through other sites.
- **The saved browser is as good as a password.** On macOS its cookies are encrypted with a key in your Keychain. On Linux
  they are not, so only the permissions of `~/.axon` protect them.
- Folders that hold passwords or accounts, such as `~/.ssh`, are refused in `mounts_ro` unless the entry says
  `"allow_sensitive": true`.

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
