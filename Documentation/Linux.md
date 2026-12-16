# Post on Linux

Post runs on Linux as well as on macOS. Two things differ: where secrets live (API keys,
IMAP/SMTP passwords and OAuth tokens), and that there is no Bonjour. The CLI reaches the
daemon over a Unix socket on both platforms; other MCP clients use `httpPort` on Linux.

| | macOS | Linux |
|---|---|---|
| Secret store | the login Keychain | one encrypted file |
| Location | Keychain items `Post API Keys`, `Post IMAP`, `Post SMTP` | `$POST_SECRETS_DIR`, else `$XDG_DATA_HOME/post`, else `~/.local/share/post` |
| Protected by | the Keychain and your login password | file permissions and a key file (or a systemd credential) |

Plain-text `credentials` in `~/.post.json` keep working on both. Post looks in the secret
store first and falls back to the config file, as before.

## The encrypted store

The store's folder holds:

| File | Mode | Contents |
|---|---|---|
| `secrets.enc` | `0600` | every secret, encrypted with AES-256-GCM (swift-crypto) |
| `secret.key` | `0600` | the 32-byte key as base64; created on first use |
| `secrets.lock` | `0600` | lock file, so the CLI and the daemon don't lose each other's writes |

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

The CLI talks to the daemon over a Unix-domain socket, mode `0600`: only the daemon's user and
root can connect. The path, in this order: `socketPath` in `~/.post.json`; else
`$XDG_RUNTIME_DIR/post/postd.sock` when `XDG_RUNTIME_DIR` is set (in a login session,
`/run/user/<uid>/post/postd.sock`); else `~/.post/postd.sock`. The daemon creates the socket's
folder with mode `0700` if needed, and `post daemon status` shows the path.

Daemon and CLI must work out the same path, so run them as the same user with the same
`~/.post.json`. A daemon started from a login shell uses `$XDG_RUNTIME_DIR`; a CLI run from cron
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

Letting other users' CLIs in through a group is planned with
[#71](https://github.com/Cocoanetics/Post/issues/71).

Until the CLI talks to the daemon for secrets ([#71](https://github.com/Cocoanetics/Post/issues/71)),
store them by running `post` as the `post` user with the same folder:

```bash
sudo -u post -H env POST_SECRETS_DIR=/var/lib/post /usr/local/bin/post credential set --server work \
  --host imap.example.com --username you@example.com
sudo -u post -H env POST_SECRETS_DIR=/var/lib/post /usr/local/bin/post api-key create --servers work
```

Then start the daemon and follow its log:

```bash
sudo systemctl enable --now postd
journalctl -u postd -f
```

After adding or removing API keys or credentials, `sudo systemctl reload postd` makes the
daemon read them again.

### Keeping the key in a systemd credential

Optional, and easiest before any secret is stored. The store must be created with the
same key the daemon gets, so the CLI has to receive the credential too:

```bash
# A random key, encrypted for this machine (add --with-key=tpm2 to bind it to the TPM)
sudo install -d -m 0700 /etc/credstore.encrypted
head -c 32 /dev/urandom | sudo systemd-creds encrypt --name=post-secret-key - /etc/credstore.encrypted/post-secret-key
```

Uncomment the `LoadCredentialEncrypted=` line in the unit, run `sudo systemctl daemon-reload`,
and run the CLI with the same credential:

```bash
sudo systemd-run --pty --wait --collect --quiet \
  -p User=post -p StateDirectory=post -p Environment=POST_SECRETS_DIR=/var/lib/post \
  -p LoadCredentialEncrypted=post-secret-key:/etc/credstore.encrypted/post-secret-key \
  /usr/local/bin/post credential set --server work --host imap.example.com --username you@example.com
```

To move an existing store to a credential: write the current key into it
(`sudo cat /var/lib/post/secret.key | sudo systemd-creds encrypt --name=post-secret-key - /etc/credstore.encrypted/post-secret-key`),
enable the line, restart the daemon, then delete `/var/lib/post/secret.key`.

## Running as yourself

Without a service user, `post daemon start` and the other `post` commands share `~/.local/share/post` (or
`$XDG_DATA_HOME/post`). Set `POST_SECRETS_DIR` to put the store elsewhere; set it the same for
the daemon and the CLI.

## OAuth on Linux

Tokens are stored and refreshed on Linux like on macOS. The browser sign-in of
`post credential add-oauth` needs macOS for now; on Linux, import a refresh token obtained
elsewhere:

```bash
post credential add-oauth --server gmail --email you@gmail.com --client-id YOUR_CLIENT_ID \
  --client-secret YOUR_CLIENT_SECRET --refresh-token YOUR_REFRESH_TOKEN
```
