# Next release handoff: draft attachment migration

Carry the prose below into the next GitHub release notes prepared in
MissionControl, before running the existing release recipe. Confirm that the
recipe's `MC_RELEASE_NOTES_FILE` contains it too (the ClawHub step consumes that
file). This is a pending handoff, not a published release or an automatically
loaded changelog. Keep it until the release containing #95/#96/#97 is published.

## Breaking change: daemon-local draft attachments require the Unix socket

Draft attachment paths and globs, including files used by inline Markdown
`attachment:` links and images, now require `post` on the daemon host connected
over its Unix socket as the daemon owner or root. TCP/Bonjour and HTTP/HTTPS
refuse these paths regardless of API key, admin key, remote-admin settings or a
trusted TLS proxy. Paths name files on the daemon host; they do not upload files
from the client. Admin-group membership alone does not grant attachment access.
Drafts without attachment paths continue to work remotely.

To migrate attachment workflows, move the files and drafting command to the
daemon host, configure the correct `socketPath`, and run as the daemon owner or
root. On macOS, a Bonjour fallback cannot substitute for a working socket.
Mail scopes and server restrictions still apply. Use absolute paths readable by
the daemon's user and visible inside its sandbox. Relative paths/globs resolve
from the daemon's working directory; an unexpanded `~` uses its user's home,
not the CLI's. Shell expansion may happen before Post receives the argument.
The sample Linux service hides `/home` and uses a private `/tmp`; stage files
under `/var/lib/post/attachments` with private service-owned permissions as in
the Linux guide. Running the CLI as root does not override daemon access.

Service-account administrators can manage credentials and keys as their own
users: configure a reachable service-owned `0750` socket directory and `0660`
socket with `adminGroup`, and set the service `socketPath` and expected
`socketOwner` (service name or UID) in each client's own `~/.post.json`. Every
parent must allow traversal and exclude untrusted mutation; keep the secret
store private. Post validates existing directories rather than repairing them.
Restart after socket/group or directory changes. Management requires the
configured **effective GID**; supplementary-only membership is insufficient.
On Linux use `sg postadmin -c 'post api-key list'`. Members no longer need to sudo
as the service user. The owner pin establishes client trust only for
`post credential`, `post api-key` and `post admin-key`, and grants no daemon
authorization. Mail commands such as `post draft` and `post servers` do not enforce
this pin or the management route/endpoint-owner checks; do not rely on it to
protect their tokens or mail content.

See [daemon configuration](Daemon.md#admingroup), [Linux service setup](Linux.md#letting-an-admin-group-manage-keys-and-credentials)
and [draft usage](CLI.md#post-draft--create-a-draft).
