<p align="center">
  English | <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="docs/images/icon.png" width="120" alt="Convoy">
</p>

<h1 align="center">Convoy</h1>

<p align="center">
  <b>One window for all your AI coding agents.</b>
</p>

<p align="center">
  Read and reply to your Claude desktop, Codex, and Antigravity sessions in one place, without switching between apps.<br>
  Track each project's goals and progress automatically, so several agents working in parallel never lose focus.
</p>

<p align="center">
  <a href="https://github.com/attitudechunfeng/convoy/releases/latest"><b>Download</b></a> ·
  <a href="#install">Install</a> ·
  <a href="#faq">FAQ</a> ·
  <a href="docs/DEVELOPMENT.md">Developer notes (Chinese)</a>
</p>

<p align="center">
  <a href="https://github.com/attitudechunfeng/convoy/releases/latest"><img src="https://img.shields.io/github/v/release/attitudechunfeng/convoy?label=release" alt="release"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-black?logo=apple" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Apple%20Silicon%20%7C%20Intel-universal-blue" alt="Apple Silicon and Intel">
  <a href="https://github.com/attitudechunfeng/convoy/releases"><img src="https://img.shields.io/github/downloads/attitudechunfeng/convoy/total?label=downloads" alt="downloads"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-green" alt="license Apache-2.0"></a>
</p>

![Convoy demo: sessions from three apps in one list, replying, answering a question card, and the project board](docs/images/en/demo.gif)

> Formerly **AgentDock**. Available in English and Simplified Chinese. Switch on the welcome page; Chinese is the default.

## Why Convoy

More and more work now runs on several agents at once: Claude writes the code, Codex runs the experiments, Gemini reviews the plan. But each lives in its own app. You switch to one to check for a reply, to another to approve an action, then back again. Every switch breaks your focus, and with several projects going at once it gets messy fast.

Convoy fixes exactly that: **it brings all your agent apps into one window.** Read and reply there, and let the project board tie each project's goals and progress together.

## Highlights

**🔌 Works with the agents you already use**
Install it, open it, done. Convoy finds the Claude desktop app, Codex, and Antigravity on your Mac and lists your existing sessions and history right away. No API keys, no migrating sessions, no switching tools. The original apps keep working exactly as before.

**🗂 Every agent in one window**
Sessions from all three apps share one list, grouped by time, folder, or project. See at a glance which ones have new replies, which are still running, and which are waiting for your approval. Read status stays in sync with the original apps in both directions.

**💬 Reply without switching windows**
Send messages, answer an agent's multiple-choice questions, approve actions, and change models and permissions, all from Convoy. The original apps keep working in the background. Messages you send while a session is running are queued and go out when it stops.

**🎯 Project board: parallel agents, one clear focus**
Sessions are grouped into projects automatically. After each reply, Convoy summarizes the overall goal, the progress of each workstream, decisions waiting on you, and approaches proven to work or not. You set the goals and workstreams; the model only updates progress, and suggests changes for you to accept. You can also have the board fed into your sessions automatically, so agents align with the goal before they start.

**📱 Manage it from your phone (early access)**
Read, reply, approve, and stop sessions from your iPhone, with notifications when a task finishes or needs your approval. It runs over plain HTTPS, with no UDP or peer-to-peer connections, so it stays up behind proxies and office networks; it resumes after drops without losing messages. Everything is end-to-end encrypted, so the relay server can't read it. See [Phone remote](#phone-remote-early-access) below.

**🔒 Leaves your tools alone, keeps your data on your Mac**
Convoy reads the session records the apps already keep on your Mac, and acts through macOS Accessibility and the apps' own local interfaces. No account, and by default nothing goes online. Only when you turn on phone remote does content leave your Mac, end-to-end encrypted, through a relay to your phone.

**⚡️ Lightweight**
It only refreshes when something changes, using under 1% CPU in the background. Closing the window keeps it syncing in the background.

| What you're doing | Original apps only | With Convoy |
|---|---|---|
| Checking which agent replied | Open each app and look | One list, unread on top |
| Replying to a session | Switch apps, find the session | Reply right here |
| An agent asks you to pick an option | Keep watching that app | Shown as a card, one click |
| Remembering where each project stands | Scroll back, rely on memory | The project board sums it up |
| Giving a new session the background | Explain it all again | The board is passed in automatically |
| An agent needs approval while you're out | You find out back at your desk | Your phone buzzes; approve right there |

**Compared with other multi-agent tools**, Convoy doesn't set up a separate environment:

| | Typical integration tools | Convoy |
|---|---|---|
| Before you start | Enter API keys, configure models, reconnect every agent | Just open it; it finds the apps you already have |
| Existing sessions | Stay in the original apps, out of view | All listed, pick up where you left off |
| Subscriptions and usage | Often billed separately via API | Uses your existing Claude, Codex, and Antigravity plans |
| Original apps | Replaced by a new interface | Keep using them; state stays in sync |

## Project board

![Project board](docs/images/en/project.png)

