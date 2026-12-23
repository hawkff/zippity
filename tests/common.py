"""What the test scripts share."""
import json
from pathlib import Path
import subprocess
import tempfile

BINARY = Path(__file__).resolve().parents[1] / 'target/debug/zippity'


def call(op, good=True, env=None, **values):
    """Sends one request and returns the helper's result, or the error of one that must fail."""
    result = subprocess.run([BINARY], input=json.dumps({'op': op, **values}).encode(), capture_output=True, timeout=120, env=env)
    assert (result.returncode == 0) == good, (op, result.stderr.decode())
    # Copies print progress lines before their result.
    return json.loads((result.stdout if good else result.stderr).splitlines()[-1])


def content(archive, revision, member, password=None):
    """What a member holds, copied out."""
    with tempfile.TemporaryDirectory() as out:
        target = Path(out) / 'member'
        call('copy', archive=str(archive), revision=revision, member=member, password=password, destination=str(target))
        return target.read_bytes()


def stored(archive):
    """Member names as the archive stores them, folders included."""
    listing = subprocess.run(['7zz', 'l', '-slt', '-ba', str(archive)], capture_output=True, text=True, check=True).stdout
    return sorted(line[len('Path = '):] for line in listing.splitlines() if line.startswith('Path = '))
