# Post CLI User Guide

The `post` command-line tool communicates with a running Post daemon (`post daemon start`) to search, read, download, and manage email. It connects over the daemon's local Unix socket — no configuration needed. On macOS, when no socket answers (an older daemon, or one on another Mac), it falls back to finding the daemon via Bonjour. See [Transports](Daemon.md#transports) for where the socket lives.

All commands support `--server <id>` to target a specific mail server. If omitted, the first configured server is used. Most commands also accept `--json` for machine-readable output.

## Commands

### Listing & Reading

#### `post servers` — List configured servers

```bash
post servers
post servers --json
```

#### `post list` — List messages

```bash
post list                              # Latest 10 messages from default server
post list --server gmail --limit 25    # Latest 25 from Gmail
post list --mailbox Sent --limit 5     # Latest 5 from Sent folder
post list --json                       # JSON output
```

#### `post fetch` — Fetch message(s) by UID

Fetch one or more messages by UID. Supports comma-separated values and ranges.

```bash
post fetch 12199                                    # Print message to stdout
post fetch 12199 --json                             # JSON output
post fetch 12198,12199 --eml --output ./backup/     # Download as .eml files
post fetch 12160-12164 --eml --output ./backup/     # Range of UIDs
post fetch 12199 --output ./texts/                  # Save text body as .txt
post fetch 12199 --output 12199.txt                 # Save text body under a chosen name
post fetch 12199 --server gmail --mailbox Archive   # Specific server + mailbox
```

**Notes:**
- `--eml` requires `--output`
- `--output` names a directory if it already exists or ends in `/`; anything else is the file to write, so a multi-UID fetch needs a directory
- Missing UIDs in a range are silently skipped
- If no messages are found at all, exits with an error

#### `post attachment` — Download attachments

```bash
post attachment 12199                                # Download first attachment
post attachment 12199 --filename "invoice.pdf"       # Download specific file
post attachment 12199 --cid "image-content-id"       # Download inline CID asset
post attachment 12199 --output ./downloads/          # Into a directory, created if missing
post attachment 12199 --output invoice-2025.pdf      # Under a chosen filename
```

### Searching

#### `post search` — Search messages

Search by sender, subject, body text, or date range. All criteria are combined (AND).

```bash
post search --from "amazon"                          # From field contains "amazon"
post search --subject "invoice"                      # Subject contains "invoice"
post search --text "tracking number"                 # Body contains text
post search --since 2025-01-01                       # Messages since date
post search --before 2025-02-01                      # Messages before date
post search --from "boss" --since 2025-01-01 --json  # Combined criteria
```

### Mailbox Management

#### `post folders` — List mailbox folders

```bash
post folders
post folders --server gmail --json
```

#### `post create` — Create a mailbox folder

```bash
post create "Projects/2025"
post create Archive --server work
```

#### `post status` — Get mailbox status

Shows message count, recent messages, unseen count, and next UID.

```bash
post status
post status --mailbox Sent --server work
```

#### `post quota` — Show storage quota

```bash
post quota
post quota --server gmail
```

### Moving & Organizing

All move/copy/flag commands accept UID sets: single UIDs, comma-separated, or ranges (`1,3,5-10`).

#### `post move` — Move messages

```bash
post move 12199 Archive                    # Move to Archive
post move 12198,12199 "Work/Done"          # Move multiple
post move 12160-12170 Trash --mailbox Sent # Move range from Sent
```

#### `post copy` — Copy messages

```bash
post copy 12199 Backup
post copy 12160-12170 "Archive/2025"
```

#### `post trash` — Move to trash

```bash
post trash 12199
post trash 12160-12170
```

#### `post archive` — Archive messages

```bash
post archive 12199
post archive 12198,12199 --server gmail
```

#### `post junk` — Mark as junk

```bash
post junk 12199
post junk 12198,12199
```

#### `post expunge` — Permanently remove deleted messages

```bash
post expunge                      # Expunge INBOX
post expunge --mailbox Trash      # Expunge Trash
```

### Flags