Each project gets one page. At the top are the overall goal and current status, then **things that need you** (decisions waiting on you and the model's suggestions). Below that, each workstream has a card whose colored bar shows its state (in progress, blocked, waiting on you, done). Expand a card to see its verified findings (with evidence), next steps, and history. Everything is editable; after editing, click "Refresh with my N edits" and the model reorganizes the board your way.

![Board overview](docs/images/en/board.png)

## Phone remote (early access)

Use Convoy on your iPhone: the session list, full conversations, sending messages, answering questions, approving actions, and stopping tasks. You get a notification when a task finishes or is waiting for your approval or answer; tap it to open that session.

**How it differs from the apps' own phone remotes**: your Mac and phone each connect only to one relay server over a plain HTTPS connection. No UDP and no peer-to-peer link, so it rarely drops behind proxies or office networks. After a network hiccup or coming back from the background, it picks up exactly where it left off and nothing you sent is lost. One phone app covers Claude, Codex, and Antigravity sessions together.

**Request access**: email **attitudechunfeng@gmail.com** with a line about who you are and how you'd use it. Once approved, you'll get a relay address and an invite code.

**Getting started** (Convoy 1.4 or later):

1. In Convoy, click the **phone icon** at the top of the sidebar, enter the relay address and invite code, and turn on phone remote.
2. Click "Get pairing code". Scan the QR code with the iPhone camera, open it in Safari, tap Share → "Add to Home Screen", then open Convoy from the Home Screen and enter the pairing code.
3. On the phone, tap ⋯ at the top right → "Turn on notifications". Notifications need iOS 16.4 or later.

**Security and access**

- Session content is encrypted with a key only your Mac and phone know (AES-256-GCM); the relay only passes ciphertext along. Notifications go straight from your Mac to Apple's push service.
- An invite code is for one person: it never expires and can be reused, but it binds to the first Mac that uses it and won't work on any other. If you switch computers, contact me to unbind it.
- A pairing code is valid for 10 minutes and works once; a paired phone stays paired. To cut off every phone, click "New key" on your Mac.
- Your Mac needs to be on with Convoy running. While phone remote is on, Convoy can keep the Mac from idle sleep (closing the lid still sleeps).

**Or run your own relay**: all you need is a server reachable from the internet (Debian or Ubuntu, with root and python3). No domain required:

```bash
CONVOY_LE_AGREE=1 remote/deploy.sh root@your-server
```

It installs the relay as a service, gets a Let's Encrypt certificate for the server's IP and renews it automatically (setting `CONVOY_LE_AGREE=1` means you accept the Let's Encrypt Subscriber Agreement), then prints the address and token to enter in Convoy. The Convoy connected with that token owns the relay and can issue invite codes, unbind Macs, and revoke access from the phone remote panel. Details are in the [developer notes](docs/DEVELOPMENT.md) (in Chinese).

## Install

1. Download `Convoy-x.x.dmg` from [Releases](https://github.com/attitudechunfeng/convoy/releases/latest), open it, and drag Convoy into Applications.
2. The first time you open it, macOS says it can't verify the developer (the app isn't notarized by Apple). In Applications, **right-click Convoy → Open**. If the dialog has no Open button, go to **System Settings → Privacy & Security** and click "Open Anyway". You only need to do this once.
3. Follow the first-launch guide (switch to English on its first page) to turn on Accessibility permission. You can skip it if you only want to read sessions; replying from Convoy needs it.

You need at least one of [Claude desktop](https://claude.ai/download), the Codex desktop app, or Antigravity installed and used at least once.

## Getting started

- **Read and reply**: click a session on the left to see the full conversation on the right. Type in the box at the bottom and press Return to send; the model and permission menus are next to it.
- **Turn on the board**: the grid button at the top of the sidebar opens the project board. Check "Auto-update after each reply" to start summarizing, or first click "Build board from the last 7 days".
- **Manage sessions**: right-click a session to rename, fork, pin, archive, delete, or move it to a project.
- **Closing isn't quitting**: the red button only hides the window and Convoy keeps syncing. Click the Dock icon to bring it back; ⌘Q quits.

<p align="center"><img src="docs/images/en/guide.png" width="760" alt="First-launch guide"></p>

## FAQ

**Will it use up my quota?**
Reading and replying to sessions costs nothing extra. Project board summaries call the Claude Code, Codex, or Gemini on your Mac (you choose which), using your own account's quota. This is off by default and only starts when you turn it on.

**Is my data safe?**
By default everything stays on your Mac and Convoy uploads nothing. Only when you turn on phone remote does session content go through a relay to your phone, end-to-end encrypted, so the relay (including the one I run) only sees ciphertext. Convoy's own data lives in `~/Library/Application Support/AgentDock` and `~/.agentdock` (folder names kept from its former name, AgentDock).

**Why does it need Accessibility permission?**
Messages to Antigravity and Codex go through their own command-line tools, but Claude has no interface for sending a message, and none of the apps offer one for things like switching models or permissions. For those, Convoy clicks the app's interface for you in the background. Reading sessions doesn't need this permission.

**What does "Share board with sessions" change?**
It's off by default. Turning it on adds one hook to the Claude Code and Codex settings, backing them up first. Turning it off removes the hook and leaves everything else untouched.

**How do I uninstall it?**
If you turned on "Share board with sessions", turn it off in the board first. Then drag Convoy to the Trash. To remove its data too, delete the two folders above.

## Build from source

```bash
./install.sh
```

This builds the app and installs it into Applications. See the [developer notes](docs/DEVELOPMENT.md) (in Chinese) for how it works, feature details, and debugging.

## License

Convoy is released under the [Apache License 2.0](LICENSE). It bundles [marked](https://github.com/markedjs/marked) (MIT License) for rendering Markdown.
