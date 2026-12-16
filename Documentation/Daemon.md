# Post Daemon (`post daemon`) Setup & Usage

The Post daemon is the heart of Post. It maintains persistent IMAP connections to your mail servers, serves as an MCP server for AI agents, and provides the backend for the `post` CLI.

## Quick Start

```bash
# 1. Build
swift build -c release

# 2. Configure a server
post credential set --server mymail --host imap.example.com --port 993 --username you@example.com

# 3. Create config
echo '{ "servers": { "mymail": {} } }' > ~/.post.json

# 4. Start the daemon
post daemon start
```

## Commands

```bash
post daemon start   # Start in background
post daemon run     # Run in foreground (for debugging, Launch Agents or systemd)
post daemon stop    # Stop the daemon (sends SIGTERM, waits for clean shutdown)
post daemon status  # Check if the daemon is running, and show its socket
post daemon reload  # Reload configuration without restart (sends SIGHUP)
```

`post daemon start --foreground` is the same as `post daemon run`.

`postd` is an alias: the same binary, started under that name (Homebrew installs it as a symlink to `post`), takes the daemon's commands directly — `postd start`, `postd stop`, `postd reload`, `postd status`, `postd run` — and a bare `postd` starts the daemon in the background, as before. Existing Launch Agents that run `postd start --foreground` keep working. In `ps` and Activity Monitor both the daemon and the CLI show as `post`; they differ by their arguments.

The daemon writes its PID to `~/.post.pid` for lifecycle management.

## Configuration

The daemon reads `~/.post.json` on startup. The file defines which mail servers to connect to and how.

### Minimal Configuration

```json
{
  "servers": {
    "work": {},
    "personal": {}
  }
}
```

Each key is a **server ID** — a short name you'll use with `--server` in the CLI. Credentials are resolved from the secret store (see [Credentials](#credentials)).

### Full Configuration

```json
{
  "servers": {
    "work": {
      "idle": true,
      "idleMailbox": "INBOX",
      "command": "/usr/local/bin/notify-new-mail.sh"
    },
    "gmail": {
      "idle": true,
      "idleMailbox": "[Gmail]/All Mail"
    },
    "archive": {
      "idle": false
    }
  },
  "httpPort": 8025
}
```

### Server Options

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `idle` | `Bool` | `false` | Enable IMAP IDLE for real-time notifications |
| `idleMailbox` | `String` | `"INBOX"` | Mailbox to watch — can be any folder |
| `command` | `String` | — | Command to run when changes are detected in the watched mailbox |
| `credentials` | `Object` | — | Inline credentials (see below) — the secret store is preferred |

