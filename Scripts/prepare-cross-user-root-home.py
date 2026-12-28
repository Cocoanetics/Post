#!/usr/bin/env python3
"""Configure root's NSS home only inside the authorized disposable CI container.

usermod refuses to edit an account used by PID 1. Rewrite just its home field;
leave UID, GID, credentials, shell and every other account unchanged.
"""
import os
import pathlib
import sys


def root_home_snapshot(snapshot, home):
    if not home.startswith("/") or any(char in home for char in ":\n\r\0"):
        raise ValueError("invalid absolute fixture home")
    rows = snapshot.splitlines(keepends=True)
    matches = [index for index, row in enumerate(rows) if row.startswith("root:")]
    if len(matches) != 1:
        raise ValueError("expected exactly one root entry")
    index = matches[0]
    fields = rows[index].rstrip("\n").split(":")
    if len(fields) != 7 or fields[2] != "0":
        raise ValueError("invalid root entry")
    fields[5] = home
    rows[index] = ":".join(fields) + ("\n" if rows[index].endswith("\n") else "")
    return "".join(rows)


def main():
    if not (sys.platform == "linux" and os.geteuid() == 0
            and os.environ.get("GITHUB_ACTIONS") == "true"
            and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
            and os.environ.get("POST_RUN_DISPOSABLE_CROSS_USER_TESTS") == "1"
            and pathlib.Path("/.dockerenv").is_file()):
        sys.exit("Only the authorized GitHub-hosted disposable Linux container is eligible")
    home = pathlib.Path(sys.argv[1]).resolve(strict=True)
    if (home.name != "root" or home.parent.parent != pathlib.Path("/tmp")
            or not home.parent.name.startswith("p96.")
            or home.stat().st_uid != 0 or home.stat().st_mode & 0o077):
        sys.exit("Expected a private root-owned home below the isolated fixture root")
    # No account tools run concurrently in this container. In-place descriptor
    # writing preserves the existing passwd file's owner and permissions.
    fd = os.open("/etc/passwd", os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC)
    with os.fdopen(fd, "r+") as passwd:
        updated = root_home_snapshot(passwd.read(), str(home))
        passwd.seek(0)
        passwd.write(updated)
        passwd.truncate()
        passwd.flush()
        os.fsync(passwd.fileno())


if __name__ == "__main__":
    main()
