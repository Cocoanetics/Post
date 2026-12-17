# Post Skill Setup

Set up Post once, then let agents use scoped access.

## 1. Install via Homebrew

```bash
brew install cocoanetics/tap/post
```

Verify:

```bash
post --version
```

One `post` binary is both the CLI and the daemon. Homebrew also installs `postd`, a symlink to it that takes the daemon's commands (`postd start` is `post daemon start`).

## 2. Optional: create `~/.post.json`

A server with a stored login is picked up without a config file. Create `~/.post.json` only when you want daemon behavior such as:
- enabling IMAP IDLE
- choosing a non-default mailbox to watch
- running a hook command when mail arrives
- setting `httpPort`, `socketPath` or `adminGroup`

### Minimal config with IDLE
```json
{
  "servers": {
    "work": {
      "idle": true,
      "idleMailbox": "INBOX"
    }
  }
}
```

### Config with a hook command
```json
{
  "servers": {
    "work": {
      "idle": true,
      "idleMailbox": "INBOX",
      "command": "/Users/oliver/clawd/scripts/process_email.sh"
    }
  }
}
```

If the file lists servers, credentials can only be stored for those server IDs.

## 3. Start the daemon

Only the daemon reads and writes secrets (credentials and API keys), so start it before storing any. It starts without any configured server.

```bash
post daemon start
post daemon status
post daemon stop
```

`post daemon status` also shows the daemon's Unix socket (by default `~/.post/postd.sock`), over which the CLI talks to it. Set `socketPath` in `~/.post.json` to put it elsewhere; the daemon refuses a socket folder that other users can write to.

For debugging, run it in the foreground:

```bash
post daemon run
```

`postd` is an alias: the same binary, started under that name (Homebrew installs it as a symlink to `post`), takes the daemon's commands directly — `postd start`, `postd stop`, `postd reload`, `postd status`, `postd run` — and a bare `postd` starts the daemon in the background, as before. Existing Launch Agents that run `postd start --foreground` keep working.

## 4. Store IMAP credentials through the daemon

`post credential …` asks the running daemon, which stores the login in the macOS Keychain (an encrypted file on Linux) and uses it from the next connection on. With no daemon running, the command tells you to start it.

### Interactive password prompt
```bash
post credential set \
  --server work \
  --host imap.company.com \
  --port 993 \
  --username you@company.com
```

### Explicit password on the command line
```bash
post credential set \
  --server work \
  --host imap.company.com \
  --port 993 \
  --username you@company.com \
  --password 'app-password-or-imap-password'
```

List configured credentials (never shows passwords or tokens):

```bash
post credential list
post servers
```

Delete a server credential:

```bash
post credential delete --server work
```

### Passwords already in `~/.post.json`

Plain-text `password` fields in `~/.post.json` keep working, but the daemon warns about them at start and `post servers` / `post credential list` print a note to stderr. Move them into the secret store:

```bash
post credential import                 # all servers; or --server work
post credential import --keep-config   # config synced between machines: copy only, file unchanged
```

The daemon copies each IMAP and SMTP login into the store, reads it back, then removes only the `password` fields from the file. The previous file is saved as `~/.post.json.bak`, which still holds the passwords: delete it after checking. A server whose stored login has a different host or username is reported as a conflict and left untouched. For a synced file, run `--keep-config` on each machine, then a plain `import` once.

### Who may manage credentials and keys

The daemon accepts `post credential …` and `post api-key …` only over its local Unix socket, from its own user, root, or members of `adminGroup` in `~/.post.json` (by effective group). It refuses them over TCP/Bonjour and HTTP whatever API key is sent, so a scoped key never lets an agent manage keys or credentials.

Trust model: scoped API keys restrict agents that connect over TCP or HTTP (remote agents, containers). A process running as your own user is trusted as you, like any other program you run, and can manage keys over the socket; scoped keys cannot contain an agent that has a shell as your user. Run such an agent as another user, in a container or on another machine.