### Daemon Options

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `httpPort` | `Int` | — | Enable HTTP+SSE transport on this port (in addition to the socket and Bonjour) |
| `socketPath` | `String` | see [Unix socket](#unix-socket-always-on) | Where the daemon's Unix socket lives; an absolute path or one starting with `~/` |

## IMAP Connections

Per server the daemon keeps:

- **One primary connection** for listing, fetching, moving, flagging, drafts and everything else. It runs one request at a time: IMAP keeps the selected mailbox per connection, so a request selects its mailbox and finishes its commands before the next request may select another.
- **Up to two extra connections** for searches, counts and raw `.eml` downloads (`post search`, `post fetch --eml`). Each is leased to one request at a time, so these can run while the primary connection is busy. They open on first use; one-at-a-time use only ever opens the first. If the server refuses an extra connection, the request runs on the primary connection instead.
- **IDLE connections** for watched mailboxes (see below).

Concurrent requests are safe: each returns the same result it would return on its own.

## IMAP IDLE

IDLE is optional and can be enabled per server. When enabled, the daemon maintains a dedicated IMAP connection that listens for real-time mailbox changes — no polling needed.

### How it works

1. The daemon opens a separate IDLE connection (independent of the main connection pool)
2. The IMAP server pushes notifications when the mailbox state changes (new messages, flag changes, expunges)
3. If a `command` is configured, it's executed on each change

### Watching different folders

IDLE isn't limited to INBOX. You can watch any mailbox:

```json
{
  "servers": {
    "work": {
      "idle": true,
      "idleMailbox": "Projects/Active"
    }
  }
}
```

### Trigger commands

The `command` field specifies a script or binary to run when the watched mailbox changes:

```json
{
  "servers": {
    "work": {
      "idle": true,
      "idleMailbox": "INBOX",
      "command": "/path/to/process-email.sh"
    }
  }
}
```

This is useful for:
- Sending desktop notifications
- Triggering AI agents to process new mail
- Running custom filtering or forwarding scripts
- Webhook calls to external services

## Credentials

Credentials are resolved in this order:

1. **The secret store** (preferred) — the login Keychain on macOS, an encrypted file on Linux (see [Post on Linux](Linux.md))
2. **Inline credentials** in `~/.post.json`
3. Error if neither is found

### Secret store (recommended)

```bash
# Store credentials
post credential set --server work \
  --host imap.company.com \
  --port 993 \
  --username you@company.com

# Store a separate SMTP login for sending (default port 465)
post credential set --server work --protocol smtp --host smtp.company.com

# Implicit TLS on a non-standard port
post credential set --server work --protocol smtp --host smtp.company.com --port 2465 --security tls

# List stored credentials (both kinds; filter with --protocol imap|smtp)
post credential list

# Remove only the SMTP credentials
post credential delete --server work --protocol smtp

# Remove credentials
post credential delete --server work
```

`--protocol imap|smtp` (default `imap`) selects which login is stored. For SMTP, missing host, port and username fall back to the server's `smtp.credentials` in `~/.post.json`, then to its IMAP host and username; you are prompted only for what is still missing.

`--security tls|starttls` is stored with the credential. When omitted, the mode follows the port: IMAP 993 and SMTP 465 use implicit TLS, anything else uses STARTTLS.

The password is prompted interactively (or pass `--password` for scripted setup). Credentials are stored in the login Keychain on macOS and in the encrypted secret store on Linux.

### Inline credentials

For testing, credentials can be specified directly in the config:

```json
{
  "servers": {
    "dev": {
      "credentials": {
        "host": "imap.example.com",
        "port": 993,
        "username": "user@example.com",
        "password": "secret",
        "security": "tls"
      }
    }
  }
}
```

`security` is optional (`"tls"` or `"starttls"`) and is accepted in `credentials` and `smtp.credentials`; without it the mode follows the port.

⚠️ Inline passwords are stored in plain text. Use the secret store for production setups.

## Transports

The daemon exposes its MCP server through up to three transports. They all serve the same tools.

### Unix socket (always on)

The `post` CLI talks to the daemon over a Unix-domain socket on the same machine, on macOS and on Linux. The socket file has mode `0600`, so only the user the daemon runs as (and root) can connect, and the daemon learns each caller's user ID from the kernel. The CLI tries the socket first; on macOS it falls back to Bonjour (below) only when no socket answers.

The socket path, in this order:

1. `socketPath` in `~/.post.json`, e.g. `"socketPath": "/run/post/postd.sock"` for a system service;
2. on Linux, `$XDG_RUNTIME_DIR/post/postd.sock` when `XDG_RUNTIME_DIR` is set (a login session's `/run/user/<uid>`);
3. `~/.post/postd.sock`.

The daemon and the CLI work the path out the same way, so they agree as long as they run as the same user with the same `~/.post.json` and environment. The daemon creates the socket's folder with mode `0700` if it does not exist, replaces a socket left behind by a crashed daemon, and removes the socket when it stops. `post daemon status` shows the path. A socket path may be at most 103 bytes long on macOS and 107 on Linux; the daemon refuses to start with a longer one and says so. A changed `socketPath` takes effect when the daemon restarts, not on `reload`.

API keys are checked on the socket as on every other transport.

### Bonjour + TCP (macOS)

On macOS the daemon also advertises itself via Bonjour on the local network, for other MCP clients and for a `post` CLI that finds no socket. Linux has no Bonjour transport; use the socket for the CLI and `httpPort` for other clients.

### HTTP + SSE (optional)

Enable with `httpPort` in the config. Useful for:
- Remote AI agents that can't use Bonjour
- Development/debugging with standard HTTP tools
- Network setups where Bonjour isn't available

```json
{
  "httpPort": 8025
}
```

The SSE endpoint is available at `http://<hostname>:<port>/sse`.

## Linux (systemd)

On Linux, run the daemon as a dedicated `post` user with the sample unit [`postd.service`](postd.service). [Post on Linux](Linux.md) covers the setup, where secrets are kept and how well they are protected.

## Launch Agent

To start the daemon automatically on login, create a Launch Agent:

### Setup

1. Build a release binary:
   ```bash
   swift build -c release
   ```

2. Create `~/Library/LaunchAgents/com.cocoanetics.postd.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.cocoanetics.postd</string>
    <key>ProgramArguments</key>
    <array>
        <string>/path/to/Post/.build/release/post</string>
        <string>daemon</string>
        <string>run</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardErrorPath</key>
    <string>/tmp/postd.log</string>
</dict>
</plist>
```

> **Note:** Use `daemon run` with Launch Agents — launchd manages the process lifecycle, so the daemon should not background itself. A Launch Agent that runs `postd start --foreground` keeps working wherever `postd` is a symlink to `post`.

3. Load the agent:
   ```bash
   launchctl load ~/Library/LaunchAgents/com.cocoanetics.postd.plist
   ```

### Management

```bash
# Check if running
launchctl list | grep postd

# Stop
launchctl unload ~/Library/LaunchAgents/com.cocoanetics.postd.plist

# Restart (unload + load)
launchctl unload ~/Library/LaunchAgents/com.cocoanetics.postd.plist
launchctl load ~/Library/LaunchAgents/com.cocoanetics.postd.plist

# View logs
tail -f /tmp/postd.log
```

## Files

| Path | Description |
|------|-------------|
| `~/.post.json` | Configuration file |
| `~/.post.pid` | PID file (created when daemon is running) |
| `~/.post/postd.sock` | The daemon's Unix socket, unless `socketPath` or (on Linux) `$XDG_RUNTIME_DIR` puts it elsewhere (see [Unix socket](#unix-socket-always-on)) |
| `~/.local/share/post/` | Linux only: encrypted secret store and its key (see [Post on Linux](Linux.md)) |
