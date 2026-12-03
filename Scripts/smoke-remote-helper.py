#!/usr/bin/env python3
"""Run on the target architecture, without any Swift toolchain in PATH."""
import json
import os
from pathlib import Path
import selectors
import subprocess
import sys
import tempfile
import time

binary = str(Path(sys.argv[1]).resolve())
with tempfile.TemporaryDirectory(prefix='zackeyes-remote-smoke-') as directory:
    codex = Path(directory) / 'codex'
    codex.write_text(
        f'#!{sys.executable}\n'
        'import json, os, sys, time\n'
        'if pidfile := os.environ.get("ZACKEYES_SMOKE_PIDFILE"):\n'
        '    with open(pidfile, "w") as marker: marker.write(str(os.getpid()))\n'
        '    time.sleep(60)\n'
        'init = json.loads(sys.stdin.readline())\n'
        'assert init["method"] == "initialize"\n'
        'print(json.dumps({"id": init["id"], "result": {}}), flush=True)\n'
        'assert json.loads(sys.stdin.readline())["method"] == "initialized"\n'
        'request = json.loads(sys.stdin.readline())\n'
        'assert request["method"] == "account/rateLimits/read"\n'
        'window = {"usedPercent": 23, "windowDurationMins": 10080, "resetsAt": int(time.time()) + 600}\n'
        'quota = {"limitId": "codex", "primary": window}\n'
        'print(json.dumps({"id": request["id"], "result": {"rateLimits": quota}}), flush=True)\n'
    )
    codex.chmod(0o700)
    env = dict(os.environ, PATH=f'{directory}:/usr/bin:/bin')
    help_text = subprocess.check_output([binary, '--help'], env=env, text=True, timeout=10)
    assert 'zackeyes --stream' in help_text
    process = subprocess.Popen([binary, '--stream'], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            for _ in range(3):
                assert selector.select(timeout=15), 'Missing snapshot'
                frame = process.stdout.readline(1_048_577)
                assert len(frame) <= 1_048_576 and frame.endswith(b'\n'), 'Invalid snapshot framing'
                snapshot = json.loads(frame)
                assert snapshot['version'] == 1 and isinstance(snapshot['sessions'], list)
                if 'codex_quota' in snapshot:
                    quota = snapshot['codex_quota']
                    assert quota['seven_day']['used_percent'] == 23 and 'five_hour' not in quota
                    break
            else:
                raise AssertionError('Missing account quota from Codex app-server fixture')
    finally:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
            raise
        process.stdout.close()
        process.stderr.close()
    assert process.returncode == 0, 'Helper did not stop cleanly'
    marker = Path(directory) / 'codex.pid'
    with subprocess.Popen([binary, '--stream'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                          env=dict(env, ZACKEYES_SMOKE_PIDFILE=str(marker))) as process:
        try:
            deadline = time.monotonic() + 10
            while (not marker.exists() or not marker.stat().st_size) and time.monotonic() < deadline:
                time.sleep(0.05)
            child = int(marker.read_text())
            process.terminate()
            assert process.wait(timeout=5) == 0, 'Helper did not stop during account refresh'
            try:
                os.kill(child, 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError('Codex app-server child survived helper shutdown')
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
print('PASS native helper --help, protocol-v1 sessions, account quota and clean shutdown')
