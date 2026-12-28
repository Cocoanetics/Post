---
name: post
description: >
  Manage IMAP email with the Post CLI and local daemon. Use when reading, searching,
  fetching, drafting, replying, reply-all, moving, archiving, trashing, exporting,
  or downloading attachments from email accounts configured in Post. Also use when
  setting up Post credentials, starting the daemon, or restricting agents to specific
  mail servers with scoped Post API keys.
homepage: https://github.com/Cocoanetics/Post
metadata:
  openclaw:
    emoji: "🏤"
    os: ["darwin"]
    requires:
      bins: ["post"]
    install:
      - id: brew
        kind: brew
        formula: cocoanetics/tap/post
        bins: ["post", "postd"]
        label: "Install post via Homebrew"
---

# Post

Use the `post` CLI for email tasks and `post daemon` for the background daemon (`postd` is an alias for `post daemon`).

## Read First

- Read `SETUP.md` for first-time install, keychain credentials, daemon setup, and scoped API keys.
- Read `references/common-tasks.md` for concrete workflows and reply recipes.

## Core Rules

- Treat **UIDs as mailbox-scoped**, not globally unique. If a message is not in `INBOX`, pass `--mailbox <mailbox>` when replying.
- Prefer `--json` when the result will be parsed or reused in a later step.
- Prefer **scoped API keys** for agents. Use `--token <token>` for one-off commands or set `POST_API_KEY` only in that agent’s environment.
- Use `post draft --replying-to <uid>` for threaded replies. This auto-derives `from`, `to`, and `subject`, and sets `In-Reply-To` / `References`.
- Omit `--body` to create a Mail-style reply draft with quoted original content ready for inline editing.
- Use `--reply-all` only when you really want all original recipients copied.

## Draft attachments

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
A root CLI does not override the daemon's filesystem access. For the sample Linux
service, stage files under `/var/lib/post/attachments`, not `/home` or host `/tmp`;
see the repository's `Documentation/Linux.md` for provisioning.

For a service daemon, each client's own `~/.post.json` needs the daemon's
`socketPath` and, for management, `socketOwner` (expected service user name or UID).
Only `post credential`, `post api-key` and `post admin-key` enforce that pin and
the management route/endpoint-owner checks. Mail commands including `post draft`
and `post servers` do not; do not rely on it to protect their tokens or content.
A reachable
0750 service-owned directory and 0660 socket let an effective `adminGroup` member
manage credentials without becoming the service user; supplementary membership
alone is refused. On Linux use `sg postadmin -c 'post api-key list'`. Restart the
daemon after socket/group changes. See the repository's `Documentation/Linux.md`.

## Fast Command Map

### Inspect accounts and folders
```bash
post servers
post folders --server <server>
post status --server <server> --mailbox INBOX
```

### Find mail
```bash
post list --server <server> --mailbox INBOX --limit 20
post search --server <server> --from "someone@example.com" --since 2026-03-01
post fetch <uid> --server <server> --mailbox INBOX
post fetch <uid> --server <server> --mailbox INBOX --json
```

### Draft and reply
```bash
# New draft
post draft --server <server> --from me@example.com --to you@example.com \
  --subject "Hello" --body reply.md

# Threaded reply with body
post draft --server <server> --replying-to <uid> --body reply.md

# Threaded reply, reply-all
post draft --server <server> --replying-to <uid> --reply-all --body reply.md

# Threaded reply for inline editing in Mail.app
post draft --server <server> --replying-to <uid>

# Reply to a message outside INBOX
post draft --server <server> --replying-to <uid> --mailbox Archive --body reply.md
```

### Attachments and exports
```bash
post attachment <uid> --server <server> --mailbox INBOX --output /tmp/mail
post pdf <uid> --server <server> --mailbox INBOX --output /tmp/
post eml <uid> --server <server> --mailbox INBOX --output /tmp/
```

### Organize mail
```bash
post move <uids> Archive --server <server> --mailbox INBOX
post archive <uids> --server <server> --mailbox INBOX
post trash <uids> --server <server> --mailbox INBOX
post junk <uids> --server <server> --mailbox INBOX
```

## Reply Workflow Guidance

For real replies, prefer one of these two modes:

1. **Compose in Markdown first**
   - Fetch the original message
   - Write a `.md` file with your reply
   - Use `post draft --replying-to <uid> --body reply.md`

2. **Create a native Mail-style draft**
   - Use `post draft --replying-to <uid>`
   - Open and finish it in Mail.app

For multi-question emails, fetch the message first, identify each question, and write an interleaved Markdown reply using blockquotes. See `references/common-tasks.md` for a full example.

## Security / Agent Isolation

Use per-agent API keys instead of sharing a full-access environment:

```bash
post api-key create --servers work
post api-key create --servers personal
```

Then either:

```bash
post servers --token <token>
```

or set only that agent’s environment:

```bash
export POST_API_KEY=<token>
```

Details and setup examples live in `SETUP.md`.
