#!/usr/bin/env python3
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time

TIMEOUT = 10
PREVIOUS = dict(accessToken='synthetic-old', refreshToken='synthetic-old-refresh',
                deviceId='synthetic-old-device', savedAt='1970-01-01T00:00:00.000Z')
NEW = dict(accessToken='synthetic-new', refreshToken='synthetic-refresh',
           deviceId='synthetic-device', savedAt='1970-01-01T00:00:00.000Z')


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def ready_line(process):
    deadline = time.monotonic() + TIMEOUT
    data = bytearray()
    while len(data) < 128:
        if not select.select([process.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
            raise TimeoutError('QR did not reach its barrier')
        byte = os.read(process.stdout.fileno(), 1)
        if byte == b'\n':
            return data.decode('ascii')
        if not byte:
            break
        data.extend(byte)
    raise RuntimeError(f'missing or malformed ready line: {data!r}')


def scenario(helper, scratch, name, gate, mode, logout, expected, start=PREVIOUS):
    with tempfile.TemporaryDirectory(dir=scratch, prefix='case-') as base:
        state = Path(base) / 'state.json'
        state.write_text(json.dumps(dict(generation=1, credentials=start)))
        args = [helper, 'qr', base, gate, mode]
        with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, bufsize=0) as qr:
            try:
                ready = ready_line(qr)
                require(ready == f'ready {gate} {qr.pid} 1', f'{name}: {ready!r}')
                logout_pid = 'none'
                if logout:
                    cleared = subprocess.run([helper, 'logout', base], capture_output=True,
                                             check=True, timeout=TIMEOUT, text=True)
                    tag, logout_pid = cleared.stdout.split()
                    require(tag == 'logout' and int(logout_pid) != qr.pid and not cleared.stderr,
                            f'{name}: {cleared!r}')
                    mark = state.read_bytes()
                    snapshot = json.loads(mark)
                    require(snapshot['generation'] == 2 and snapshot.get('credentials') is None,
                            f'{name}: logout did not publish the fixture tombstone before release')
                out, err = qr.communicate(input=b'continue\n', timeout=TIMEOUT)
                require((qr.returncode, out, err) == (0, f'result {expected}\n'.encode(), b''),
                        f'{name}: got {(qr.returncode, out, err)!r}')
                final = json.loads(state.read_bytes())
                saved = expected == 'saved'
                require((final['generation'], final.get('credentials')) ==
                        ((3 if logout and saved else 2), (NEW if saved else None)),
                        f'{name}: unexpected final generation or credential record')
                if logout and not saved:
                    require(state.read_bytes() == mark, f'{name}: losing QR modified tombstone bytes')
                print(f"{name}: qr_pid={qr.pid} logout_pid={logout_pid} gate={gate} observed=1 "
                      f"result={expected} generation={final['generation']} session={'synthetic-new' if saved else 'empty'}", flush=True)
            finally:
                if qr.poll() is None:
                    qr.kill()
                    qr.wait(timeout=TIMEOUT)


if __name__ == '__main__':
    binary, root = sys.argv[1:]
    scenario(binary, root, 'uncontended', 'beforeSave', 'checked', False, 'saved')
    scenario(binary, root, 'early-checked', 'afterSnapshot', 'checked', True, 'qr-credentials-changed')
    scenario(binary, root, 'early-empty-checked', 'afterSnapshot', 'checked', True, 'qr-credentials-changed', start=None)
    scenario(binary, root, 'gap-unchecked', 'beforeSave', 'unchecked', True, 'saved')
    scenario(binary, root, 'gap-checked', 'beforeSave', 'checked', True, 'qr-credentials-changed')
    scenario(binary, root, 'empty-unchecked', 'beforeSave', 'unchecked', True, 'saved', start=None)
    scenario(binary, root, 'empty-checked', 'beforeSave', 'checked', True, 'qr-credentials-changed', start=None)