#### `post flag` — Add/remove flags or set Mail.app flag color

Standard IMAP flags: `seen`, `answered`, `flagged`, `deleted`, `draft`.
Exactly one of `--add`, `--remove`, `--color`, or `--unflag` is required.

```bash
post flag 12199 --add flagged              # Star/flag a message
post flag 12199 --remove seen              # Mark as unread
post flag 12198,12199 --add seen,flagged   # Multiple flags
post flag 12275 --color green              # Set Mail.app flag color
post flag 12275 --unflag                   # Remove \\Flagged and color bits
```

### Watching

#### `post idle` — Watch for new messages

Polls the daemon for changes and optionally runs a command for each new message.

```bash
post idle                                              # Watch INBOX, print new messages
post idle --interval 30                                # Poll every 30 seconds
post idle --exec "notify-send 'New mail from {from}'"  # Run command on new message
post idle --server gmail --mailbox "All Mail"           # Watch specific mailbox
```

Template variables for `--exec`: `{uid}`, `{from}`, `{subject}`, `{date}`

### Credential Management

Credentials are stored in the daemon's secret store: the login Keychain on macOS, an encrypted file on Linux (see [Post on Linux](Linux.md)). Only the daemon reads and writes it: these commands ask the running daemon over its local Unix socket, and with no daemon running they tell you to start it (`post daemon start`). The CLI prompts for the password (or runs the OAuth browser sign-in) and sends only the result; the next connection uses the new login. The daemon accepts these requests only over its socket, from its own user, root or the configured `adminGroup` (see [Managing API keys and credentials](Daemon.md#managing-api-keys-and-credentials)).

#### `post credential set` — Store credentials

```bash
post credential set --server work --host imap.company.com --port 993 --username you@company.com
# Password is prompted interactively, or:
post credential set --server work --host imap.company.com --port 993 --username you@company.com --password "secret"
```

#### `post credential add-oauth` — Sign in with OAuth 2.0 (Gmail)

Gmail and other providers are retiring password IMAP/SMTP access. Post authenticates with XOAUTH2 for both protocols and keeps the tokens in the secret store, refreshing the access token automatically shortly before it expires.

Post ships no OAuth client, so you bring your own:

