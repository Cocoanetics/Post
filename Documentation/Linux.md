# Post on Linux

Post runs on Linux as well as on macOS. Two things differ: where secrets live (API keys,
IMAP/SMTP passwords and OAuth tokens), and that there is no Bonjour. The CLI reaches the
daemon over a Unix socket on both platforms; other MCP clients use `httpPort` on Linux.

## Installing a release

On Linux with Homebrew (Linuxbrew):

```bash
brew install cocoanetics/tap/post
post --version
```

That installs a fully static binary, so there is no Swift runtime and no
particular glibc to install. The same tap on macOS installs the signed
universal zip instead. Without Homebrew, download
`post-<version>-linux-x86_64.tar.gz` or `post-<version>-linux-aarch64.tar.gz`
from the GitHub release. Each archive contains `post` and a `postd` symlink to
it. `gh attestation verify` checks that the archive was built by this
repository's release workflow. See [Scripts/README.md](../Scripts/README.md).

`post` is stripped. If it crashes, `post-<version>-linux-<arch>.debug.tar.gz` on
the same release has the debug info that turns the addresses into functions and
source lines; see [Debug info](../Scripts/README.md#debug-info).

| | macOS | Linux |
|---|---|---|
| Secret store | the login Keychain | one encrypted file |
| Location | Keychain items `Post API Keys`, `Post IMAP`, `Post SMTP` | `$POST_SECRETS_DIR`, else `$XDG_DATA_HOME/post`, else `~/.local/share/post` |
| Protected by | the Keychain and your login password | file permissions and a key file (or a systemd credential) |

Plain-text `credentials` in `~/.post.json` keep working on both. Post looks in the secret
store first and falls back to the config file, as before. `post credential import` moves them
into the secret store and removes them from the file (see
[Moving passwords out of `~/.post.json`](Daemon.md#moving-passwords-out-of-postjson)).

## The encrypted store

The store's folder holds:

| File | Mode | Contents |
|---|---|---|
| `secrets.enc` | `0600` | every secret, encrypted with AES-256-GCM (swift-crypto) |
| `secret.key` | `0600` | the 32-byte key as base64; created on first use |
| `secrets.lock` | `0600` | lock file, so concurrent writes don't lose each other's changes |

- Every write goes to a temporary file in the same folder, which then replaces
  `secrets.enc` in one `rename`. A crash leaves the old store or the new one, never half of one.
- If systemd passes a credential named `post-secret-key` (`$CREDENTIALS_DIRECTORY/post-secret-key`),
  Post uses that key and never creates `secret.key`. The credential may hold the 32 raw bytes,
  or base64 or hex text of them.
- Post refuses to use the folder, the key or the store if it belongs to another user or if
  other users can access it (folder stricter than `0700`, files than `0600`). The error says
  which path and which `chmod` fixes it. The daemon won't start until it is fixed.
- Post never logs secret values.

**A lost key means re-adding the secrets.** Nothing else can decrypt `secrets.enc`. If the key
is gone or replaced, Post says so and stops; remove `secrets.enc` and store the API keys,
passwords and OAuth authorizations again. Back up the key and the store together, but keep
those backups as private as the store itself.

## The daemon's socket

The CLI talks to the daemon over a Unix-domain socket, mode `0600` by default (`0660`
with `adminGroup`): the daemon's user and root, or the configured group, can connect.
The path, in this order: `socketPath` in `~/.post.json`; else
`$XDG_RUNTIME_DIR/post/postd.sock` when `XDG_RUNTIME_DIR` is set (in a login session,
`/run/user/<uid>/post/postd.sock`); else `~/.post/postd.sock`. The daemon creates the socket's
folder with mode `0700` (`0750` with `adminGroup`) if needed, and `post daemon status` shows the path. It refuses to start
if that folder is writable by group or others (a sticky bit doesn't excuse it, so never `/tmp`)
or belongs to another user than the daemon's or root.

Only the daemon reads and writes the secret store. `post credential …` and `post api-key …`
send their requests over the socket, and the daemon accepts them only there, only from its own
user, root or the configured `adminGroup`; never over HTTP, whatever API key is sent. Management commands
check the socket route and owner, using `socketOwner` when a separate service user owns it. See
[Managing API keys and credentials](Daemon.md#managing-api-keys-and-credentials) for the trust model.

Daemon and CLI must work out the same path. Each user can configure their own
`~/.post.json` with the same `socketPath` and, for management commands, the expected service `socketOwner`. A daemon started from a login shell uses `$XDG_RUNTIME_DIR`; a CLI run from cron
or over a session without it falls back to `~/.post/postd.sock` and would not find it. If that
happens, set `socketPath` in `~/.post.json` so both use one fixed path.

## How strong is this?

File permissions separate *users*, not processes. What the encryption buys you depends on
who the daemon runs as.

**Same user (the simple setup).** The daemon runs as you, with the store in
`~/.local/share/post`. Any program running as you can read the key and the store, just as it
can read `~/.post.json`. The encryption then only protects *copies* of `secrets.enc` that
travel without the key: a backup or a synced folder that excludes `secret.key`. Use this on a
single-user machine, or for trying Post out.

**Dedicated service user (recommended for servers).** The daemon runs as the system user
`post`, with the store in `/var/lib/post` (mode `0700`). Your own account, and everything
running as it, cannot read the store or the key. Only root and `post` can. That is real
separation. Moving the key into an encrypted systemd credential
(`LoadCredentialEncrypted=`, optionally tied to the TPM) also keeps a copy of
`/var/lib/post` useless away from this machine.

Root can always read everything; this protects against other users and their programs,
not against an administrator.

## Running the daemon as a service

[`postd.service`](postd.service) is a sample unit for the dedicated-user setup.

```bash
# 1. A system user whose home is the state folder, readable only by it
sudo useradd --system --home-dir /var/lib/post --shell /usr/sbin/nologin post
sudo install -d -o post -g post -m 0700 /var/lib/post

# 2. The binary (the CLI and the daemon in one)
sudo install -m 0755 .build/release/post /usr/local/bin/

# 3. The unit (keeps /var/lib/post owned by post, mode 0700)
sudo cp Documentation/postd.service /etc/systemd/system/postd.service
sudo systemctl daemon-reload

# 4. The config, as post's ~/.post.json. socketPath puts the daemon's socket in
#    /run/post, which systemd creates for the unit (RuntimeDirectory=post).
sudo install -o post -g post -m 0600 /dev/stdin /var/lib/post/.post.json <<'EOF'
{ "servers": { "work": { "idle": true } }, "socketPath": "/run/post/postd.sock" }
EOF
```

The socket `/run/post/postd.sock` belongs to `post` with mode `0600`, in a folder only `post`
can enter. So the CLI works as the `post` user (or root), which reads the same `.post.json`:

```bash
sudo -u post -H /usr/local/bin/post servers
```

Start the daemon and follow its log. It starts without any stored login:

```bash
sudo systemctl enable --now postd
journalctl -u postd -f
```

Then store logins and API keys through the daemon, as the `post` user. The CLI only talks to the
daemon over the socket; it never opens `/var/lib/post` itself:

```bash
sudo -u post -H /usr/local/bin/post credential set --server work \
  --host imap.example.com --username you@example.com
sudo -u post -H /usr/local/bin/post api-key create --servers work
```

Both take effect at once: no reload needed.

### Letting an admin group manage keys and credentials

`adminGroup` lets members of a group manage keys and credentials over the socket. Put it in
`/var/lib/post/.post.json`, and let the group reach the socket's folder without writing to it:

```json
{ "servers": { "work": {} }, "socketPath": "/run/post/postd.sock", "adminGroup": "postadmin" }
```

```ini
# in postd.service
Group=postadmin
RuntimeDirectoryMode=0750
```

Keep `User=post`, `StateDirectoryMode=0700` and the private secret store settings.
The runtime directory must be owned by `post:postadmin`, mode `0750`, and every
parent must allow traversal without untrusted write access. Do not put the socket
inside the private `/var/lib/post` route. Existing directories are never repaired
by Post: provision ownership and permissions before startup. systemd creates the
runtime directory with the unit settings; new directories created by Post also get
exact `0750`, and the socket gets `0660`, independent of umask.

Each member's own `~/.post.json` needs:

```json
{ "socketPath": "/run/post/postd.sock", "socketOwner": "post" }
```

Use a resolvable service user name or UID for `socketOwner`. Without that pin a
distinct user's management commands refuse the service-owned socket. Only
`post credential`, `post api-key` and `post admin-key` enforce this pin and the
management route/endpoint-owner checks. Mail commands such as `post draft` and
`post servers` do not; they may send API tokens and mail content to the configured
socket without these checks. The pin establishes management-client trust;
daemon management still requires its owner, root or the configured
effective GID. Supplementary-only membership is refused. After group membership
is provisioned, start a new login session and use Linux `sg` to select the GID:

```bash
sudo systemctl daemon-reload
sudo systemctl restart postd
sg postadmin -c 'post api-key list'
sg postadmin -c 'post credential list'
```

Restart after daemon socket/group or directory changes; reload is insufficient.
Members need no sudo-as-service-user workaround. See [the full trust and path
rules](Daemon.md#admingroup), including ACL and symlink refusal.

### Draft attachments on Linux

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
does not change the daemon's file permissions or sandbox. The sample `postd.service` runs as `User=post` with `ProtectHome=yes` and
`PrivateTmp=yes`: `/home` is hidden and the host's `/tmp` is not the daemon's
private `/tmp`. Do not stage files in either location. Use, for example,
`/var/lib/post/attachments`, inside the service's accessible state directory:

```bash
# Stage an attachment on the daemon host; substitute an existing source file.
sudo install -d -o post -g post -m 0700 /var/lib/post/attachments
sudo install -o post -g post -m 0600 /absolute/source/invoice.pdf /var/lib/post/attachments/invoice.pdf
```

Then use `--attach /var/lib/post/attachments/invoice.pdf` in a draft command as
the daemon owner or root over the socket. File staging is separate from socket
authorization: a root CLI cannot make a hidden or unreadable file visible to the
service. Keep the staging directory private and remove files when no longer needed.

### Keeping the key in a systemd credential

Optional, and easiest before any secret is stored. The store must be created with the
same key the daemon gets; only the daemon needs this credential:

```bash
# A random key, encrypted for this machine (add --with-key=tpm2 to bind it to the TPM)
sudo install -d -m 0700 /etc/credstore.encrypted
head -c 32 /dev/urandom | sudo systemd-creds encrypt --name=post-secret-key - /etc/credstore.encrypted/post-secret-key
```

Uncomment the `LoadCredentialEncrypted=` line in the unit and run `sudo systemctl daemon-reload`.
Only the daemon opens the store, so only the daemon needs the credential: store secrets through
it as above.

To move an existing store to a credential: write the current key into it
(`sudo cat /var/lib/post/secret.key | sudo systemd-creds encrypt --name=post-secret-key - /etc/credstore.encrypted/post-secret-key`),
enable the line, restart the daemon, then delete `/var/lib/post/secret.key`.

## Running as yourself

Without a service user, `post daemon start` keeps the store in `~/.local/share/post` (or
`$XDG_DATA_HOME/post`). Set `POST_SECRETS_DIR` for the daemon to put the store elsewhere; the CLI
never opens the store, it asks the daemon.

## OAuth on Linux

Tokens are stored and refreshed on Linux like on macOS. The browser sign-in of
`post credential add-oauth` needs macOS for now; on Linux, import a refresh token obtained
elsewhere:

```bash
post credential add-oauth --server gmail --email you@gmail.com --client-id YOUR_CLIENT_ID \
  --client-secret YOUR_CLIENT_SECRET --refresh-token YOUR_REFRESH_TOKEN
```
