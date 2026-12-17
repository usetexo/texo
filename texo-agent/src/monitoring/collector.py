"""Configurable, bounded probe collector. Scheduling/authorization belongs to the agent."""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import urllib.error
import urllib.request

LIMIT = 65536


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def select(value, path):
    for key in path:
        value = value[key]
    return value


def command(probe):
    argv = probe['argv']
    if not isinstance(argv, list) or not argv or not all(isinstance(x, str) for x in argv):
        raise ValueError('argv must be a nonempty string array')
    with tempfile.TemporaryFile() as stdout, tempfile.TemporaryFile() as stderr:
        # A separate process group lets a timeout clean up descendants too.
        import signal
        child = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr, start_new_session=True)
        try:
            code = child.wait(timeout=timeout(probe))
        except BaseException:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            child.wait()
            raise
        if code:
            raise ValueError('probe command exited %d' % code)
        stdout.seek(0)
        raw = stdout.read(LIMIT + 1)
        if len(raw) > LIMIT:
            raise ValueError('probe JSON exceeds 64 KiB')
        wrapper = json.loads(raw)
        if isinstance(wrapper, dict) and wrapper.get('exit_code', 0) != 0:
            raise ValueError('remote wrapper failed')
        value = select(wrapper, probe.get('result_path', []))
        if not isinstance(value, dict) or not value:
            raise ValueError('probe result is missing or empty')
        if value.get('fatal') or value.get('error'):
            raise ValueError('probe reported collection failure')
        return value


def timeout(probe):
    seconds = probe.get('timeout_seconds', 5)
    if not isinstance(seconds, (float, int)) or not 0 < seconds <= 60:
        raise ValueError('timeout_seconds must be within (0, 60]')
    return seconds


def collect(probe):
    out = {'name': probe['name'], 'at': now(), 'source': probe.get('source', probe['name']),
           'kind': probe.get('kind', 'service_health'), 'collection_status': 'failed', 'health': 'unknown'}
    started = time.monotonic()
    try:
        if probe['type'] == 'not_applicable':
            out.update(collection_status='not_applicable', health='not_applicable')
        elif probe['type'] == 'http':
            url = probe['url']
            from urllib.parse import urlsplit
            parsed = urlsplit(url)
            if parsed.scheme not in ('http', 'https') or parsed.username or parsed.password:
                raise ValueError('HTTP probe needs an HTTP(S) URL without credentials')
            try:
                response = urllib.request.urlopen(url, timeout=timeout(probe))
            except urllib.error.HTTPError as error:
                response = error
            with response:
                body = response.read(LIMIT + 1)
                status = response.code
            out.update(collection_status='ok', health='healthy' if status == probe.get('expected_status', 200) else 'unhealthy',
                       measurements={'http_status': status, 'body_sha256': hashlib.sha256(body).hexdigest(),
                                     'body_truncated': len(body) > LIMIT})
        elif probe['type'] == 'command':
            value = command(probe)
            collection = value.get('collection_status', 'ok')
            health = value.get('health', 'unknown')
            if collection not in ('ok', 'failed', 'not_applicable') or health not in ('healthy', 'unhealthy', 'unknown', 'not_applicable'):
                raise ValueError('invalid collection_status or health')
            out.update(collection_status=collection, health=health, measurements=value)
            if collection == 'failed':
                out['health'] = 'unknown'
            elif collection == 'not_applicable':
                out['health'] = 'not_applicable'
            elif probe.get('assertions'):
                operators = {'eq': lambda a, b: a == b, 'ne': lambda a, b: a != b,
                             'lt': lambda a, b: a < b, 'le': lambda a, b: a <= b,
                             'gt': lambda a, b: a > b, 'ge': lambda a, b: a >= b}
                checks = [operators[a['op']](select(value, a['path']), a['expected']) for a in probe['assertions']]
                out['health'] = 'healthy' if all(checks) else 'unhealthy'
            if 'stage' in value:
                out['stage'] = value['stage']
        else:
            raise ValueError('unknown probe type')
    except Exception as error:
        # Do not print stderr, response bodies, argv, URLs or credentials.
        out.update(collection_status='failed', health='unknown', collection_error=type(error).__name__)
    out['elapsed_ms'] = round((time.monotonic() - started) * 1000)
    return out


