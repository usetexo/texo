"""Fail-closed chat checks and source/application-bound release evidence."""
import argparse
import concurrent.futures
from contextlib import ExitStack, contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

import build_cache

DEFAULT_CASES = dict(chatmvvm=38, claudeactivity=38, clauderedraw=13, feedback=30, agentscreenshot=20, agentecho=24, workspacepresentation=42, folderprojection=29, creationworkspace=85, agentlaunch=65, workspacework=30, syncwork=20, files=17, gitrefresh=24, transcriptupdates=19, snapshotwork=20, nativelist=44, nativescrollwork=50, userbubble=61, toolheader=18, scrolljitter=16, continuousfollow=43, bottomarrival=126, imagebottom=132, scrollwork=14, scrollcontroller=45, scrollsettlement=52,
    historyscroll=7, historyloading=53, agenthistory=24, scrollrefresh=10, scrollbottom=14, manualbottom=8, scrolltop=17,
    panestate=49, panetail=10, panestream=3, agentsubtasks=33, agenttodo=9,
    backgroundtasks=16, agentfiles=12, agentfileactions=26, agentimage=7, agentasyncinput=2,
    agentmcpapproval=5, agentapproval=42, agentcomposer=8, savedprompts=18, ctxagenteffort=18, agentmodelmenu=81,
    panelsync=21, agentorder=19, markdowndetails=25, markdownimage=9, visualize=21,
    word=17, prose=27, nativeprose=8, nativemarkdowntable=20, agentlink=67, prosehitbounds=5, toolpreviewwork=5, agentshot=1,
    sidebarreuse=21, layout=69, workspace=51, ctxmenu=21, newitem=5, note=12, drag=17, temporary=10, prosegeometry=10, proseappend=7, feedbackwork=7, sidebarupdatework=30, folderdel=33, archive=14, **{'archive-sidebar-work': 14})
CASES = [('default', mode, count) for mode, count in DEFAULT_CASES.items()] + [
    ('textkit', mode, DEFAULT_CASES[mode]) for mode in
    ('agentecho', 'transcriptupdates', 'scrolljitter', 'scrollwork', 'historyscroll', 'historyloading', 'panestate', 'panestream', 'markdowndetails')]
# These functional probes cover repeated arrival scenarios at multiple widths.
# Bound their whole-process runtime separately from the unchanged latency checks.
PROBE_TIMEOUTS = {'bottomarrival': 120, 'imagebottom': 120}
STEPS = ('architecture', 'gate-tests', 'build', 'core-tests')
TOOL_DIR = Path(__file__).resolve().parent
OPTIONAL_STEP_SCRIPTS = (
    ('architecture', 'check-chat-mvvm.py'),
    ('gate-tests', 'test-chat-checks.py'),
)
CORE_MINIMUM = 760
GATE_MINIMUM = 20
# Audited functional cases use per-process models or off-screen controls. New
# cases stay serial until reviewed; timing, scrolling, focus, desktop capture and
# shared desktop interaction cases never overlap this worker pool.
PARALLEL_MODES = frozenset(('chatmvvm', 'agentecho', 'agentsubtasks', 'agenttodo',
    'backgroundtasks', 'agentmcpapproval', 'ctxagenteffort',
    'panelsync', 'agentorder', 'markdowndetails', 'markdownimage', 'visualize', 'word', 'prose', 'agentlink'))
_execution = threading.local()


def check_profile(env=None):
    value = (os.environ if env is None else env).get('TEXO_MAC_CHECK_PROFILE', 'core')
    if value not in ('core', 'full'):
        raise ValueError('TEXO_MAC_CHECK_PROFILE must be core or full')
    return value


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def paths_digest(root, paths):
    h = hashlib.sha256()
    for path in sorted(paths):
        h.update(os.fsencode(path.relative_to(root)))
        h.update(b'\0')
        if path.is_symlink():
            h.update(b'link\0' + os.fsencode(os.readlink(path)))
        elif path.is_file():
            h.update(b'file\0' + str(path.stat().st_mode & 0o777).encode() + b'\0')
            h.update(bytes.fromhex(digest(path)))
        else:
            h.update(b'missing')
        h.update(b'\0')
    return h.hexdigest()


