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
| `vm_macos` | Uses a macOS virtual machine. Watch it in a small Peek window, whole or only the window in front | No |
| `vm_linux` | Uses a Linux virtual machine. Each Linux window appears as its own window on your Mac | No |

Pick one in the menu bar, or say it: "Axon, in the sandbox, download the report and unzip it."

**Show it once.** Say "Axon, learn how I export weekly reports", do the steps, and say "Axon, done". Check the list of
steps and save it. From then on, "Axon, export weekly reports" repeats them without the language model. See
[Skills](#skills).

**Websites are read as pages, not as pictures.** In a sandbox, Axon works in Chrome over its DevTools protocol. The model gets a
short text with numbered links, buttons and fields, also from inside shadow roots and frames of the same site. Clicks and typing arrive
as real input. Password and card fields are left to you, and Axon stops at a page that asks whether you are human.

**Command-Shift-Escape stops everything** at once and mutes the microphone.

**Everyday requests skip the language model**, so they take about a second: "open Notes", "switch to Safari", "search YouTube
for lofi", "turn the volume down", "mute", "pause", "play". Anything longer goes to the model.

**Short names are enough** for apps: "Chrome", "VS Code", or just "the browser". Axon reads the names of the installed apps
itself, without a shell command, and they stay on this Mac.

**Answer with your voice.** When Axon asks before a risky step, say "yes", "no" or "cancel", or use the buttons. No answer
within 15 seconds counts as no. While your Mac plays sound or other people talk, "yes" alone is not enough, so that a video
cannot allow anything: say "Axon, yes". The question shows which one it needs. Somebody else in a quiet room can still say
yes for you, so mute the microphone if that matters.

**Change your mind halfway.** "Axon, stop" ends the task. "Axon, actually do that in the sandbox" stops it and starts the
same request there, and tells you what was already done, because that is not undone. "Стоп", "да" and "нет" work too.

**Dictation** types what you say straight into the app you are in, without the language model. Say "Axon, start dictation"
and end with "stop dictation", or press Option-Command-D.

**Point instead of describing.** Select some text or some files in Finder, or put the mouse on something, and say "Axon, fix
the grammar in this", "Axon, zip these and put them in the sandbox" or "Axon, what's this error?" Axon looks at the selection
and the pointer when it hears its name. It uses them only if you say a word like "this" or "these", and forgets them after the
request. It never reads password fields.

## Sound triggers

"Axon, if I snap my fingers, open Safari." From then on a snap is enough, without the name. Axon listens with the sound
classifier that is part of macOS, on your Mac. It knows about 300 sounds, such as clapping, a knock, a whistle, a doorbell
or a dog. If it does not know yours, it says so and names similar ones.

- **Any request works**, also one that names a sandbox. "Do this" means the request before.
- **By voice:** "list my sound triggers", "turn off the snap trigger", "turn the sound triggers on", "forget the snap
  trigger". Saying a new request for the same sound replaces the old one. The menu does the same.
- **A sound proves less than a voice.** Everything that asks first still asks, a sound never answers a question or
  interrupts a task, and resetting a sandbox asks too. Muting the microphone also stops the triggers.
- **Sounds from your Mac do not count.** A snap that is also in a video or a song is ignored. Without the System Audio
  Recording permission, Axon ignores every trigger while an app uses the speakers.
- **It can be wrong.** Anybody's snap counts, and so can a similar noise. Do not tie a sound to something you would not want by
  accident.

**Type instead of talking** with Option-Space, a click on the cell at the top of the screen, or "Axon, let me type". Return
sends the request, Option-Return starts a new line and Escape closes the field, which grows with the text. The app you were in stays in front, so "this" still means what you selected
there. The menu offers other shortcuts, and `defaults write dev.axon.app TypeShortcut "ctrl+shift+k"` sets any other.

**Axon talks back.** It speaks a short version of its answer when you asked by voice. Requests you type are answered on the
screen. Say "read it aloud" to hear more, also as the last step of a task: "Axon, look up tomorrow's weather and read it
aloud". That works with spoken answers switched off too.

- It uses the voices that come with macOS, on your Mac, and picks one for the language of the text. You can download better
  ones in System Settings, Accessibility, Read & Speak (called Spoken Content in older versions).
- "Axon, stop", "Axon, be quiet", a new request, *Stop speaking* in the menu and Command-Shift-Escape cut it off at once.
- It does not take orders from its own voice. A question waits until Axon is silent, and while it reads a text that contains
  its name, only "stop" and "be quiet" work.
- It leaves out what looks like a password, a key or a card number, and reads nothing aloud after a password manager was open.

**The cell shows what Axon is doing.** At rest only its edge hangs from the top of the screen. While Axon works, tendrils
hold glass panes with the request, the step, such as "Pressing 7 in Calculator", and the gist of its reasoning. Particles run
through them: cyan while it listens, violet while it thinks, green while it acts. They don't take the focus, and clicks go
through them, except on a long answer, which you can scroll, copy and close. For every step with the full reasoning, choose
"Show steps and reasoning" in the menu bar. "Play a demo of the overlay" shows every state. The overlay follows Reduce
Motion, Reduce Transparency, Increase Contrast and the light or dark appearance.

**Axon has its own pointer.** It moves to each element that Axon uses, while your cursor stays where it is. A few apps
accept only a real mouse click. For those your cursor jumps there and straight back.

![The overlay at rest, listening, taking a typed request, thinking, acting and with an answer](docs/overlay.jpg)

**It hears you over videos and music.** Axon subtracts what your Mac is playing from the microphone. The volume does not
change. Speech is turned into text on your Mac, also when it is not meant for Axon, and dropped unless it starts with
"Axon". Run `axon listen` to see what it hears.

**Eye tracking** marks where you are looking with a circle, using the camera. It is off until you switch it on in the menu, and
off again after a restart. The first time, you look at nine dots on each screen. A webcam only finds the area, not the exact
spot, so the ring gets larger the less exact it is. Pictures are measured in memory and dropped. The calibration, which holds
measurements of your eyes and head but no pictures, stays in `~/.axon/gaze.json`.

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

**Change the wake phrase** in the menu bar. Say the new phrase six times and read two sentences, and Axon learns it on your
Mac. You try it before it replaces the old one, and you can always go back to "Axon". Type "Axon" as the new phrase to
teach it your voice. English and Russian are tested. The recordings are never written to disk.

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
ollama pull qwen3.5:9b
./setup.sh              # speech models and ONNX Runtime, about 700 MB
menubar/build-app.sh    # makes menubar/dist/Axon.app
```

Move `Axon.app` to Applications and open it. macOS asks for the Microphone, for System Audio Recording (to remove the
Mac's own sound), and for Accessibility. Quit Axon and open it again once all are allowed. For windows that describe nothing to screen readers, also add Axon under System Settings, Privacy &
Security, Screen Recording. The app is signed only for this Mac, so a rebuilt copy needs the permissions again.

Open Ollama too. When Axon first starts, it shows the size of its models, about 12 GB in all, and asks before it downloads
them. The menu bar shows the progress. You can pause in the settings at any time, and Axon goes on where it stopped, also after
a lost connection or a restart. Every file is checked before it is used, and Ollama checks its own. Models that are already in
Ollama are used as they are.

A new version of Axon can bring newer models. Axon keeps using the old ones while those download, tries each new one, and then
deletes the one it replaces. It only deletes models that it downloaded itself.
For the command line:

```bash
ln -s /Applications/Axon.app/Contents/Helpers/axon /usr/local/bin/axon
axon --target vm "Use the Calculator to work out 61 times 3"
```

### For coding agents (optional)

`axon mcp` gives Claude Code, OpenCode, Cursor or another MCP client Axon's tools: read an app's accessibility tree, click,
type, and take a screenshot when asked. The client brings its own model, so this needs no Ollama, speech models or microphone.
If that is all you want, skip the steps above, run `menubar/build-app.sh --no-voice`, and move `Axon.app` to Applications.

```bash
claude mcp add axon -- /Applications/Axon.app/Contents/Helpers/axon mcp
opencode mcp add axon -- /Applications/Axon.app/Contents/Helpers/axon mcp
```

For Cursor, put this in `~/.cursor/mcp.json`:

```json
{ "mcpServers": { "axon": { "type": "stdio", "command": "/Applications/Axon.app/Contents/Helpers/axon", "args": ["mcp"] } } }
```

- It starts in the macOS sandbox, which needs `axon vm init` (below). Add `--target linux` after `mcp` for the Linux one.
- To use your own Mac, the agent has to ask. The question appears on your screen in Axon, and the client cannot answer it.
  Risky steps there ask again, and shell commands run only in a sandbox.
- The first call opens Axon, and Axon does the work. So macOS asks for permissions for Axon, not for your editor.
- One agent works at a time, and your own requests to Axon come first. After Command-Shift-Escape it asks before it goes on.

### Apple's model instead of Ollama

On macOS 27 with Apple Intelligence switched on, Axon can use the model built into macOS, for text and for screenshots.
Choose it in the menu bar under Model, or set `AXON_MODEL=apple`. Nothing has to be downloaded for Axon.

This is experimental, and Ollama stays the default. Apple's model is good at opening apps, writing text and short commands. It
often gets sums and longer tasks wrong, and sometimes does more than you asked.

It holds 8,192 tokens at once, so Axon cuts long screens and drops old steps. Apple's safety filter can refuse harmless
requests. Russian is not on Apple's list of supported languages.

### Sandboxes (optional)

```bash
brew install openai/tools/tart
axon vm init            # macOS, about 40 GB on disk
axon vm init --linux    # Linux, about 6 GB on disk
```

Both come with Chrome, and links in the Linux sandbox open in it. An image built by an older Axon has none. To use websites, build it
again with `--force`, then run `axon vm reset` (with `--linux` for Linux) to start from the new image. The reset wipes the sandbox.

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

### Finder (optional)

Some windows show things that they do not describe to screen readers, such as drawings and games. Axon finds these in a
picture of the window, normally with the same model as everything else, which takes one to two seconds. A small model
made for this needs about half of that. It uses about 2 GB of disk and memory, and runs in a process of its own. As
published, it points somewhere even when the thing is not in the window.

[finder/convert.py](finder/convert.py) says how to get it into `~/.axon/finder`. It runs in `llama-server`, which comes
with the Ollama app.

### Hidden display (optional)

Install [cua-driver](https://github.com/trycua/cua) as `/Applications/CuaDriver.app`, then:

```bash
/Applications/CuaDriver.app/Contents/MacOS/cua-driver telemetry disable
/Applications/CuaDriver.app/Contents/MacOS/cua-driver permissions grant
```

## Skills

A skill is a recording of what you clicked, chose and typed, kept by name: the app, the menu path, the button's role and
title. Positions on the screen are not used. It works on this screen and in the macOS sandbox.

- **While it records**, a red line at the top of the screen says so. "Axon, done", *Finish recording* in the menu and
  Command-Shift-Escape all end it, and it ends by itself after 15 minutes. It needs no permission beyond Accessibility.
- **Never recorded:** password fields, fields named like a password or card number, and anything in terminals and password
  managers. A replay waits for you to type a password yourself.
- **Before it is saved**, you see every step. You can change the text, leave steps out, or press *Ask each time*
  for a text that differs, such as a file name.
- **Dates move along.** "Report – 24 Dec", recorded on 24 December, means the day of the replay.
- **When the screen does not match**, because a button is missing or a dialog says something else, the replay stops and the
  model goes on from there. It is told which steps are done, and nothing is pressed a second time without asking you.
- **Confirmations stay.** On your own desktop, a skill that sends or deletes something asks every time.

Drags cannot be recorded. Say "list my skills" or "forget how to export weekly reports", or use *Skills* in the menu.
Skills are JSON files in `~/.axon/skills`.

## Settings

*Settings…* in the menu bar opens a window with these pages:

| Page | |
| --- | --- |
| General | Whether Axon listens, and whether it shows its logo |
| Models | Which models Axon uses, what is downloaded, and pausing a download |
| Components | Installs Ollama, whisper.cpp, Tart and the sandboxes, after showing what it will do |
| Sandbox | When an idle sandbox is suspended, and the shared folder |
| Memories | What Axon remembers |
| Programs | The programs that Axon wrote and keeps: their code, how often they worked, and how long they stay |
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

**Programs** lists what Axon saved in `~/.axon/programs`. A program that was changed by anything but this page is blocked: it does
not run until you look at the change and take it over. *Edit* opens a copy in your editor. When you save it, the page shows the
difference, and only *Use this version* makes it count. This needs Axon's key in your Keychain. Without it, no program is saved
or used again.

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

You can also change settings by voice, by typing, or in the *Settings* submenu. These need no language model:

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

The `axon` command uses the same choices. These environment variables count more than the window:

| Name | Default | |
| --- | --- | --- |
| `AXON_MODEL` | `qwen3.5:9b` | `apple` is the model built into macOS 27, or any Ollama model that can call tools |
| `AXON_SPEECH` | `whisper` | `apple` uses the recognizer in macOS 26 and later, see below |
| `AXON_THINK` | `0` | `1` lets the model think before each step, which is much slower and did not get more tasks right |
| `AXON_VISION_MODEL` | `qwen3.5:9b` | Looks at windows that describe nothing to screen readers |
| `AXON_CODE_MODEL` | the same as `AXON_MODEL` | Writes programs. It must understand pictures |
| `AXON_CODE_THINK` | `0` | `1` lets that model think before it writes |
| `AXON_PROGRAM_DAYS` | `7` | A program is deleted when it was not used for this long |
| `AXON_FINDER` | `~/.axon/finder` | The folder with the small model that finds things in pictures |
| `AXON_LLAMA_SERVER` | the one in the Ollama app, or Homebrew's | Runs that model |
| `AXON_TRACE` | `1` | `0` records no requests |
| `AXON_TRACE_DAYS` | `14` | How long they are kept |
| `AXON_TRACE_ENCRYPT` | `0` | `1` encrypts them, once the key was made on the Debug page |
| `AXON_TRACE_MB` | `1000` | How much space they may take |
| `AXON_MEMORIES` | `1` | `0` keeps and uses no memories |
| `AXON_IDLE_MINUTES` | `10` | Used until you choose a time in the settings. `0` never suspends a sandbox |
| `AXON_WORKSPACE` | `~/axon-workspace` | The shared folder |

**Apple's speech recognition.** `defaults write dev.axon.app Speech apple` replaces whisper with the recognizer in macOS
26 and later, from the next start. It answers sooner and needs far less memory. But it reads only the language your Mac
is set to, does not know as many languages, and hears strongly accented English less well. Where it does not work, Axon
uses whisper. `axon listen` shows what either one hears, for example with `AXON_SPEECH=apple axon listen`.

`defaults write dev.axon.app Listen -bool false` keeps the microphone off.
## Develop

| Folder | |
| --- | --- |
| `daemon/` | Reads and operates the screen. An MCP server, also used inside the macOS sandbox |
| `engine/` | The agent loop, speech, sandboxes, and the `axon` command |
| `finder/` | Converts the small model that finds things in pictures |
| `menubar/` | The app, the overlay, Peek, and the Linux windows |
| `wakeword/` | Trains the "Axon" wake word that comes with the app. New phrases are trained by `engine/` |

```bash
./test.sh engine        # unit tests, also for daemon and menubar
AXON_GUEST_TESTS=1 AXON_CUA_ARCHIVE=cua-driver-rs-0.86.0-darwin-arm64.tar.gz ./test.sh engine --filter AxonGuestTests
AXON_TEST_BROWSER=/path/to/chromium ./test.sh engine --filter PageTests    # web pages, without a sandbox or a window
```

`AXON_SITES=1` adds real, heavy websites to the browser tests. Some of them block automated browsers, and the test then
reports them as blocked.

The guest tests click, type and run real tasks inside virtual machines, never on your own desktop.

## License

[MIT](LICENSE). The wake word files are for non-commercial use only, see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