def sample(config):
    rows = []
    for target in config['targets']:
        probes = target.get('probes')
        if probes is None:
            probes = config['roles'][target['role']]
        if not probes:
            raise ValueError('target must have explicit probes')
        for probe in probes:
            row = collect(probe)
            row.update(target=target['name'], role=target.get('role'))
            rows.append(row)
    if not rows:
        raise ValueError('no configured targets')
    return {'at': now(), 'probes': rows}


def private_write(path, value, append=False):
    flags = os.O_WRONLY | os.O_CREAT | (os.O_APPEND if append else os.O_TRUNC) | os.O_NOFOLLOW
    fd = os.open(path, flags, 0o600)
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, 'w') as stream:
        stream.write(json.dumps(value, ensure_ascii=False) + '\n')


def run(config, output, rounds=1, interval=20):
    output = Path(output)
    if output.is_symlink():
        raise ValueError('output directory must not be a symlink')
    output.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(output, 0o700)
    previous = None
    summary_path = output / 'summary.json'
    if summary_path.exists():
        if summary_path.is_symlink():
            raise ValueError('summary must not be a symlink')
        previous = json.loads(summary_path.read_text())
    last_emitted = (previous or {}).get('last_emitted_epoch', 0)
    exit_code = 0
    for index in range(rounds):
        raw = sample(config)
        private_write(output / 'samples.jsonl', raw, append=True)
        rows = [{k: row[k] for k in ('target', 'role', 'name', 'kind', 'collection_status', 'health', 'source')}
                | ({'stage': row['stage']} if 'stage' in row else {}) for row in raw['probes']]
        changed = previous is None or previous['probes'] != rows
        heartbeat = time.time() - last_emitted >= config.get('heartbeat_seconds', 60)
        summary = {'at': raw['at'], 'probes': rows, 'changed': changed,
                   'last_emitted_epoch': time.time() if changed or heartbeat else last_emitted}
        if changed or heartbeat:
            event = summary
            if len(json.dumps(event, ensure_ascii=False).encode()) > 7500:
                event = {'at': raw['at'], 'changed': changed, 'probes_truncated': True, 'probe_count': len(rows),
                         'collection_failures': sum(row['collection_status'] == 'failed' for row in rows),
                         'unhealthy': sum(row['health'] == 'unhealthy' for row in rows),
                         'unknown': sum(row['health'] == 'unknown' for row in rows), 'raw_samples': 'samples.jsonl'}
            print("TEXO_MONITOR_EVENT " + json.dumps(event, ensure_ascii=False), flush=True)
            last_emitted = summary['last_emitted_epoch']
        private_write(summary_path, summary)
        previous = summary
        failed = any(row['collection_status'] == 'failed' for row in rows)
        unhealthy = any(row['health'] == 'unhealthy' for row in rows)
        exit_code = max(exit_code, 2 if failed else 1 if unhealthy else 0)
        if index + 1 < rounds:
            time.sleep(interval)
    print('TEXO_CHECK_RESULT ' + json.dumps({'id': 'monitor-collection', 'expected': 'all applicable probes collected',
          'observed': 'collection failure' if exit_code == 2 else 'collected; inspect separate service health', 'passed': exit_code != 2}), flush=True)
    return exit_code


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', required=True)
    parser.add_argument('--output', required=True)
    parser.add_argument('--rounds', type=int, default=1)
    parser.add_argument('--interval', type=int, default=20)
    args = parser.parse_args()
    if not 1 <= args.rounds <= 1000 or not 1 <= args.interval <= 3600:
        parser.error('rounds must be 1–1000; interval must be 1–3600')
    raise SystemExit(run(json.loads(Path(args.config).read_text()), args.output, args.rounds, args.interval))
