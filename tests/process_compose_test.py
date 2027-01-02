"""Run a generated process-compose file the way its callers do: process-compose
itself, from the project directory, with go-task building each process first."""
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import time
import unittest
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[3]
RUNTIME = ROOT / 'plugins/bayt/runtime'
SAYT = ROOT / 'plugins/sayt'

SERVER = {
    'expose': {'http': {'port': 8000, 'env': 'PORT'}},
    'healthcheck': {'port': 8000, 'path': '/', 'interval': '1s', 'start_period': '10s'},
    'entrypoint': {'do': 'echo $$ > server.pid; exec python3 -m http.server "$PORT" --bind 127.0.0.1', 'shell': 'sh'},
    # The http template's probe binary is copied into an image; this one is never built.
    'dockerfile': {'from': {'name': 'python:3'}},
}


class ProcessCompose(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.nu = subprocess.check_output(['nu', '-c', '$nu.current-exe'], text=True).strip()
        for stub, flag in [(SAYT / 'task.toml', '--version'), (SAYT / 'process-compose.toml', 'version')]:
            subprocess.check_output(['mise', 'tool-stub', str(stub), flag], cwd=ROOT)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='bayt-process-compose-')
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve()
        self.project = self.base / 'project'
        self.project.mkdir()
        (self.project / 'input.txt').write_text('before\n')
        self.bin = self.base / 'bin'
        self.bin.mkdir()
        for name, target in [('bayt', f'{shlex.quote(self.nu)} {shlex.quote(str(RUNTIME / "bayt.nu"))}'),
                             ('task', f'mise tool-stub {shlex.quote(str(SAYT / "task.toml"))}')]:
            launcher = self.bin / name
            launcher.write_text(f'#!/bin/sh\nexec {target} "$@"\n')
            launcher.chmod(0o755)
        self.env = dict(os.environ,
                        PATH=f'{self.bin}:{Path(self.nu).parent}:' + os.environ['PATH'],
                        BAYT_CACHE_DIR=str(self.base / 'cache'),
                        BAYT_CACHE_URL='', BAYT_CACHE_REGISTRY='', BAYT_CACHE_TOKEN='')

    def generate(self, check, after=None, server=SERVER, extra_targets=None):
        targets = {
            'server': server,
            # Its build copies the input the check then reads.
            'integrate': {'taskfile': {}, 'srcs': {'globs': ['input.txt']},
                          'cmd': {'stage': {'do': 'cp input.txt staged.txt'}}, 'entrypoint': {
                'do': check, 'shell': 'sh',
                'env': {'SERVER_URL': {'peer': 'server', 'port': 'http', 'prefix': 'http://', 'suffix': '/input.txt'}},
                'after': after if after is not None else {'server': 'healthy'},
            }},
        }
        if extra_targets:
            targets.update(extra_targets)
        project = {'name': 'fixture', 'dir': '', 'activate': '', 'targets': targets}
        source = self.base / 'fixture.cue'
        source.write_text('''package fixture
import b "github.com/bonisoft3/bayt/core:bayt"
p: b.#project & ''' + json.dumps(project) + '''
p: targets: server: b.healthcheck.http
out: {
 manifests: (b.#manifestGen & {project:p, depManifests:{}}).files
 taskfiles: (b.#taskfileGen & {project:p, depManifests:{}}).files
 root: (b.#taskfileGen & {project:p, depManifests:{}}).root
 bayt: (b.#taskfileGen & {project:p, depManifests:{}}).bayt_root
 processes: (b.#processComposeGen & {project:p, depManifests:{}}).file
 watchProcesses: (b.#processComposeGen & {project:p, depManifests:{}}).watchFile
}
''')
        data = json.loads(subprocess.check_output(
            ['mise', 'tool-stub', str(RUNTIME / 'cue.toml'), 'export', str(source), '-e', 'out'],
            cwd=ROOT, text=True))
        folder = self.project / '.bayt'
        folder.mkdir(exist_ok=True)
        for name, manifest in data['manifests'].items():
            (folder / f'bayt.{name}.json').write_text(json.dumps(manifest))
        for name, taskfile in data['taskfiles'].items():
            (folder / f'Taskfile.{name}.yaml').write_text(json.dumps(taskfile))
        (folder / 'Taskfile.bayt.yml').write_text(json.dumps(data['bayt']))
        (folder / 'Taskfile.yml').write_text(json.dumps(data['root']))
        (folder / 'process-compose.yaml').write_text(json.dumps(data['processes']))
        if data['watchProcesses']['processes']:
            (folder / 'process-compose.watch.yaml').write_text(json.dumps(data['watchProcesses']))
        (self.project / 'Taskfile.yml').write_text(json.dumps({
            'version': '3', 'includes': {'bayt': {'taskfile': './.bayt/Taskfile.bayt.yml', 'dir': '.'}}}))
        return data['processes']

    def run_integrate(self, **env):
        return subprocess.run(
            ['mise', 'tool-stub', str(SAYT / 'process-compose.toml'),
             '--no-server', '-f', '.bayt/process-compose.yaml', 'run', 'integrate'],
            cwd=self.project, env=dict(self.env, **env), text=True, capture_output=True,
            stdin=subprocess.DEVNULL, timeout=120)

    FETCH = ('python3 -c "import os, urllib.request; open(\'result.txt\', \'wb\').write(urllib.request.urlopen(os.environ[\'SERVER_URL\']).read())"'
             ' && echo "$SERVER_URL" > url.txt')

    def test_default_port_reaches_the_peer_and_stops_the_stack(self):
        processes = self.generate(self.FETCH + ' && cmp staged.txt input.txt')
        default = re.search(r'SERVER_HTTP_PORT:-(\d+)', json.dumps(processes)).group(1)
        result = self.run_integrate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.project / 'result.txt').read_text(), 'before\n')
        self.assertIn(f'127.0.0.1:{default}/', (self.project / 'url.txt').read_text())
        with self.assertRaises(ProcessLookupError):
            os.kill(int((self.project / 'server.pid').read_text()), 0)

    # A caller moves the stack by setting the port variables before load.
    def test_port_variable_moves_the_stack(self):
        self.generate(self.FETCH)
        result = self.run_integrate(SERVER_HTTP_PORT='18731')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('127.0.0.1:18731/', (self.project / 'url.txt').read_text())

    def test_process_failure_is_the_exit_code(self):
        self.generate('exit 7')
        self.assertEqual(self.run_integrate().returncode, 7)

    def test_readiness_failure_restarts_a_service_ignoring_sigterm(self):
        server = dict(SERVER, entrypoint={'shell': 'sh', 'do':
            'exec python3 -c "import signal,time; '
            'signal.signal(signal.SIGTERM,signal.SIG_IGN); '
            "open('starts','a').write('start\\n'); time.sleep(30)\""},
            **{'process-compose': {
                'availability': {'restart': 'on_failure', 'max_restarts': 1},
                'readiness_probe': {
                    'exec': {'command': 'python3 -c "from pathlib import Path; '
                             "exit(0 if len(Path('starts').read_text().splitlines()) > 1 else 1)\""},
                    'period_seconds': 1, 'failure_threshold': 2}}})
        config = self.generate('cp starts result.txt', server=server)
        self.assertEqual(config['processes']['server']['shutdown']['timeout_seconds'], 10)
        result = self.run_integrate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.project / 'result.txt').read_text().splitlines(), ['start', 'start'])

    def test_explicit_shutdown_deadline_is_preserved(self):
        server = dict(SERVER, **{'process-compose': {'shutdown': {'timeout_seconds': 25}}})
        config = self.generate('true', server=server)
        self.assertEqual(config['processes']['server']['shutdown']['timeout_seconds'], 25)
        self.assertNotIn('shutdown', config['processes']['integrate'])

    # process-compose exits 0 when the target never ran because a dependency
    # died, so a stack that cannot start would pass its check.
    def test_dependency_failure_fails_the_run(self):
        broken = dict(SERVER, entrypoint={'do': 'exit 3', 'shell': 'sh'})
        self.generate('echo ran > result.txt', server=broken)
        result = self.run_integrate()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.project / 'result.txt').exists())

    def test_build_failure_fails_the_run(self):
        (self.project / 'input.txt').unlink()
        self.generate('echo ran > result.txt')
        result = self.run_integrate()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.project / 'result.txt').exists())

    def _pc(self, *args, timeout=20, **env):
        return subprocess.run(
            ['mise', 'tool-stub', str(SAYT / 'process-compose.toml'), *args],
            cwd=self.project, env=dict(self.env, PC_DISABLE_TUI='true', **env),
            text=True, capture_output=True, stdin=subprocess.DEVNULL, timeout=timeout)

    def _wait(self, pred, timeout=12.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                val = pred()
                if val:
                    return val
            except Exception:
                pass
            time.sleep(0.15)
        return None

    def _proc_list(self, sock):
        res = self._pc('-U', '-u', str(sock), 'process', 'list', '-o', 'json', timeout=10)
        if res.returncode != 0:
            return None
        idx = res.stdout.find('[')
        if idx == -1:
            return None
        return {p['name']: p for p in json.loads(res.stdout[idx:])}

    def test_watch_rebuild_cascade_and_failure_recovery(self):
        (self.project / 'input.txt').write_text('v1')
        server = {
            'expose': {'http': {'port': 8000, 'env': 'PORT', 'host': 18741}},
            'healthcheck': {'port': 8000, 'path': '/staged.txt', 'interval': '1s', 'start_period': '10s'},
            'taskfile': {'incremental': False, 'run': 'always'},
            'srcs': {'globs': ['input.txt']},
            'outs': {'globs': ['staged.txt']},
            'cmd': {'build': {'shell': 'sh', 'do': 'test "$(cat input.txt)" != "FAIL" && cp input.txt staged.txt'}},
            'hmr': {'tools': ['input.txt']},
            'entrypoint': {'do': 'exec python3 -m http.server "$PORT" --bind 127.0.0.1', 'shell': 'sh'},
            'dockerfile': {'from': {'name': 'python:3'}},
        }
        downstream = {
            'entrypoint': {
                'shell': 'sh',
                'do': 'python3 -c "import os, urllib.request; open(\'ds.log\', \'a\').write(urllib.request.urlopen(os.environ[\'URL\']).read().decode().strip()+\'\\n\')" && exec sleep 300',
                'env': {'URL': {'peer': 'server', 'port': 'http', 'prefix': 'http://', 'suffix': '/staged.txt'}},
                'after': {'server': 'healthy'},
            },
        }
        self.generate('true', server=server, extra_targets={'downstream': downstream})
        sock = Path('/tmp') / f'pcw-{uuid.uuid4().hex[:8]}.sock'
        log = self.base / 'pc-watch.log'
        try:
            up = self._pc('-U', '-u', str(sock), '-D', '-t=false', '-L', str(log),
                          '-f', '.bayt/process-compose.watch.yaml', 'up', 'downstream')
            self.assertEqual(up.returncode, 0, up.stdout + up.stderr + (log.read_text() if log.exists() else ''))

            def fetch():
                return urllib.request.urlopen('http://127.0.0.1:18741/staged.txt', timeout=2).read().decode().strip()

            self.assertTrue(self._wait(lambda: fetch() == 'v1' and (self.project / 'ds.log').exists()))
            p1 = self._proc_list(sock)['server']['pid']

            (self.project / 'input.txt').write_text('v2')
            self.assertTrue(self._wait(lambda: fetch() == 'v2' and 'v2' in (self.project / 'ds.log').read_text().splitlines()))
            self.assertNotEqual(self._proc_list(sock)['server']['pid'], p1)

            # Failing rebuild skips dependents but keeps the daemon alive for recovery.
            (self.project / 'input.txt').write_text('FAIL')
            self.assertTrue(
                self._wait(lambda: (pl := self._proc_list(sock)) and pl['server:build']['status'] == 'Completed' and pl['server:build']['exit_code'] != 0),
                f'expected failed build; procs={self._proc_list(sock)} log={log.read_text() if log.exists() else ""}',
            )
            self.assertTrue(sock.exists())

            (self.project / 'input.txt').write_text('v3')
            self.assertTrue(self._wait(lambda: fetch() == 'v3' and 'v3' in (self.project / 'ds.log').read_text().splitlines()))
        finally:
            self._pc('-U', '-u', str(sock), 'down')
            sock.unlink(missing_ok=True)

    def test_watch_exec_helper_without_restarting_service(self):
        (self.project / 'cfg.txt').write_text('c1')
        (self.project / 'src' / 'gen').mkdir(parents=True)
        (self.project / 'src' / 'gen' / 'out.txt').write_text('g1')
        server = {
            'expose': {'http': {'port': 8000, 'env': 'PORT', 'host': 18742}},
            'healthcheck': {'port': 8000, 'path': '/cfg.txt', 'interval': '1s', 'start_period': '10s'},
            'outs': {'globs': ['src/gen/**']},
            'hmr': {
                'assets':  ['src/**'],
                'configs': ['cfg.txt'],
                'reactions': {
                    'assets': 'restart',
                    'configs': {'command': ['sh', '-c', 'cat cfg.txt >> exec.log']},
                },
            },
            'entrypoint': {'do': 'exec python3 -m http.server "$PORT" --bind 127.0.0.1', 'shell': 'sh'},
            'dockerfile': {'from': {'name': 'python:3'}},
        }
        launch = {
            'entrypoint': {'shell': 'sh', 'do': 'exec sleep 300', 'after': {'server': 'healthy'}},
        }
        self.generate('true', server=server, extra_targets={'launch': launch})
        sock = Path('/tmp') / f'pcw-{uuid.uuid4().hex[:8]}.sock'
        log = self.base / 'pc-exec.log'
        try:
            up = self._pc('-U', '-u', str(sock), '-D', '-t=false', '-L', str(log),
                          '-f', '.bayt/process-compose.watch.yaml', 'up', 'launch')
            self.assertEqual(up.returncode, 0, up.stdout + up.stderr + (log.read_text() if log.exists() else ''))
            self.assertTrue(self._wait(lambda: (p := self._proc_list(sock)) and p.get('launch', {}).get('status') == 'Running' and (self.project / 'exec.log').exists()))
            pid = self._proc_list(sock)['server']['pid']
            # Nested build output under watched root is excluded and must not restart.
            (self.project / 'src' / 'gen' / 'out.txt').write_text('g2')
            time.sleep(0.8)
            self.assertEqual(self._proc_list(sock)['server']['pid'], pid)
            (self.project / 'cfg.txt').write_text('c2')
            self.assertTrue(self._wait(lambda: 'c2' in (self.project / 'exec.log').read_text()))
            self.assertEqual(self._proc_list(sock)['server']['pid'], pid)
        finally:
            self._pc('-U', '-u', str(sock), 'down')
            sock.unlink(missing_ok=True)


if __name__ == '__main__':
    unittest.main()
