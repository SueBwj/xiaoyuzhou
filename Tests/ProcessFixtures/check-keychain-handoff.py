#!/usr/bin/env python3
import json
import os
import pathlib
import selectors
import subprocess
import sys
import tempfile

binary, parent = sys.argv[1:]


def assert_clean(*texts):
    for text in texts:
        for secret in ("probe-access-v1", "probe-refresh-v1", "probe-access-v2", "probe-refresh-v2", "PROBE-DEVICE-1", "probe-uid-1"):
            assert secret not in text, f"Secret {secret} leaked in {text!r}"


def run(mode, root):
    res = subprocess.run([binary, mode, str(root)], capture_output=True, text=True, timeout=30)
    assert_clean(res.stdout, res.stderr)
    lines = res.stdout.splitlines()
    assert lines and lines[0].startswith("exit "), lines
    code = int(lines[0].split()[1])
    payload = json.loads("\n".join(lines[1:]))
    return code, payload


def coord_state(root):
    return json.loads((root / "coord" / "state").read_text())


def refresh_calls(root):
    p = root / "refresh-calls"
    return p.read_text().splitlines() if p.exists() else []


# 1. Login -> reuse across processes -> 401 single refresh -> reuse refreshed -> logout -> status not_logged_in
with tempfile.TemporaryDirectory(prefix="kc-roundtrip-", dir=parent) as tmp:
    root = pathlib.Path(tmp)
    c, p = run("login", root)
    assert c == 0 and p.get("status") == "session_established" and p.get("keychain_synchronizable") is False, (c, p)
    assert coord_state(root)["generation"] == 1
    assert_clean((root / "coord" / "state").read_text())

    c, p = run("ok", root)
    assert c == 0 and p["authenticated"] is True and p["probe"] == "ok" and p["refreshed"] is False
    assert coord_state(root)["generation"] == 1

    c, p = run("expire", root)
    assert c == 0 and p["authenticated"] is True and p["probe"] == "ok" and p["refreshed"] is True
    assert coord_state(root)["generation"] == 2
    assert refresh_calls(root) == ["refresh"]

    c, p = run("expire", root)
    assert c == 0 and p["authenticated"] is True and p["refreshed"] is False
    assert refresh_calls(root) == ["refresh"]

    c, p = run("logout", root)
    assert c == 0 and p["status"] == "logged_out" and p["had_session"] is True and p["revocation"] == "local_only"
    assert coord_state(root)["generation"] == 3

    c, p = run("ok", root)
    assert c == 0 and p["authenticated"] is False and p["status"] == "not_logged_in"

# 2. Concurrent refresh claim & logout fence across processes
with tempfile.TemporaryDirectory(prefix="kc-fence-", dir=parent) as tmp:
    root = pathlib.Path(tmp)
    c, _ = run("login", root)
    assert c == 0

    worker = subprocess.Popen([binary, "hold-refresh", str(root)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        with selectors.DefaultSelector() as sel:
            sel.register(worker.stdout, selectors.EVENT_READ)
            assert sel.select(timeout=30)
        assert worker.stdout.readline().strip() == "claimed"
        assert coord_state(root).get("claim") is not None

        # Contender sees active claim and is refused without calling /app_auth_tokens.refresh
        c2, p2 = run("expire", root)
        assert c2 == 1 and p2["code"] == "REFRESH_FAILED"
        assert refresh_calls(root) == ["refresh"]

        # Logout clears Keychain and advances generation tombstone
        c3, p3 = run("logout", root)
        assert c3 == 0 and p3["revocation"] == "local_only"
        assert coord_state(root)["generation"] == 2 and coord_state(root).get("claim") is None

        # Stale worker resumes and fails commit cleanly without resurrecting session
        worker.stdin.write("continue\n")
        worker.stdin.flush()
        out, err = worker.communicate(timeout=30)
        assert_clean(out, err)
        lines = out.splitlines()
        assert lines[0] == "exit 1"
        assert json.loads("\n".join(lines[1:]))["code"] == "REFRESH_FAILED"

        c4, p4 = run("ok", root)
        assert c4 == 0 and p4["authenticated"] is False and p4["status"] == "not_logged_in"
    finally:
        if worker.poll() is None:
            worker.kill()
            worker.communicate()

# 3. Crash mid-refresh retains pending claim so contender cannot replay refresh
with tempfile.TemporaryDirectory(prefix="kc-crash-", dir=parent) as tmp:
    root = pathlib.Path(tmp)
    c, _ = run("login", root)
    assert c == 0
    crashed = subprocess.run([binary, "crash", str(root)], capture_output=True, text=True, timeout=30)
    assert crashed.returncode == 23
    assert coord_state(root).get("claim") is not None
    assert refresh_calls(root) == ["refresh"]

    c2, p2 = run("expire", root)
    assert c2 == 1 and p2["code"] == "REFRESH_FAILED"
    assert refresh_calls(root) == ["refresh"]

print("Keychain cross-process handoff passed")