def git(root, *args):
    return subprocess.check_output(['git', '-C', str(root), *args])


def source_state(root):
    paths = git(root, 'ls-files', '-z', '--cached', '--others', '--exclude-standard').split(b'\0')
    return dict(commit=git(root, 'rev-parse', 'HEAD').decode().strip(),
        dirty=bool(git(root, 'status', '--porcelain', '--untracked-files=all')),
        sha256=paths_digest(root, {root / os.fsdecode(p) for p in paths if p}))


def app_state(app, sha, env=None):
    import edition
    expected_id = edition.resolve(env)['bundle_id']
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    version = info.get('CFBundleVersion', '')
    if (info.get('CFBundleIdentifier') != expected_id
            or info.get('CFBundleExecutable') != 'TexoApp'
            or len(version) < 7 or not sha.startswith(version)):
        raise ValueError('Application does not match the source commit')
    return dict(sha256=paths_digest(app, [p for p in app.rglob('*') if p.is_file() or p.is_symlink()]),
        executable_sha256=digest(app / 'Contents/MacOS/TexoApp'))


def native_test_arch(app):
    # Read the executable, never infer its architecture from build options.
    archs = subprocess.check_output(['lipo', '-archs', str(app / 'Contents/MacOS/TexoApp')], text=True).split()
    host = platform.machine()
    if host not in ('arm64', 'x86_64') or archs != [host]:
        raise ValueError('Running Mac checks requires a native application matching this host')
    if host == 'x86_64' and sys.platform == 'darwin':
        translated = subprocess.check_output(['/usr/sbin/sysctl', '-in', 'sysctl.proc_translated'], text=True)
        if translated.strip() not in ('', '0'):
            raise ValueError('Running Mac checks under Rosetta is not supported')
    return host


def assertions(text):
    return (len(re.findall(r'^\s*(?:PASS\b|✓)', text, re.M)),
            len(re.findall(r'^\s*(?:FAIL\b|✗)', text, re.M)))


def core_count(text):
    matches = re.findall(r'Test run with (\d+) tests? (?:in \d+ suites? )?passed', text)
    if not matches or int(matches[-1]) < CORE_MINIMUM:
        raise ValueError(f'Core tests did not report at least {CORE_MINIMUM} successful Swift Testing tests')
    return int(matches[-1])


def optional_step_script(root, filename):
    tool_root = Path(root) / 'tool'
    candidate = tool_root / filename
    if candidate.is_file():
        return candidate
    if not (tool_root / 'chat_checks.py').is_file():
        bundled = TOOL_DIR / filename
        if bundled.is_file():
            return bundled
    return None


def required_steps(root=None):
    if root is None:
        return list(STEPS)
    steps = [name for name, filename in OPTIONAL_STEP_SCRIPTS if optional_step_script(root, filename)]
    steps.extend(('build', 'core-tests'))
    return steps


def validate_results(report, out, profile='full', root=None):
    check_profile({'TEXO_MAC_CHECK_PROFILE': profile})
    if report.get('schema') != 1 or report.get('status') != 'passed':
        raise ValueError('No completed passing chat check report')
    if report.get('profile', 'full') != profile:
        raise ValueError('Check evidence does not match the requested profile')
    rows = report.get('results', [])
    required = required_steps(root)
    if profile == 'full':
        required += [f'{renderer}-{mode}' for renderer, mode, _ in CASES]
    if len(rows) != len(required) or [r['name'] for r in rows] != required:
        raise ValueError('Incomplete or unexpected check suite')
    for row in rows:
        name = row['name']
        log = out / f'{name}.log'
        if row['exit'] != 0 or digest(log) != row['log_sha256']:
            raise ValueError(f'Failed or changed check log: {name}')
        text = log.read_text()
        if name == 'architecture' and assertions(text) != (1, 0):
            raise ValueError('Architecture guard did not complete')
        if name == 'gate-tests':
            match = re.search(r'Ran (\d+) tests?[\s\S]*\nOK\s*$', text)
            if not match or int(match[1]) < GATE_MINIMUM:
                raise ValueError('Gate self-tests did not complete')
        if name == 'core-tests':
            core_count(text)
        if name not in STEPS:
            renderer, mode, minimum = next(c for c in CASES if f'{c[0]}-{c[1]}' == name)
            passed, failed = assertions(text)
            if failed or passed < minimum:
                raise ValueError(f'Failed or truncated probe: {renderer}/{mode}')


