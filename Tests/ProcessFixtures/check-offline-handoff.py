import os
import pathlib
import subprocess
import sys
import tempfile

probe, parent = sys.argv[1:]

def call(mode, root):
    return subprocess.run([probe, mode, str(root)], text=True, capture_output=True, check=True).stdout.splitlines()

def new_store():
    root = pathlib.Path(tempfile.mkdtemp(dir=parent))
    assert call('login', root) == ['login']
    assert os.stat(root / 'state').st_mode & 0o777 == 0o600
    return root

root = new_store()
assert call('read', root) == ['read', 'refresh', 'read', 'success', 'generation 2']
assert call('read', root) == ['read', 'refresh', 'read', 'success', 'generation 3']

root = new_store()
assert call('forbidden', root) == ['read', 'failure', 'generation 1']
assert call('challenge', root) == ['read', 'failure', 'generation 1']

root = new_store()
crashed = subprocess.run([probe, 'crash', str(root)], text=True, capture_output=True)
assert crashed.returncode == 23 and crashed.stdout.splitlines() == ['read', 'refresh']
assert call('read', root) == ['read', 'failure', 'generation 1']

for mode, generation in [('savefail', 1), ('saveunknown', 2)]:
    root = new_store()
    assert call(mode, root) == ['read', 'refresh', 'failure', f'generation {generation}']
    if mode == 'savefail':
        assert call('read', root) == ['read', 'failure', 'generation 1']

root = new_store()
held = subprocess.Popen([probe, 'hold', str(root)], text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=1)
assert [held.stdout.readline().strip() for _ in range(3)] == ['read', 'refresh', 'claimed']
assert call('read', root) == ['read', 'failure', 'generation 1']
assert call('logout', root) == ['logout']
assert call('relogin', root) == ['login']
held.stdin.write('continue\n')
held.stdin.flush()
assert held.stdout.read().splitlines() == ['failure', 'generation 3']
assert held.wait() == 0
assert call('read', root) == ['read', 'refresh', 'read', 'success', 'generation 4']
print('Offline login-to-refresh handoff passed')
