import json
import os
import pathlib
import selectors
import subprocess
import sys
import tempfile

binary = sys.argv[1]


def assert_private(*texts):
    for text in texts:
        assert "synthetic-access" not in text and "synthetic-refresh" not in text
        assert "synthetic-new-access" not in text and "synthetic-new-refresh" not in text


def run(mode, root):
    result = subprocess.run([binary, mode, str(root)], capture_output=True, text=True, timeout=30)
    assert_private(result.stdout, result.stderr)
    return result


def state(root):
    return json.loads((root / "state.json").read_text())


def calls(root):
    path = root / "calls"
    return path.read_text().splitlines() if path.exists() else []


def reads(root):
    path = root / "reads"
    return path.read_text().splitlines() if path.exists() else []


def fresh(root):
    result = run("init", root)
    assert result.returncode == 0, result.stderr


with tempfile.TemporaryDirectory(prefix="refresh-claim-", dir=os.environ["TASK_TEMP"]) as path:
    root = pathlib.Path(path)
    fresh(root)
    first = subprocess.Popen([binary, "crash", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    first_out, first_err = first.communicate(timeout=30)
    assert_private(first_out, first_err)
    assert first.returncode == 23, (first.returncode, first_out, first_err)
    before = state(root)
    assert before["generation"] == 7 and before.get("claim") and calls(root) == ["refresh"]
    second = subprocess.Popen([binary, "crash", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    second_out, second_err = second.communicate(timeout=30)
    assert_private(second_out, second_err)
    assert second.pid != first.pid
    assert second.returncode == 0 and second_out.strip() == "refused", (second.returncode, second_out, second_err)
    assert state(root) == before and calls(root) == ["refresh"]
    assert reads(root) == ["read", "read"]
    print(f"unknown outcome: claimant={first.pid} exited=23 second={second.pid} result=refused refresh_calls=1")

with tempfile.TemporaryDirectory(prefix="refresh-logout-", dir=os.environ["TASK_TEMP"]) as path:
    root = pathlib.Path(path)
    fresh(root)
    worker = subprocess.Popen([binary, "hold", path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(worker.stdout, selectors.EVENT_READ)
            assert selector.select(timeout=30), "refresh did not reach the barrier"
        assert worker.stdout.readline().strip() == "claimed"
        assert state(root).get("claim") and calls(root) == ["refresh"]
        result = run("logout", root)
        assert result.returncode == 0, result.stderr
        worker.stdin.write("x")
        worker.stdin.flush()
        output, error = worker.communicate(timeout=30)
        assert_private(output, error)
        assert worker.returncode == 0 and output.strip() == "failed", (worker.returncode, output, error)
        after = state(root)
        assert after["generation"] == 8 and after.get("credentials") is None and not after.get("claim")
        assert calls(root) == ["refresh"] and reads(root) == ["read"]
        print("logout fence: stale claimant failed, generation=8 session=empty")
    finally:
        if worker.poll() is None:
            worker.kill()
            worker.communicate()

with tempfile.TemporaryDirectory(prefix="refresh-savefail-", dir=os.environ["TASK_TEMP"]) as path:
    root = pathlib.Path(path)
    fresh(root)
    first = run("savefail", root)
    assert first.returncode == 0 and first.stdout.strip() == "failed", (first.returncode, first.stdout, first.stderr)
    before = state(root)
    assert before["generation"] == 7 and before.get("claim") and calls(root) == ["refresh"]
    second = run("crash", root)
    assert second.returncode == 0 and second.stdout.strip() == "refused", (second.returncode, second.stdout, second.stderr)
    assert state(root) == before and calls(root) == ["refresh"]
    assert reads(root) == ["read", "read"]
    print("save failure: pending claim retained, retry refused, refresh_calls=1")

with tempfile.TemporaryDirectory(prefix="refresh-success-", dir=os.environ["TASK_TEMP"]) as path:
    root = pathlib.Path(path)
    fresh(root)
    first = run("success", root)
    assert first.returncode == 0 and first.stdout.strip() == "saved", (first.returncode, first.stdout, first.stderr)
    after = state(root)
    assert after["generation"] == 8 and not after.get("claim")
    assert after["credentials"]["accessToken"] == "synthetic-new-access"
    second = run("crash", root)
    assert second.returncode == 0 and second.stdout.strip() == "refused", (second.returncode, second.stdout, second.stderr)
    assert state(root) == after and calls(root) == ["refresh"]
    assert reads(root) == ["read", "read", "read"]
    print("successful replacement: generation=8, stale generation refused, refresh_calls=1")

with tempfile.TemporaryDirectory(prefix="refresh-saveunknown-", dir=os.environ["TASK_TEMP"]) as path:
    root = pathlib.Path(path)
    fresh(root)
    first = run("saveunknown", root)
    assert first.returncode == 0 and first.stdout.strip() == "failed", (first.returncode, first.stdout, first.stderr)
    after = state(root)
    assert after["generation"] == 8 and not after.get("claim")
    second = run("crash", root)
    assert second.returncode == 0 and second.stdout.strip() == "refused", (second.returncode, second.stdout, second.stderr)
    assert state(root) == after and calls(root) == ["refresh"] and reads(root) == ["read", "read"]
    print("uncertain save: caller fails, stale generation refused, refresh_calls=1")

with tempfile.TemporaryDirectory(prefix="refresh-concurrent-", dir=os.environ["TASK_TEMP"]) as path:
    root = pathlib.Path(path)
    fresh(root)
    worker = subprocess.Popen([binary, "hold", path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(worker.stdout, selectors.EVENT_READ)
            assert selector.select(timeout=30), "refresh did not reach the barrier"
        assert worker.stdout.readline().strip() == "claimed"
        contender = run("crash", root)
        assert contender.returncode == 0 and contender.stdout.strip() == "refused", (contender.returncode, contender.stdout, contender.stderr)
        assert calls(root) == ["refresh"]
        worker.stdin.write("x")
        worker.stdin.flush()
        output, error = worker.communicate(timeout=30)
        assert_private(output, error)
        assert worker.returncode == 0 and output.strip() == "saved", (worker.returncode, output, error)
        assert state(root)["generation"] == 8 and calls(root) == ["refresh"]
        assert reads(root) == ["read", "read", "read"]
        print("concurrent claim: contender refused while claimant completes, refresh_calls=1")
    finally:
        if worker.poll() is None:
            worker.kill()
            worker.communicate()

with tempfile.TemporaryDirectory(prefix="refresh-aba-", dir=os.environ["TASK_TEMP"]) as path:
    root = pathlib.Path(path)
    fresh(root)
    worker = subprocess.Popen([binary, "hold-read", path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(worker.stdout, selectors.EVENT_READ)
            assert selector.select(timeout=30), "read did not reach the snapshot barrier"
        assert worker.stdout.readline().strip() == "snapshot"
        for mode in ("logout", "relogin"):
            result = run(mode, root)
            assert result.returncode == 0, result.stderr
        before = state(root)
        assert before["generation"] == 9 and not before.get("claim")
        worker.stdin.write("x")
        worker.stdin.flush()
        output, error = worker.communicate(timeout=30)
        assert_private(output, error)
        assert worker.returncode == 0 and output.strip() == "refused", (worker.returncode, output, error)
        assert state(root) == before and calls(root) == [] and reads(root) == ["read"]
        print("generation ABA: identical replacement session refuses stale snapshot, refresh_calls=0")
    finally:
        if worker.poll() is None:
            worker.kill()
            worker.communicate()