@contextmanager
def evidence_lock(out, mode):
    # Lock the directory itself: it already exists on read-only evidence trees
    # and there's no separate lock file to unlink while another process uses it.
    fd = os.open(out, os.O_RDONLY | os.O_DIRECTORY)
    try:
        try:
            fcntl.flock(fd, mode | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ValueError('Chat check evidence is in use') from error
        yield fd
    finally:
        os.close(fd)


def verify_report(root, app, out, sha, profile=None, env=None):
    with evidence_lock(out, fcntl.LOCK_SH):
        return _verify_report(root, app, out, sha, profile, env)


def _verify_report(root, app, out, sha, profile, env):
    if (out / '.running').exists():
        raise ValueError('Chat checks are still running')
    current = source_state(root)
    if current['dirty'] or current['commit'] != sha:
        raise ValueError('Release checks require a clean tree at the requested commit')
    report = json.loads((out / 'report.json').read_text())
    validate_results(report, out, profile or check_profile(env), root=root)
    if report['source'] != current:
        raise ValueError('Source changed since chat checks completed; run them again')
    if report.get('application') != app_state(app, sha, env=env):
        raise ValueError('Application changed since chat checks completed; run them again')
    if report.get('executable_sha256') != report['application']['executable_sha256']:
        raise ValueError('Report did not test this application executable')
    return report


def run_command(command, root, env, log, timeout, *, pass_fds=()):
    started = time.monotonic()
    with log.open('w') as stream:
        process = subprocess.Popen(command, cwd=root, env=env, stdout=stream,
            stderr=subprocess.STDOUT, start_new_session=True,
            pass_fds=(*build_cache.inherited_fds(env), *pass_fds))
        try:
            cancel = getattr(_execution, 'cancel', None)
            if cancel is None:
                code = process.wait(timeout=timeout)
            else:
                deadline = started + timeout
                while True:
                    if cancel.is_set():
                        raise InterruptedError('probe group cancelled')
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise subprocess.TimeoutExpired(command, timeout)
                    try:
                        code = process.wait(timeout=min(.1, remaining))
                        break
                    except subprocess.TimeoutExpired:
                        continue
        except (subprocess.TimeoutExpired, KeyboardInterrupt, InterruptedError):
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
            stream.write('\nFAIL check timed out or was interrupted\n')
            code = 124
    return dict(name=log.stem, exit=code, log_sha256=digest(log),
        seconds=round(time.monotonic() - started, 3))


@contextmanager
def core_test_environment(inherited, fixture=None, evidence=None):
    # Core singletons initialize persistent stores too. Removing TEXO_HOME alone
    # redirects them into the real default home; always supply a private root.
    with tempfile.TemporaryDirectory(prefix='texo-core-tests-', dir='/tmp') as home:
        env = dict(inherited)
        env['TEXO_HOME'] = home
        for key in ('TEXO_PROFILE_FENCE_FIXTURE', 'TEXO_PROFILE_FENCE_EVIDENCE'):
            env.pop(key, None)
        if fixture is not None:
            if not fixture.is_file() or evidence is None:
                raise ValueError('Missing built profile fence process fixture or evidence path')
            env['TEXO_PROFILE_FENCE_FIXTURE'] = str(fixture)
            env['TEXO_PROFILE_FENCE_EVIDENCE'] = str(evidence)
        yield env


def probe_jobs():
    jobs = int(os.environ.get('TEXO_CHAT_PROBE_JOBS', '2'))
    if not 1 <= jobs <= 4:
        raise ValueError('TEXO_CHAT_PROBE_JOBS must be between 1 and 4')
    return jobs


def probe_environment(root, inherited, release=False):
    env = {k: v for k, v in inherited.items() if not k.startswith('TEXO_')}
    env['TEXO_TEST_SOURCE_ROOT'] = str(root)
    if inherited.get('TEXO_ALLOW_FOCUS_DIAGNOSTICS') == '1':
        env['TEXO_ALLOW_FOCUS_DIAGNOSTICS'] = '1'
    if release:
        try:
            from release_guard import verify
        except ImportError:
            verify = None
        if verify is not None:
            targets = ('texo-external',)
            repo = inherited.get('PROTON_RELEASE_REPO', '').strip()
            target = inherited.get('PROTON_RELEASE_TARGET', '').strip()
            if repo and target in (repo, f'{repo}-macos-oss'):
                targets = (target, 'texo-external')
            try:
                verify(root, env=inherited, targets=targets)
            except ValueError:
                pass
            else:
                # An explicitly requested, locked Mac release includes its required
                # keyboard checks. Ordinary diagnostics still require opt-in.
                env['TEXO_ALLOW_FOCUS_DIAGNOSTICS'] = '1'
    return env


def schedule_probes(cases, execute, completed, jobs):
    """Finish the isolated pool before running any measurement/focus cases."""
    if jobs == 1:
        for case in cases:
            completed(execute(case))
        return
    parallel = [case for case in cases if case[1] in PARALLEL_MODES]
    serial = [case for case in cases if case[1] not in PARALLEL_MODES]
    cancel = threading.Event()
    def worker(case):
        _execution.cancel = cancel
        try:
            if cancel.is_set():
                raise InterruptedError('probe group cancelled')
            return execute(case)
        finally:
            del _execution.cancel
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = [pool.submit(worker, case) for case in parallel]
        try:
            for future in concurrent.futures.as_completed(futures):
                completed(future.result())
        except BaseException:
            cancel.set()
            for future in futures:
                future.cancel()
            raise
    for case in serial:
        completed(execute(case))


def run(root, out, app=None, profile=None):
    profile = check_profile(dict(TEXO_MAC_CHECK_PROFILE=profile)) if profile else check_profile()
    out.mkdir(parents=True, exist_ok=True)
    with evidence_lock(out, fcntl.LOCK_EX) as fd:
        marker = out / '.running'
        # Older runners used an exclusive PID file and did not hold the flock.
        # Only ESRCH proves it safe to reclaim their marker.
        if marker.is_file():
            pid = int(marker.read_text().strip())
            if pid <= 0:
                raise ValueError('Invalid chat check owner PID')
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                marker.unlink()
            else:
                raise FileExistsError(f'Chat checks are still running (PID {pid})')
        # mkdir is atomic and keeps older runners/verifiers out too. With the
        # directory flock held, a leftover directory marks an interrupted run.
        marker.mkdir(exist_ok=True)
        (out / 'report.json').unlink(missing_ok=True)
        try:
            _run(root, out, app, profile, fd)
        finally:
            marker.rmdir()


def _run(root, out, app, profile, evidence_fd):
    started = time.monotonic()
    report = dict(schema=1, status='running', source=source_state(root), results=[],
        profile=profile, ui='not-run' if profile == 'core' else 'off-screen',
        limitation='UI probes were not run' if profile == 'core' else
            'Layout latency is not compositor FPS or physical trackpad acceptance')

    def save():
        temp = out / 'report.json.tmp'
        temp.write_text(json.dumps(report, indent=2, ensure_ascii=False) + '\n')
        temp.replace(out / 'report.json')

    save()  # Invalidate an older pass before starting anything that can fail.
    input_leases = ExitStack()
    try:
        if app and report['source']['dirty']:
            raise ValueError('Release checks require a clean committed source tree')
        if app:
            report['application'] = app_state(app, report['source']['commit'])
        # No inherited probe flags, real sessions, event fixtures or visible-window
        # overrides may affect this fixed off-screen suite.
        env = probe_environment(root, os.environ, release=bool(app) and profile == 'full')
        env['TEXO_MAC_CHECK_PROFILE'] = profile
        if profile == 'core':
            env.pop('TEXO_ALLOW_FOCUS_DIAGNOSTICS', None)
        report['focus_diagnostics_authorized'] = env.get('TEXO_ALLOW_FOCUS_DIAGNOSTICS') == '1'
        if report['focus_diagnostics_authorized']:
            print('[chat-check] dot keyboard ownership may briefly activate the diagnostic app and restore the previous app', flush=True)
        config = 'release' if app else 'debug'
        swift = ['--package-path', str(root / 'app'), '-c', config, '--force-resolved-versions']
        if os.environ.get('TEXO_SWIFT_SCRATCH_PATH'):
            swift += ['--scratch-path', os.environ['TEXO_SWIFT_SCRATCH_PATH']]
        if app:
            arch = native_test_arch(app)
            swift += ['--arch', arch]
        prepared_swift = None
        if app and (root / 'tool/swift_build.py').exists():
            from swift_build import product_inputs, verify as verify_swift
            # Binaries can outlive the source mirror they were built against.
            # Restore the exact inputs and hold their lease until checks finish,
            # so cache pressure cannot remove SwiftPM's working directory.
            # Cache coordination uses the build environment; test subprocesses
            # still receive the sanitized, private-data environment below.
            package, _scratch, _inputs = input_leases.enter_context(product_inputs(root, os.environ))
            prepared_swift = verify_swift(root, config, arch)
            if prepared_swift:
                if Path(prepared_swift['identity']['package']) != package:
                    raise ValueError('Prepared Swift package differs from leased inputs')
                package_index = swift.index('--package-path') + 1
                swift[package_index] = str(package)

        def step(name, command, timeout=600, custom_env=None):
            print(f'[chat-check] {name}', flush=True)
            result = run_command(command, root, custom_env or env, out / f'{name}.log', timeout,
                pass_fds=(evidence_fd,))
            report['results'].append(result)
            save()
            if result['exit']:
                raise ValueError(f'{name} failed; see {out / (name + ".log")}')
            return (out / f'{name}.log').read_text()

        for name, filename in OPTIONAL_STEP_SCRIPTS:
            script = optional_step_script(root, filename)
            if script is not None:
                step(name, [sys.executable, str(script)])
        # Keep compiler caches, but recreate the test bundle so a previous
        # resource seal cannot invalidate the newly linked test executable.
        if prepared_swift:
            swift_bin = Path(prepared_swift['binary_directory'])
            step('build', [sys.executable, str(root / 'tool/swift_build.py'), '--arch', arch,
                '--configuration', config, '--verify'])
        else:
            swift_bin = Path(subprocess.check_output(['swift', 'build', *swift, '--show-bin-path'],
                cwd=root, env=env, text=True).strip())
            test_bundle = swift_bin / 'TexoPackageTests.xctest'
            if test_bundle.exists():
                shutil.rmtree(test_bundle)
            step('build', ['swift', 'build', '--build-tests', *swift])
        # Explicit is required: omitting --no-parallel lets Swift Testing run
        # process/pipe fixtures concurrently despite SwiftPM's displayed default.
        tests = ['swift', 'test', *swift, '--skip-build', '--no-parallel']
        fixture = swift_bin / 'ProfileFenceProcessFixture' if (
            root / 'app/Tests/Fixtures/ProfileFenceProcessFixture.swift').exists() else None
        with core_test_environment(env, fixture, out / 'process-fence-proof.json') as core_env:
            core_count(step('core-tests', tests, custom_env=core_env))
        binary = app / 'Contents/MacOS/TexoApp' if app else swift_bin / 'TexoApp'
        report['executable_sha256'] = digest(binary)
        cases = CASES if profile == 'full' else []
        jobs = probe_jobs() if cases else 0
        report['scheduling'] = dict(jobs=jobs, parallel_modes=sorted(PARALLEL_MODES) if cases else [])
        if not cases:
            print('[chat-check] UI probes not run (core profile)', flush=True)
        stage_results = list(report['results'])
        probe_results = {}
        probes_started = time.monotonic()
        with tempfile.TemporaryDirectory(prefix='texo-chat-checks-') as temp:
            def execute(case):
                renderer, mode, minimum = case
                name = f'{renderer}-{mode}'
                probe_env = dict(env, TEXO_PROBE=mode, TEXO_HOME=str(Path(temp) / name),
                    TEXO_SHOT=str(out / f'{name}.png'),
                    TEXO_DETAILS_SHOTS=str(out / f'{name}-details'),
                    TEXO_SUBTASK_SHOTS=str(out / f'{name}-subtasks'))
                if renderer == 'textkit':
                    probe_env['TEXO_TRANSCRIPT'] = 'textkit'
                print(f'[chat-check] {name}', flush=True)
                result = run_command([str(binary)], root, probe_env, out / f'{name}.log', PROBE_TIMEOUTS.get(mode, 60),
                    pass_fds=(evidence_fd,))
                if result['exit']:
                    raise ValueError(f'{name} failed; see {out / (name + ".log")}')
                text = (out / f'{name}.log').read_text()
                passed, failed = assertions(text)
                if failed or passed < minimum:
                    raise ValueError(f'{name}: {passed} passes, {failed} failures; expected at least {minimum} passes')
                print(f'[chat-check] {name}: {passed} passed', flush=True)
                return result
            def completed(result):
                probe_results[result['name']] = result
                report['results'] = stage_results + [probe_results[f'{r}-{m}'] for r, m, _ in cases
                    if f'{r}-{m}' in probe_results]
                save()
            if cases:
                schedule_probes(cases, execute, completed, jobs)
        report['timings'] = dict(probes_wall=round(time.monotonic() - probes_started, 3),
            total=round(time.monotonic() - started, 3))
        print(f'[build-time] chat probes: {report["timings"]["probes_wall"]}s (jobs={jobs})', flush=True)
        if source_state(root) != report['source'] or digest(binary) != report['executable_sha256']:
            raise ValueError('Source or executable changed while checks were running')
        if app and app_state(app, report['source']['commit']) != report['application']:
            raise ValueError('Application changed while checks were running')
        # Validate the mirror before committing a successful report. The final
        # close below is still required when any earlier stage fails.
        input_leases.close()
        report['status'] = 'passed'
        save()
        validate_results(report, out, profile, root=root)
    except BaseException as error:
        report.update(status='failed', error=str(error))
        save()
        raise
    finally:
        input_leases.close()
    print(f'[chat-check] PASS — evidence: {out / "report.json"}', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, help='Check the exact release bundle before installation (clean tree required)')
    parser.add_argument('--output', type=Path, help='Evidence directory; default .build-app/chat-checks')
    parser.add_argument('--verify-only', action='store_true', help='Validate existing release evidence without running probes')
    parser.add_argument('--sha', help='Expected source commit for --verify-only')
    parser.add_argument('--profile', choices=('core', 'full'), help='core runs build and non-UI tests only; default TEXO_MAC_CHECK_PROFILE or core')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    out = (args.output or root / '.build-app/chat-checks').resolve()
    app = args.app.resolve() if args.app else None
    try:
        if args.verify_only:
            if not app or not args.sha:
                parser.error('--verify-only requires --app and --sha')
            verify_report(root, app, out, args.sha, args.profile)
            print('[chat-check] Release evidence matches source and application')
        else:
            if args.sha:
                parser.error('--sha is only used with --verify-only')
            run(root, out, app, args.profile)
    except (ValueError, OSError, KeyError, subprocess.SubprocessError) as error:
        parser.exit(1, f'[chat-check] BLOCKED: {error}\n')