## 5. Create scoped API keys for agents

Scoped API keys limit which server IDs an agent can access. Like credentials, they are managed through the running daemon. A new key works on the next request; a deleted key is refused from the next request on, without a reload.

### Create tokens
```bash
post api-key create --servers work
post api-key create --servers personal
post api-key create --servers work,personal
```

Output looks like:

```text
API key: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
Allowed servers: work
Scopes: imap
```

Once the first key exists, every MCP client — your own `post` CLI included — must send a key (see below); `post api-key …` and `post credential …` need none.

List tokens:

```bash
post api-key list
```

Delete a token:

```bash
post api-key delete --token xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
```

## 6. Assign a token to an individual agent

Use **one token per agent role** whenever possible.

Examples:
- a work-mail summarizer gets a `work` token only
- a personal assistant gets a `personal` token only
- an admin/triage agent may get `work,personal`

### One-off command
```bash
post servers --token <token>
post search --server work --token <token> --from 'boss@example.com'
```

### Environment variable for a single shell/session
```bash
export POST_API_KEY=<token>
post servers
post list --server work --mailbox INBOX --limit 10
```

### `.env` file for a dedicated agent workspace
In the agent’s working directory:

```bash
echo 'POST_API_KEY=<token>' > .env
chmod 600 .env
```

Post will read `POST_API_KEY` from:
1. `--token <token>`
2. `POST_API_KEY` in the environment
3. `.env` in the current working directory

### Best practice
- Do **not** put a broad token in your global shell profile.
- Do **not** share one multi-server token across unrelated agents.
- Prefer the narrowest possible server set.
- Rotate/delete unused tokens with `post api-key delete`.

## 7. Sanity checks

### Confirm server visibility under a token
```bash
post servers --token <token>
```

### Confirm reads work
```bash
post list --server work --mailbox INBOX --limit 5 --token <token>
```

### Confirm unauthorized access is blocked
```bash
post list --server personal --mailbox INBOX --limit 5 --token <work-only-token>
```

Expected result: Post rejects the request because the token is not authorized for that server.

## 8. Optional: Auto-start with LaunchAgent

With Homebrew, one command starts the daemon at login and restarts it if it crashes:

```bash
brew services start post
```

Otherwise, or to control the job yourself, use a Launch Agent of your own (not both):

1. Create `~/Library/LaunchAgents/com.cocoanetics.postd.plist`:

   ```bash
   cat > ~/Library/LaunchAgents/com.cocoanetics.postd.plist <<'EOF'
   <?xml version="1.0" encoding="UTF-8"?>
   <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
   <plist version="1.0">
   <dict>
       <key>Label</key>
       <string>com.cocoanetics.postd</string>
       <key>ProgramArguments</key>
       <array>
           <string>/opt/homebrew/bin/post</string>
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
   EOF
   ```

2. Load it:

   ```bash
   launchctl load ~/Library/LaunchAgents/com.cocoanetics.postd.plist
   ```

3. Verify:

   ```bash
   launchctl list | grep postd
   post daemon status
   ```

To stop or restart:

```bash
launchctl unload ~/Library/LaunchAgents/com.cocoanetics.postd.plist
launchctl load ~/Library/LaunchAgents/com.cocoanetics.postd.plist
```

A plist written for an earlier release, which runs `/opt/homebrew/bin/postd start --foreground`, keeps working: `postd` is a symlink to `post` and takes the same commands.

See [Post Documentation/Daemon.md](https://github.com/Cocoanetics/Post/blob/main/Documentation/Daemon.md) for full details.

## 9. Recommended agent pattern

For most agents:
1. give them a scoped token
2. fetch/search mail with `--json`
3. write replies as Markdown
4. use `post draft --replying-to <uid> --body reply.md`
5. open/send manually or in a separate human-approved step

See `references/common-tasks.md` for ready-made workflows.
