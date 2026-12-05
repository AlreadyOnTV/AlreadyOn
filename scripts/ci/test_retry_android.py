"""Exercise repository throttling recovery without downloads or real delays."""
import importlib.util
import io
from pathlib import Path
import re
import subprocess
import unittest
from unittest.mock import MagicMock, patch

spec = importlib.util.spec_from_file_location('retry_android', Path(__file__).with_name('retry-android.py'))
retry = importlib.util.module_from_spec(spec)
spec.loader.exec_module(retry)

# Output captured from Gradle 9.9.2 against local repositories returning each status.
POM = 'http://127.0.0.1/org.jetbrains.kotlin.plugin.compose.gradle.plugin-2.4.21.pom'
HIDDEN_PLUGIN = ("- Plugin Repositories (could not resolve plugin artifact "
                 "'org.jetbrains.kotlin.plugin.compose:org.jetbrains.kotlin.plugin.compose.gradle.plugin:2.4.21')")
INFO_THROTTLED = f'Failed to get resource: GET. [HTTP 429: {POM})]'
INFO_MISSING = f'Resource missing. [HTTP GET: {POM}]'


class AndroidRetry(unittest.TestCase):
    def invoke(self, results, diagnostics=()):
        processes = []
        for code, output in results:
            process = MagicMock()
            process.__enter__.return_value = process
            process.stdout = io.StringIO(output)
            process.wait.return_value = code
            processes.append(process)
        reports = [subprocess.CompletedProcess([], code, output) for code, output in diagnostics]
        with patch.object(retry.subprocess, 'Popen', side_effect=processes) as popen, \
                patch.object(retry.subprocess, 'run', side_effect=reports) as diagnose, \
                patch.object(retry.time, 'sleep') as sleep, \
                patch('sys.stdout', new_callable=io.StringIO):
            code = retry.run(['gradlew', 'test'])
        for call in diagnose.call_args_list:
            self.assertEqual(call.args[0], ['gradlew', 'test', '--dry-run', '--info'])
        return code, popen.call_count, [call.args[0] for call in sleep.call_args_list], diagnose.call_count

    def test_throttle_then_success(self):
        self.assertEqual(self.invoke([(1, 'Received status code 429 from server: Too Many Requests'),
                                      (0, 'BUILD SUCCESSFUL')]), (0, 2, [30], 0))

    def test_temporary_unavailability_retries(self):
        self.assertEqual(self.invoke([(1, 'Received status code 503 from server: Service Unavailable'),
                                      (0, 'BUILD SUCCESSFUL')]), (0, 2, [30], 0))

    def test_retries_back_off_and_are_bounded(self):
        self.assertEqual(self.invoke([(1, 'Received status code 429 from server: throttle')] * 5),
                         (1, 5, [30, 60, 120, 240], 0))

    def test_hidden_plugin_throttle_is_diagnosed(self):
        self.assertEqual(self.invoke([(1, HIDDEN_PLUGIN), (0, 'BUILD SUCCESSFUL')],
                                     [(1, INFO_THROTTLED)]), (0, 2, [30], 1))

    def test_hidden_plugin_that_now_resolves_retries(self):
        self.assertEqual(self.invoke([(1, HIDDEN_PLUGIN), (0, 'BUILD SUCCESSFUL')],
                                     [(0, 'BUILD SUCCESSFUL')]), (0, 2, [30], 1))

    def test_missing_plugin_is_immediate(self):
        self.assertEqual(self.invoke([(1, HIDDEN_PLUGIN)], [(1, INFO_MISSING)]), (1, 1, [], 1))

    def test_client_errors_are_immediate(self):
        self.assertEqual(self.invoke([(1, 'Received status code 401 from server: Unauthorized')]), (1, 1, [], 0))

    def test_compile_failure_is_immediate(self):
        self.assertEqual(self.invoke([(1, 'Compilation error')]), (1, 1, [], 0))

    def test_success_is_immediate(self):
        self.assertEqual(self.invoke([(0, 'BUILD SUCCESSFUL')]), (0, 1, [], 0))

    def test_every_ci_gradle_invocation_retries_throttling(self):
        github = Path(__file__).resolve().parents[2] / '.github'
        files = [*github.glob('workflows/*.yml'), *github.glob('actions/*/action.yml')]
        commands = [(path.name, line.strip()) for path in files for line in path.read_text().splitlines()
                    if re.search(r'\S*gradlew\s', line)]
        self.assertTrue(commands)
        for name, command in commands:
            self.assertRegex(command, r'retry-android\.py \S*gradlew ', name)
