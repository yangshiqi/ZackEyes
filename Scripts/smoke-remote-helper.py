#!/usr/bin/env python3
"""Run on the target architecture, without any Swift toolchain in PATH."""
from datetime import datetime, timedelta, timezone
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
    staged_codex = codex.with_suffix('.ready')
    staged_codex.write_text(
        f'#!{sys.executable}\n'
        'import json, os, sys, time\n'
        'if pidfile := os.environ.get("ZACKEYES_SMOKE_PIDFILE"):\n'
        '    child = os.fork()\n'
        '    if child:\n'
        '        os.waitpid(child, 0)\n'
        '        sys.exit(0)\n'
        '    with open(pidfile, "w") as marker: marker.write(f"{os.getppid()} {os.getpid()}")\n'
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
    staged_codex.chmod(0o700)
    home = Path(directory) / 'home'
    profile = home / '.claude'
    projects = profile / 'projects'
    projects.mkdir(parents=True)
    (projects / 'fixture.jsonl').write_text(json.dumps({
        'type': 'assistant', 'sessionId': 'fixture', 'cwd': '/work/fixture',
        'timestamp': datetime.now(timezone.utc).isoformat(timespec='milliseconds').replace('+00:00', 'Z'),
        'message': {'id': 'fixture', 'model': 'claude-fixture', 'usage': {'input_tokens': 3, 'output_tokens': 7}},
    }) + '\n')
    older = datetime.now(timezone.utc) - timedelta(days=7)
    old_stamp = older.isoformat(timespec='milliseconds').replace('+00:00', 'Z')
    archive = projects / 'archive.jsonl'
    archive.write_text(''.join(json.dumps({
        'type': 'assistant', 'sessionId': 'archived', 'timestamp': old_stamp,
        'message': {'id': f'old-{index}', 'model': 'claude-fixture', 'usage': {'input_tokens': 5, 'output_tokens': 2}},
    }) + '\n' for index in range(300)))
    os.utime(archive, (older.timestamp(), older.timestamp()))
    settings = home / '.zackeyes'
    settings.mkdir()
    (settings / 'remote.json').write_text(json.dumps({'codexExecutable': str(codex), 'codexPath': '/usr/bin:/bin'}))
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), CLAUDE_CONFIG_DIR=str(profile),
               CODEX_HOME=str(home / '.codex'), PATH='/usr/bin:/bin')
    help_text = subprocess.check_output([binary, '--help'], env=env, text=True, timeout=10)
    assert 'zackeyes --stream' in help_text
    process = subprocess.Popen([binary, '--stream'], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            quota_seen = usage_seen = False
            deadline = time.monotonic() + 80
            while time.monotonic() < deadline:
                assert selector.select(timeout=15), 'Missing snapshot'
                frame = process.stdout.readline(1_048_577)
                if not frame:
                    returncode = process.wait(timeout=5)
                    detail = process.stderr.read(2048).decode(errors='replace')
                    raise AssertionError(f'Helper exited before a snapshot ({returncode}): {detail}')
                assert len(frame) <= 1_048_576 and frame.endswith(b'\n'), 'Invalid snapshot framing'
                snapshot = json.loads(frame)
                assert snapshot['version'] == 1 and isinstance(snapshot['sessions'], list)
                if staged_codex.exists():
                    assert 'codex_quota' not in snapshot, 'Unexpected quota before installing the fixture'
                    staged_codex.rename(codex)
                if 'codex_quota' in snapshot:
                    quota = snapshot['codex_quota']
                    assert quota['seven_day']['used_percent'] == 23 and 'five_hour' not in quota
                    quota_seen = True
                if snapshot.get('usage'):
                    assert snapshot.get('usage_source')
                    if not usage_seen:
                        assert snapshot['usage'][0]['input'] == 3 and snapshot['usage'][0]['output'] == 7
                    usage_seen = True
                if quota_seen and usage_seen:
                    break
            else:
                raise AssertionError(f'Missing fixture data: quota={quota_seen}, usage={usage_seen}')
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
    with subprocess.Popen([binary, '--stream'], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                          env=dict(env, ZACKEYES_SMOKE_PIDFILE=str(marker))) as process:
        try:
            deadline = time.monotonic() + 10
            while (not marker.exists() or not marker.stat().st_size) and time.monotonic() < deadline:
                time.sleep(0.05)
            launcher, child = map(int, marker.read_text().split())
            assert os.getpgid(child) == launcher
            process.terminate()
            returncode = process.wait(timeout=5)
            if returncode != 0:
                error = process.stderr.read(4096).decode(errors='replace')
                raise AssertionError(f'Helper did not stop during account refresh ({returncode}): {error}')
            pids = [launcher, child]
            until = time.monotonic() + 2
            while pids:
                still_running = []
                for pid in pids:
                    state = subprocess.run(['/bin/ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True)
                    if state.stdout.strip() and not state.stdout.strip().startswith('Z'):
                        still_running.append(pid)
                pids = still_running
                if not pids:
                    break
                assert time.monotonic() < until, f'Codex app-server processes {pids} survived helper shutdown'
                time.sleep(0.05)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
print('PASS native helper --help, protocol-v1 sessions, Codex discovery after startup, token usage and clean process-group shutdown')
