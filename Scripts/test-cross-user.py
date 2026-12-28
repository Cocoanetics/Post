#!/usr/bin/env python3
"""Disposable Linux acceptance runner, invoked by PostDaemonCrossUserTests.

The operator must authorize the environment in the run record first. The opt-in
and record reference below are execution guards, never a grant of authorization.
The disposable image must already map root and the three fixture UIDs to private
homes below POST_CROSS_USER_FIXTURE_ROOT. This runner never changes accounts.
"""
import json
import os
import pathlib
import pwd
import shutil
import stat
import socket
import subprocess
import sys
import tempfile
import time


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def check_startup_refusal(case, returncode, output, message, path=None):
    """Validate one exited start's log, without requiring fixture privileges."""
    lines = output.splitlines()
    matches = [line for line in lines if message in line and
               (path is None or f"{path}: " in line)]
    require(returncode > 0 and bool(matches),
            f"startup case {case}: exit={returncode}; expected {message!r}"
            f" at {str(path) if path is not None else 'configuration'}\n"
            f"daemon log:\n{output if output.strip() else '<empty>'}")
    return matches


def main():
    require(sys.platform == "linux" and os.geteuid() == 0, "disposable Linux root required")
    require(os.environ.get("POST_RUN_DISPOSABLE_CROSS_USER_TESTS") == "1", "explicit opt-in required")
    require(os.environ.get("POST_CROSS_USER_AUTHORIZATION_RECORD"), "operator authorization run-record reference required")
    require(os.environ.get("POST_CROSS_USER_ENVIRONMENT_ID"), "authorized disposable environment identity required")
    root = pathlib.Path(os.environ["POST_CROSS_USER_FIXTURE_ROOT"]).resolve(strict=True)
    require(str(root) != "/" and root.stat().st_uid == 0 and root.stat().st_mode & 0o022 == 0,
            "fixture root must be protected and root-owned")
    binary = pathlib.Path(os.environ["POST_CROSS_USER_POST"]).resolve(strict=True)
    require(os.access(binary, os.X_OK), "managed-built post executable required")
    setpriv = shutil.which("setpriv")
    require(setpriv, "setpriv required")
    service = int(os.environ["POST_CROSS_USER_SERVICE_UID"])
    member = int(os.environ["POST_CROSS_USER_MEMBER_UID"])
    outsider = int(os.environ["POST_CROSS_USER_OUTSIDER_UID"])
    admin = int(os.environ["POST_CROSS_USER_ADMIN_GID"])
    require(len({0, service, member, outsider}) == 4, "distinct service, member, outsider and root UIDs required")
    require(pwd.getpwuid(service).pw_gid != admin and pwd.getpwuid(member).pw_gid != admin,
            "service and member primary GIDs must differ from admin GID to test supplementary-only refusal")
    homes = {}
    for uid in [0, service, member, outsider]:
        home = pathlib.Path(pwd.getpwuid(uid).pw_dir).resolve(strict=True)
        require(root in home.parents, "NSS home escapes fixture root; refusing to open config or secrets")
        require(home.stat().st_uid == uid and home.stat().st_mode & 0o022 == 0, "unsafe fixture home")
        homes[uid] = home
    case = sys.argv[1]
    runtime = pathlib.Path(tempfile.mkdtemp(prefix="runtime-", dir=root))
    os.chown(runtime, service, admin)
    os.chmod(runtime, 0o755)
    endpoint = runtime / "socket" / "nested" / "s"
    require(len(str(endpoint).encode()) <= 107, "fixture path exceeds Unix socket limit")
    secrets = runtime / "secrets"
    processes = []

    def identity(uid, gid, groups):
        return [setpriv, f"--reuid={uid}", f"--regid={gid}",
                "--groups=" + ",".join(map(str, groups)) if groups else "--clear-groups"]

    def environment(uid):
        env = os.environ.copy()
        env.update(HOME=str(homes[uid]), POST_SECRETS_DIR=str(secrets))
        env.pop("XDG_RUNTIME_DIR", None)
        return env

    def config(uid, pin=True, group=True, **extra):
        data = {"socketPath": str(endpoint)}
        if pin:
            data["socketOwner"] = service
        if uid == service:
            data["servers"] = {"fixture": {}}
            if group:
                data["adminGroup"] = admin
        data.update(extra)
        file = homes[uid] / ".post.json"
        # Fixture homes were checked before the first write; refuse symlink files.
        require(not file.is_symlink(), "fixture configuration symlink")
        file.write_text(json.dumps(data))
        os.chown(file, uid, pwd.getpwuid(uid).pw_gid)
        os.chmod(file, 0o600)

    def run(uid, gid, groups, arguments):
        return subprocess.run(identity(uid, gid, groups) + [str(binary)] + arguments,
                              env=environment(uid), capture_output=True, text=True, timeout=20)

    def cli(uid, gid, groups, success, reason=None, write=False):
        result = run(uid, gid, groups, ["api-key", "create", "--servers", "fixture"] if write else ["api-key", "list"])
        require((result.returncode == 0) == success, f"unexpected CLI exit for UID={uid}, GID={gid}, supplementary={groups}: {result.returncode}")
        if reason:
            require(reason.lower() in result.stderr.lower(), f"wrong refusal stage: {result.stderr}")
        print(json.dumps({"case": case, "uid": uid, "effectiveGID": gid, "supplementary": groups,
                          "operation": "write" if write else "list", "exit": result.returncode,
                          "expectedSuccess": success, "refusalStage": reason}), flush=True)
        return result.stdout

    def start(mask="022", refusal=None):
        log_path = runtime / f"daemon-{len(processes)}.log"
        log = open(log_path, "wb")
        process = subprocess.Popen(identity(service, pwd.getpwuid(service).pw_gid, [admin]) +
                                   ["/bin/sh", "-c", 'umask "$1"; shift; exec "$@"', "sh", mask,
                                    str(binary), "daemon", "run"], env=environment(service), stdout=log, stderr=log)
        log.close()
        processes.append(process)
        for _ in range(200):
            if process.poll() is not None:
                output = log_path.read_text(errors="replace")
                require(refusal is not None,
                        f"daemon startup failed: exit={process.returncode}; {log_path}\n{output}")
                name, message, path = refusal
                matches = check_startup_refusal(name, process.returncode, output, message, path)
                print(json.dumps({"case": name, "exit": process.returncode, "log": str(log_path),
                                  "expectedRefusal": message, "path": str(path) if path else None,
                                  "observedRefusal": matches}), flush=True)
                return
            if endpoint.exists() and stat.S_ISSOCK(endpoint.lstat().st_mode):
                if refusal is None:
                    # Binding precedes NIO listen; wait for the real production CLI handshake.
                    result = run(service, pwd.getpwuid(service).pw_gid, [admin], ["api-key", "list"])
                    if result.returncode == 0:
                        return
            time.sleep(0.05)
        require(False, f"daemon startup did not reach expected state: {refusal}; {log_path}\n"
                + log_path.read_text(errors="replace"))

    def stop():
        for process in processes:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()

    try:
        for uid in homes:
            # Record actual process identity and prove capability before starting Post.
            result = subprocess.run(identity(uid, pwd.getpwuid(uid).pw_gid, []) + ["id"],
                                    capture_output=True, text=True, timeout=5, check=True)
            print(result.stdout.strip(), flush=True)
            config(uid, pin=uid != service, group=case != "unset")
        if case == "negative":
            config(service, adminGroup=" ")
            start(refusal=("blank adminGroup", "is not a group on this system", None))
            config(service, adminGroup="post-no-such-group-96")
            start(refusal=("unknown adminGroup", "is not a group on this system", None))
            config(service)
            endpoint.parent.mkdir(parents=True)
            for path in [endpoint.parent.parent, endpoint.parent]:
                os.chown(path, service, admin)
                os.chmod(path, 0o750)
            endpoint.symlink_to("/dev/null")
            start(refusal=("symlink endpoint", "it is not a socket", endpoint))
            endpoint.unlink()
            endpoint.write_text("planted file")
            start(refusal=("regular file endpoint", "it is not a socket", endpoint))
            endpoint.unlink()
            planted = socket.socket(socket.AF_UNIX)
            planted.bind(str(endpoint))
            planted.close()
            os.chown(endpoint, outsider, pwd.getpwuid(outsider).pw_gid)
            start(refusal=("planted socket", f"owner UID {outsider} does not match expected daemon ownership ({service})", endpoint))
            endpoint.unlink()
            # Allow the daemon to open the outsider-owned directory so this tests
            # the ownership refusal, rather than an earlier openat permission error.
            traversal = f"adminGroup {admin} cannot traverse this directory"
            for name, owner, gid, mode, message in [
                    ("wrong directory owner", outsider, admin, 0o755, f"it belongs to user {outsider},"),
                    ("writable directory", service, admin, 0o777, "lets other users create files there"),
                    ("0700 directory", service, admin, 0o700, traversal),
                    ("wrong directory group", service, admin + 1, 0o750, traversal)]:
                os.chown(endpoint.parent, owner, gid)
                os.chmod(endpoint.parent, mode)
                start(refusal=(name, message, endpoint.parent))
            os.chown(endpoint.parent, service, admin)
            os.chmod(endpoint.parent, 0o750)
            os.chmod(runtime, 0o700)
            start(refusal=("inaccessible ancestor", traversal, runtime))
            os.chmod(runtime, 0o755)
            start()
            for invalid in ["", " ", "post-no-such-user-96", -1, 1.5, True, 4294967295]:
                config(member, socketOwner=invalid)
                cli(member, admin, [], False, reason="socketOwner")
            return
        if case == "precreated":
            endpoint.parent.mkdir(parents=True)
            for path in [endpoint.parent.parent, endpoint.parent]:
                os.chown(path, service, admin)
                os.chmod(path, 0o750)
        start(mask="077" if case == "umask" else "000")
        group_enabled = case != "unset"
        for path in [endpoint.parent.parent, endpoint.parent, endpoint]:
            info = path.stat()
            expected = (0o660 if group_enabled else 0o600) if path == endpoint else (0o750 if group_enabled else 0o700)
            require(info.st_uid == service and stat.S_IMODE(info.st_mode) == expected, "startup owner/mode mismatch")
            if group_enabled:
                require(info.st_gid == admin, "startup group mismatch")
            print(json.dumps({"path": str(path), "uid": info.st_uid, "gid": info.st_gid,
                              "mode": oct(stat.S_IMODE(info.st_mode))}), flush=True)
        cli(service, pwd.getpwuid(service).pw_gid, [admin], True)
        if case == "replacement":
            # An untrusted distinct UID tries both containing-directory and endpoint
            # replacement while the production CLI is between separate requests.
            for target in [endpoint.parent.parent, endpoint.parent, endpoint]:
                for operation in ["rename", "unlink"]:
                    python = "import os,sys; p=sys.argv[1]; " + ("os.rename(p,p+'.replaced')" if operation == "rename" else "os.unlink(p)")
                    result = subprocess.run(identity(outsider, pwd.getpwuid(outsider).pw_gid, []) +
                                            [sys.executable, "-c", python, str(target)], capture_output=True, timeout=5)
                    require(result.returncode != 0, "untrusted replacement succeeded")
                    cli(member, admin, [], True)
            return
        cli(member, admin, [], group_enabled)
        if group_enabled:
            cli(member, admin, [], True, write=True)
        config(member, pin=False)
        cli(member, admin, [], False, reason="socketOwner" if group_enabled else None)
        config(member)
        before = cli(service, pwd.getpwuid(service).pw_gid, [admin], True)
        cli(member, pwd.getpwuid(member).pw_gid, [admin], False,
            reason="is none of them" if group_enabled else None, write=True)
        after = cli(service, pwd.getpwuid(service).pw_gid, [admin], True)
        require(before == after, "rejected write changed daemon state")
        cli(outsider, pwd.getpwuid(outsider).pw_gid, [], False)
        config(0, pin=True)
        cli(0, 0, [], True)
        config(0, pin=False)
        cli(0, 0, [], False, reason="socketOwner")
    finally:
        stop()
        # Keep the isolated fixture and daemon logs for the managed run evidence.
        print("fixture evidence: " + str(runtime), flush=True)


if __name__ == "__main__":
    main()