1. In the [Google Cloud console](https://console.cloud.google.com/apis/credentials), create an OAuth client of type **Desktop app** (enable the Gmail API and configure the consent screen; add yourself as a test user).
2. Authorize in the browser (opens the consent page; Post listens on a short-lived `127.0.0.1` port for the redirect, using PKCE S256 and a `state` check):

```bash
post credential add-oauth --server gmail --email you@gmail.com \
  --client-id YOUR_CLIENT_ID.apps.googleusercontent.com --client-secret YOUR_SECRET
```

Defaults are Gmail (`imap.gmail.com:993`, `smtp.gmail.com:465`, scope `https://mail.google.com/`); override with `--host`, `--port`, `--smtp-host`, `--smtp-port`, `--scope`, `--authorization-endpoint`, `--token-endpoint`. Use `--no-browser` to just print the URL.

To import tokens you already have (CI, headless machines) instead of opening a browser:

```bash
post credential add-oauth --server gmail --email you@gmail.com \
  --client-id YOUR_CLIENT_ID --client-secret YOUR_SECRET --refresh-token REFRESH_TOKEN
```

If the provider revokes the grant, commands fail with a message asking you to run `add-oauth` again. `post credential delete --server gmail` removes the account. `post send`/`sendDraft` use the same authorization for SMTP.

#### `post credential list` — List stored credentials

```bash
post credential list                   # both kinds
post credential list --protocol smtp   # only SMTP logins
```

Shows server, protocol, username, security (`oauth` for an OAuth login), host and source; never a password or token. Logins whose password is still in plain text in `~/.post.json` are listed with the source `config file`, and a note on stderr points to `post credential import`.

#### `post credential import` — Move passwords out of `~/.post.json`

```bash
post credential import                    # every server with a password in ~/.post.json
post credential import --server work      # only this server
post credential import --keep-config      # copy into the secret store, leave ~/.post.json unchanged
```

The daemon copies each IMAP and SMTP login with a password in `~/.post.json` into its secret store, reads it back, and only then removes the `password` fields from the file. The previous file is saved as `~/.post.json.bak` (it still holds the passwords). A server whose stored login has a different host or username is reported as a conflict and left untouched; the command then exits with a failure status. Use `--keep-config` for a file synced between machines: import with it on each machine, then once without it.

⚠️ Releases before this one require `password` in every login of `~/.post.json`, so once a plain `import` has removed it, an older Post cannot load the file at all. If any machine sharing the config file still runs an older Post (or you might downgrade), use `--keep-config` until every machine is updated. See [Moving passwords out of `~/.post.json`](Daemon.md#moving-passwords-out-of-postjson).

#### `post credential delete` — Remove credentials

```bash
post credential delete --server work
post credential delete --server work --protocol smtp
```

### API Keys

Scoped API keys limit which servers (and whether IMAP and/or SMTP) an MCP client may use. Like credentials, they live in the daemon's secret store and are managed through the running daemon, over its local socket only.

```bash
post api-key create --servers work --scopes imap,smtp   # prints the token once
post api-key list                                       # tokens, with each key's ID
post api-key delete --token xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
post api-key delete --id key-xxxxxxxxxxxx               # the same, by the ID
```

A new key works, and a deleted key is refused, from the very next request. Once any key exists, every MCP client — the `post` CLI included — must send one (`--token`, `POST_API_KEY` or `.env`); managing keys and credentials needs none, since the daemon authorizes it on the caller's user.

### Admin Keys

An admin key is the credential for managing the daemon from another machine over HTTPS. This version does not accept management over HTTP yet; see [Remote admin](Daemon.md#remote-admin). Like the commands above, these work only over the daemon's local socket.

```bash
post admin-key create --label laptop      # prints the key once; the daemon keeps only its hash
post admin-key list                       # IDs, dates and labels, never the keys
post admin-key delete --id admin-xxxxxxxxxxxx
```

### Drafting & Sending

#### `post draft` — Create a draft

The body can be inline text or a file path read by the CLI. Markdown files are
converted to an HTML alternative automatically. Attachment files are read by the
daemon; the example assumes they have been staged there as described below.

```bash
post draft --server work \
  --from sender@example.com \
  --to recipient@example.com \
  --subject "Invoice" \
  --body letter.md \
  --attach /var/lib/post/attachments/code.png /var/lib/post/attachments/invoice.pdf
```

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

Files passed with `--attach` are ordinary downloadable attachments by default.
To place one inline at a specific point in a Markdown body, use its filename as
an `attachment:` image target:

```markdown
Please scan the payment code below.

![Payment code](attachment:code.png)

Kind regards
```

At draft creation time, Post replaces that target with a generated Content-ID
and marks the matching file as inline. The match uses the file's basename, so
`attachment:code.png` matches `--attach /var/lib/post/attachments/code.png`. Files not referenced
this way, including `invoice.pdf` above, remain ordinary attachments. Inline
files can be downloaded later with `post attachment --cid`; ordinary attachments
use `--filename`.

#### `post send` — Send a draft

`post send` sends the MIME content already stored in the draft, including its
inline and ordinary attachments; it does not reposition or reprocess them.

```bash
post send 1234 --server work --yes
```

## Global Options

| Option | Description |
|--------|-------------|
| `--server <id>` | Target a specific mail server (uses first server if omitted) |
| `--mailbox <name>` | Target a specific mailbox (default: `INBOX`) |
| `--json` | Output as JSON |
| `--help` | Show help for any command |

## UID Sets

Many commands accept UID sets. The format supports:

| Format | Example | Description |
|--------|---------|-------------|
| Single | `12199` | One message |
| List | `12198,12199,12200` | Specific messages |
| Range | `12160-12170` | Inclusive range |
| Mixed | `12160-12164,12198,12199` | Ranges and individual UIDs |
