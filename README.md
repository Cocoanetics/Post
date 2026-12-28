<p align="center">
  <img src="Documentation/Post_Logo.png" alt="Post Logo" width="400"/>
</p>

# Post 🏤

**A local mail daemon, MCP server, and CLI — built entirely in Swift.**

📖 **[Read the announcement →](https://www.cocoanetics.com/2026/02/post/)**

Post pulls together [SwiftMail](https://github.com/Cocoanetics/SwiftMail), [SwiftMCP](https://github.com/Cocoanetics/SwiftMCP), and [SwiftText](https://github.com/Cocoanetics/SwiftText) to give you a persistent, local-first email system that keeps tabs on multiple mailboxes across multiple IMAP servers.

## Architecture

Post is three things in one package, all in one `post` binary:

### `post daemon` — The Daemon
A lightweight process that maintains persistent IMAP connections to all your configured mail servers. Optionally, it can use IMAP IDLE on any mailbox (INBOX, Sent, a custom folder, etc.) to get instant push notifications when messages arrive or change. When a change is detected, it can trigger a custom command — a shell script, a webhook call, whatever you need.

Run it with `post daemon start` (or `post daemon run` in the foreground, for launchd or systemd). `postd`, the daemon's former executable, is now an alias for `post daemon`: Homebrew installs it as a symlink, so `postd start` and existing Launch Agents keep working.

### MCP Server
The daemon doubles as an [MCP](https://modelcontextprotocol.io) (Model Context Protocol) server, exposing your email to AI agents. Agents can list servers, search messages, fetch content, download attachments, move/copy/flag messages, draft emails, and more — all through a standardized tool interface.

### `post` — The CLI
A fast command-line client for searching, reading, downloading, and managing email. Communicates with the running daemon over a local Unix socket (`~/.post/postd.sock` by default) — no separate IMAP connections needed.

```bash
post list --server work --limit 10
post fetch 12199 --server work
post fetch 12198,12199 --eml --output ./backup/
post search --from "amazon" --since 2025-01-01
post move 12345 Archive
post attachment 12199 --output ./downloads/
post attachment 12199 --cid "image-content-id"
post draft --to colleague@example.com --subject "Update" --body email.md
```

📖 **[Full CLI User Guide →](Documentation/CLI.md)**

## How It Works

```
┌─────────────┐                         ┌──────────────────┐
│  post CLI   │◄── Unix socket ────────►│                  │
└─────────────┘                         │                  │──── IMAP IDLE ──► Mail Server 1
                                        │  post daemon     │──── IMAP IDLE ──► Mail Server 2
┌─────────────┐                         │                  │──── IMAP IDLE ──► Mail Server 3
│  AI Agents  │◄── MCP (TCP, HTTP) ────►│                  │
└─────────────┘                         └──────────────────┘
```

The daemon holds all IMAP connections. Both the CLI and AI agents talk to the daemon — never directly to mail servers. This means:

- **Single connection pool** — no duplicate IMAP sessions
- **Local-only by default** — daemon accepts connections from localhost only (secure by default)
- **No discovery needed** — the CLI reaches the daemon over a Unix socket only you can open, on macOS and Linux; on macOS it falls back to Bonjour when no socket answers
- **Always up-to-date** — IDLE keeps mailbox state fresh
- **Trigger scripts** — run custom commands when new mail arrives

## Key Features

### 🔐 Secure Credential Storage
Store credentials directly in config (simple) or in the secret store (recommended): the login Keychain on macOS, an encrypted file on Linux — credentials never leave your machine. Only the daemon reads and writes the secret store; `post credential …` and `post api-key …` ask the running daemon over its local socket. See [Post on Linux](Documentation/Linux.md).

Already have passwords in `~/.post.json`? `post credential import` moves them into the secret store and removes them from the file, keeping a `~/.post.json.bak` (see [Moving passwords out of `~/.post.json`](Documentation/Daemon.md#moving-passwords-out-of-postjson)).

### 📝 Markdown Email Drafts
Draft rich HTML emails from plain markdown files. Post handles the conversion and creates drafts in your mail client, ready to review and send.

```bash
post draft --to team@company.com \
  --subject "Weekly Update" \
  --body weekly-update.md
```

### 🔑 Multi-Agent Access Control
Create scoped API keys that limit which agents can access which mail servers. Perfect for sandboxed agents or multi-tenant scenarios.

```bash
post api-key create --servers work     # Work-only token
post api-key create --servers personal # Personal-only token
```

### ⚡ IMAP IDLE Push Notifications
Get instant notifications when mail arrives. Perfect for automation workflows like invoice processing, newsletter archival, or notification routing.

### 📬 Mail Room Automation
Combine IDLE with handler scripts to build a "mail room" that automatically sorts incoming mail:
- Newsletters → Archived as markdown
- Service notifications → Organized by sender
- Spam → Filtered with AI (sandboxed, no access to personal data)
- Personal mail → Stays in inbox for your attention

**Goal:** Inbox Zero through intelligent, automated triage.

## Getting Started

### Requirements
- macOS 15.0+, or Linux (x86_64 or aarch64)
- Swift 6.4+ (Xcode 27.1+) to build from source. `brew install cocoanetics/tap/post` installs a signed universal binary on macOS, and a fully static binary on Linux, and needs neither.

CI builds on macOS with Swift 6.4 and on Linux with the pinned `swift:6.4.2-jammy` image. Release builds publish the macOS zip and static `post-<version>-linux-x86_64.tar.gz` / `post-<version>-linux-aarch64.tar.gz` archives; see [Scripts/README.md](Scripts/README.md).

### Build & Run

```bash
# Build
swift build

# Optional: create config (servers with a stored login are picked up without it)
echo '{ "servers": { "personal": {} } }' > ~/.post.json

# Start the daemon: it alone keeps the secrets, so it runs first
post daemon start

# Add credentials to the daemon's secret store (Keychain on macOS)
post credential set --server personal --host imap.gmail.com --port 993

# Optional: a separate SMTP login for sending
post credential set --server personal --protocol smtp --host smtp.gmail.com

# Passwords already in ~/.post.json? Move them into the secret store
post credential import
```

Managing credentials and API keys needs the running daemon. The daemon accepts these requests
only over its local Unix socket, from its own user, root or a configured `adminGroup` — never
over TCP/Bonjour or HTTP, whatever API key is sent. Scoped API keys restrict agents that connect
over TCP or HTTP (remote agents, containers); a process running as your own user is trusted as
you, like any other program you run. See [Managing API keys and credentials](Documentation/Daemon.md#managing-api-keys-and-credentials).

📖 **[Daemon Setup & Configuration →](Documentation/Daemon.md)** — configuration options, IMAP IDLE, Launch Agent setup, credential management

**Breaking change — draft attachments:** file paths and globs passed to `--attach`
(or MCP `createDraft.attachments`) refer to files on the **daemon host**. Run `post`
on that host over its Unix socket as the daemon owner or root. This also applies
to files used by inline Markdown `attachment:` links and images. TCP/Bonjour and
HTTP/HTTPS refuse attachment paths, regardless of API or admin key; a trusted TLS
proxy does not change this. Admin-group membership alone does not grant file access.
Drafts without attachment paths keep working over remote transports. Move the files
and the drafting command to the daemon host and configure its socket before retrying.
Use absolute attachment paths readable by the daemon and visible in its sandbox.
Relative paths/globs and an unexpanded `~` use the daemon's working directory/home.
A root CLI does not override the daemon's filesystem access. See the
[Linux staging example](Documentation/Linux.md#draft-attachments-on-linux).

See [socket and service-group setup](Documentation/Daemon.md#admingroup) and
[draft examples](Documentation/CLI.md#post-draft--create-a-draft).

## Dependencies

| Package | Purpose |
|---------|---------|
| [SwiftMail](https://github.com/Cocoanetics/SwiftMail) | IMAP/SMTP client library |
| [SwiftMCP](https://github.com/Cocoanetics/SwiftMCP) | Model Context Protocol server framework |
| [SwiftText](https://github.com/Cocoanetics/SwiftText) | HTML/PDF/DOCX to markdown conversion |
| [swift-argument-parser](https://github.com/apple/swift-argument-parser) | CLI argument parsing |
| [swift-log](https://github.com/apple/swift-log) | Structured logging |

## Agent Skill

[Skills/post](Skills/post) is the OpenClaw skill for Post (`clawhub install post`).
It ships with Post's releases and carries Post's version.

## Related Projects

- **[mail-room](https://github.com/Cocoanetics/mail-room-skill)** — OpenClaw skill for automated email sorting and archival
- **[Agent Skills](https://agentskills.io/)** — Standard for building reusable AI agent tools
- **[OpenClaw](https://openclaw.ai)** — Agentic platform that inspired Post's design

## Roadmap

- **Identity-based access control** — assign different identities to different agents, restricting which mailboxes and servers each agent can see
- **Permission levels** — fine-grained access tiers:
  - Read-only
  - Archive-only
  - Allow trash/delete
  - Allow creating drafts
  - Allow sending
- **Multi-agent isolation** — ensure agents only see what they're supposed to see

## License

MIT — see [LICENSE](LICENSE) for details.

---

Built with ❤️ by [Oliver Drobnik](https://www.cocoanetics.com) • [Blog](https://www.cocoanetics.com/2026/02/post/) • [GitHub](https://github.com/Cocoanetics/Post)
