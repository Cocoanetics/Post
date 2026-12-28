# Post Daemon (`post daemon`) Setup & Usage

The Post daemon is the heart of Post. It maintains persistent IMAP connections to your mail servers, serves as an MCP server for AI agents, and provides the backend for the `post` CLI.

## Quick Start

```bash
# 1. Build
swift build -c release

# 2. Create config (optional: a server with a stored login is picked up without it)
echo '{ "servers": { "mymail": {} } }' > ~/.post.json

# 3. Start the daemon (it starts without any configured server too)
post daemon start

# 4. Store the server's login through the daemon
post credential set --server mymail --host imap.example.com --port 993 --username you@example.com
```

Only the daemon reads and writes the secret store, so `post credential …` and `post api-key …`
need it running (see [Managing API keys and credentials](#managing-api-keys-and-credentials)).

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
| `socketOwner` | `String` or UID integer | — | Management-command trust pin (`post credential`, `post api-key`, `post admin-key` only): expected daemon endpoint owner, a resolvable user name or UID 0–4294967294; set in each client configuration for a separate service user (see [adminGroup](#admingroup)) |
| `adminGroup` | `String` or `Int` | — | A group (name or ID) whose members may manage API keys and credentials over the socket; the socket is then created `0660` with this group (see [Managing API keys and credentials](#managing-api-keys-and-credentials)) |
| `remoteAdmin` | `Bool` | `false` | Require a valid key for every HTTP request, and let an admin key manage the daemon over HTTPS through a proxy in `trustedProxies` (see [Remote admin](#remote-admin)) |
| `trustedProxies` | `[String]` | `[]` | IP addresses or CIDR ranges of the TLS-terminating reverse proxies in front of `httpPort` (see [Remote admin](#remote-admin)) |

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

For sending, an `smtp.credentials` login in `~/.post.json` that has a password is used before the secret store; one without a password (after `post credential import`) is skipped.

Passwords in `~/.post.json` keep working, but `post credential import` moves them into the secret store (see [Moving passwords out of `~/.post.json`](#moving-passwords-out-of-postjson)). Until you do, the daemon logs a warning at start naming the servers, `post servers` and `post credential list` print a note to stderr, and `post credential list` shows those logins with the source `config file`.

### Secret store (recommended)

These commands ask the running daemon, which stores the login and uses it from the next
connection on: no reload needed. Without a daemon they say so and ask you to start it.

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

`--protocol imap|smtp` (default `imap`) selects which login is stored. For SMTP, missing host, port and username fall back to the server's `smtp.credentials` in `~/.post.json`, then to its stored IMAP host and username; the daemon works these out and you are prompted only for what is still missing. If `~/.post.json` lists servers, a new login must be for one of them (a typo guard); without a list any server ID goes, and a server with a stored IMAP login is configured from then on.

`--security tls|starttls` is stored with the credential. When omitted, the mode follows the port: IMAP 993 and SMTP 465 use implicit TLS, anything else uses STARTTLS.

The password is prompted interactively (or pass `--password` for scripted setup) and sent to the daemon over its socket. Credentials are stored in the login Keychain on macOS and in the encrypted secret store on Linux. `post credential list` shows hosts and usernames, never passwords or tokens.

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

### Moving passwords out of `~/.post.json`

```bash
post credential import                    # every server with a password in ~/.post.json
post credential import --server work      # only this one
post credential import --keep-config      # copy into the secret store, leave the file as it is
```

The daemon does the whole import, so the CLI never reads a password. For each server it copies the IMAP (`credentials`) and SMTP (`smtp.credentials`) login into the secret store and reads it back. Only then does it remove the `password` fields from `~/.post.json`, and it reports per server what happened:

- **moved** — the login was copied into the store and its password removed from the file;
- **already in the store** — the store has the same host and username, so the file's password is only removed. For IMAP the stored login was already the one in use. For SMTP the file's login is the one in use, so if the stored SMTP password login has a different port, connection mode or password, that is reported as a conflict instead (store the file's login with `post credential set --server <id> --protocol smtp`, which takes its values and password from the file, then import again). A stored OAuth authorization for the same account counts as stored: sending then uses it, on the port it was set up with;
- **conflict** — the store has a login with a different host or username. That server is left untouched, in the store and in the file.

Before the file is replaced, its previous contents are saved as `~/.post.json.bak` with the same permissions. That copy still holds the passwords: delete it once you have checked the result. The rewrite keeps every other setting, including keys Post does not know, and writes `command` paths without `\/`. If `~/.post.json` is a symlink (synced dotfiles), its target is written and the link stays. The file keeps its permissions, and it is replaced atomically.

**A file shared between machines:** run `post credential import --keep-config` on each machine, which fills that machine's store and leaves the file byte for byte as it was. Then run a plain `post credential import` once to strip the shared file.

⚠️ Releases before this one require `password` in every login of `~/.post.json`, so an older Post cannot load the file once a plain import has removed it. If any machine sharing the config file still runs an older Post (or you might downgrade), use `--keep-config` until every machine is updated.

A later release will stop reading passwords from `~/.post.json`; a server that still has one will then fail with an error naming `post credential import`.

## Managing API keys and credentials

The daemon is the only process that reads or writes secrets: API keys, IMAP/SMTP passwords and
OAuth tokens. `post api-key create|list|delete` and `post credential set|add-oauth|delete|list`
call management tools of the running daemon; the CLI prompts for passwords and runs the OAuth
browser sign-in itself, and sends only the result.

- **Immediate effect.** A new API key works on the very next request, and a deleted key is
  refused on the very next request. Creating the first key makes keys required for every MCP
  client at once. A stored or deleted login is used from the next connection on: the daemon
  rereads the configuration, closes that server's connections and restarts its IDLE watch.
- **Only over the socket.** The management tools are accepted only over the daemon's Unix
  socket, where the kernel reports the caller's user and group. They are refused over
  TCP/Bonjour and HTTP (and for in-process callers), whatever API key is sent; an API key never
  grants them, and they ignore any API key sent with them. The one exception, off by default, is
  [remote admin](#remote-admin) with an admin key over HTTPS.
- **Only for these callers.** Over the socket, the caller must be the daemon's own user, root,
  or, when `adminGroup` is set, a process whose effective group is that group.
- **Socket checks.** The daemon validates the whole directory route and endpoint before
  startup. The final directory must belong to root or the daemon owner and exclude group/world
  write. Management commands validate the route and endpoint before sending requests; see the owner pin
  and provisioning rules below.
- **Audit log.** Every management call is logged, admitted or refused: who made it, from where,
  and what it did, never a password, token or key. With [`remoteAdmin`](#remote-admin), the HTTP
  port refuses a request without a valid key before it knows which tool was asked for. That is
  logged too, with the client's address but without the tool: the first five a minute of each
  kind (no key, a wrong admin key, another wrong key), and the rest as a number. On macOS the lines stay on disk:
  `log show --last 7d --predicate 'subsystem == "com.cocoanetics.Post" AND category == "Audit"'`.
  On Linux they go to stderr with the daemon's other output (`journalctl -u postd`), under
  `com.cocoanetics.Post.Audit`.

### Trust model

Scoped API keys restrict callers that connect over TCP or HTTP: remote agents, containers,
anything that is not running as you on this machine. A process running as the daemon's own OS
user is trusted as that user, like any other tool that user runs: it can manage keys and
credentials over the socket. Scoped keys cannot contain a same-user process that has a shell,
and the socket does not pretend to. To keep an agent in its scope, run it as another user, in a
container, or on another machine, and give it a scoped key.

### `adminGroup`

```json
{ "adminGroup": "postadmin", "socketPath": "/run/post/postd.sock" }
```

With `adminGroup` (a group name or numeric ID), new socket directories belong to the
daemon's effective UID and configured GID with exact mode `0750`; the socket gets
`0660` with that GID, independent of umask. Without a group, new directories are
`0700` and the socket is `0600`. The daemon must be able to assign that group;
unknown groups and ownership/mode failures stop startup with operation/path/errno.
Existing directories are validated, never automatically repaired.

Every parent directory must be reachable by the group (group or other search
permission), owned by root or the daemon user, and protected against untrusted
mutation. A private `0700` service home blocks traversal: put the socket in a
separate runtime directory, keeping the secret store private. The final directory
must exclude group/world write even under a sticky parent. Arbitrary symlinks,
unsafe endpoints and mutation-granting Darwin ACLs are refused; extended Linux
POSIX/default ACLs are conservatively refused. ACL-only traversal is unsupported.

Each member sets **their own** `~/.post.json`:

```json
{ "socketPath": "/run/post/postd.sock", "socketOwner": "post" }
```

`socketOwner` pins the expected endpoint UID **only for `post credential`,
`post api-key` and `post admin-key`**. Mail commands, including `post draft` and
`post servers`, do not enforce this pin or the management route/endpoint-owner
checks; they may send API tokens and mail content to the configured socket.
Do not rely on `socketOwner` to protect mail-command connections.

For management commands, it accepts a resolvable user name,
a digit string, or a UID integer from 0 through 4294967294; invalid values fail
explicitly. With a pin the route may also belong to that service UID, and the
endpoint must belong exactly to it. Without a pin, management commands trust only
root or the caller's UID for the route and endpoint. The pin grants no daemon authorization
and does not change the UID under which the daemon runs. Management loads
`socketPath` and `socketOwner` from one verified configuration snapshot without
opening mail accounts or the secret store; unsafe or malformed configuration fails.

The kernel reports the caller's **effective GID** for management authorization.
Supplementary-only membership is insufficient, even when filesystem permissions
allow connection. On Linux, a member can use:

```bash
sg postadmin -c 'post api-key list'
sg postadmin -c 'post credential list'
```

Members do not need to sudo as the service user. Restart the daemon after changing
`socketPath`, `adminGroup`, or provisioning the directory route; reload is insufficient.
See [the systemd group setup](Linux.md#letting-an-admin-group-manage-keys-and-credentials).
This protects paths against untrusted writers, not against compromise of root,
the caller, the pinned service user, privileged mounts or filesystems that do not
enforce the checked permissions.

### Draft attachment paths

**Breaking change — draft attachments:** file paths and globs passed to `--attach`
(or MCP `createDraft.attachments`) refer to files on the **daemon host**. Run `post`
on that host over its Unix socket as the daemon owner or root. This also applies
to files used by inline Markdown `attachment:` links and images. TCP/Bonjour and
HTTP/HTTPS refuse attachment paths, regardless of API or admin key; a trusted TLS
proxy does not change this. Admin-group membership alone does not grant file access.
Drafts without attachment paths keep working over remote transports. Move the files
and the drafting command to the daemon host and configure its socket before retrying.

Use absolute attachment paths readable by the daemon's user and visible in its
sandbox. Relative paths and globs resolve from the daemon's working directory;
a `~` passed through to the daemon (for example, in a quoted argument) uses the
daemon user's home. They do not use the CLI's current directory or home. Shell
expansion can happen before Post receives an argument. Running the CLI as root
does not change the daemon's file permissions or sandbox. For the sample Linux
service, see [attachment staging](Linux.md#draft-attachments-on-linux).

This restriction is separate from management authorization and remote admin.
Normal mail scope and server restrictions still apply to socket drafts.

### Remote admin

Remote admin is for running Post as a server and managing its keys and logins from another
machine. It is off by default: `httpPort` alone never exposes management.

```json
{ "httpPort": 8025, "remoteAdmin": true, "trustedProxies": ["127.0.0.1", "::1"] }
```

- **An admin key, not an API key.** Managing over HTTPS takes an admin key as the bearer token;
  no API key grants it. `post admin-key create --label laptop` on the daemon's machine makes one
  and shows it once, since the daemon keeps only its hash. Admin keys are made, listed and
  deleted only over the socket, and give no access to mail.
- **HTTPS through a proxy you name.** The daemon has no TLS of its own. A reverse proxy listed in
  `trustedProxies` (IP addresses or CIDR ranges) provides it. The proxy must set
  `X-Forwarded-Proto` and `X-Forwarded-For` itself, not pass on what the client sent; in nginx,
  `proxy_set_header X-Forwarded-Proto $scheme;` and
  `proxy_set_header X-Forwarded-For $remote_addr;`. The daemon listens on the machine's host
  name, not on every address, so point the proxy there (the log shows the URL at start), and list
  the address the proxy connects *from*. On the same machine that can be its network address
  rather than `127.0.0.1`; the audit log names it when a call is refused for want of HTTPS.
- **Every HTTP request needs a key.** With `remoteAdmin` the HTTP port refuses a request without
  a valid API key or admin key, even while no API key exists. The socket and TCP/Bonjour work as
  before.
- **Failed attempts lock a client out.** After five failed admin keys within five minutes, a
  client's address cannot manage for 15 minutes, not even with a valid key. The lockout covers
  management only; a scoped API key keeps working for mail.
- **No secrets back out.** A remote admin's listing of API keys has their IDs but no tokens; a
  new key's token is returned once, when it is made. To store a login it must send the password:
  the daemon never fills in the one from `~/.post.json`, which would go to whatever host the
  request names. `post credential import` stays on the daemon's machine.

Both settings take effect when the daemon restarts, not on `reload`.

## Transports

The daemon exposes its MCP server through up to three transports. They all serve the same tools.

### Unix socket (always on)

The `post` CLI talks to the daemon over a Unix-domain socket on the same machine, on macOS and on Linux. The socket file has mode `0600` by default, or `0660` with `adminGroup`, and the daemon learns each caller's user ID and effective GID from the kernel. The CLI tries the socket first; on macOS it falls back to Bonjour (below) only when no socket answers.

The socket path, in this order:

1. `socketPath` in `~/.post.json`, e.g. `"socketPath": "/run/post/postd.sock"` for a system service;
2. on Linux, `$XDG_RUNTIME_DIR/post/postd.sock` when `XDG_RUNTIME_DIR` is set (a login session's `/run/user/<uid>`);
3. `~/.post/postd.sock`.

The daemon and the CLI work the path out the same way, so they agree as long as they run as the same user with the same `~/.post.json` and environment. The daemon creates the socket's folder with mode `0700` (`0750` with `adminGroup`) if it does not exist, replaces a socket left behind by a crashed daemon, and removes the socket when it stops. `post daemon status` shows the path. A socket path may be at most 103 bytes long on macOS and 107 on Linux; the daemon refuses to start with a longer one and says so. A changed `socketPath` takes effect when the daemon restarts, not on `reload`.

API keys are checked on the socket as on every other transport. The daemon refuses a socket folder that other users could write to (see [Managing API keys and credentials](#managing-api-keys-and-credentials)); with `adminGroup` set, the socket is `0660` with that group.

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

The SSE endpoint is available at `http://<hostname>:<port>/sse`. Requests need an API key once one exists, and always with [`remoteAdmin`](#remote-admin).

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
