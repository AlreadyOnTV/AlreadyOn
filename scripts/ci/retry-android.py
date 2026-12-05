#!/usr/bin/env python3
"""Retry Android Gradle builds only when dependency repositories throttle or are temporarily unavailable."""
import re
import subprocess
import sys
import time

ATTEMPTS = 5
# Dependency failures print Gradle's status message; --info logs the bracketed form for plugins.
TRANSIENT = re.compile(r'Received status code (?:429|5\d\d) from server:|Failed to get resource: \w+\. \[HTTP (?:429|5\d\d):')
# Plugin resolution prints this same summary for missing, throttled and unreachable artifacts.
HIDDEN_PLUGIN_CAUSE = re.compile(r'could not resolve plugin artifact')


def stream(command):
    """Echo the build log and report its exit code, visible repository status and hidden plugin cause."""
    transient = hidden = False
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, bufsize=1) as process:
        for line in process.stdout:
            print(line, end='', flush=True)
            transient |= bool(TRANSIENT.search(line))
            hidden |= bool(HIDDEN_PLUGIN_CAUSE.search(line))
        return process.wait(), transient, hidden


def plugin_failure_is_transient(command):
    """Re-resolve plugins without running tasks; --info distinguishes throttling from missing artifacts."""
    result = subprocess.run(command + ['--dry-run', '--info'], stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True, check=False)
    evidence = [line for line in result.stdout.splitlines() if TRANSIENT.search(line)]
    for line in evidence[:3]:
        print(line, flush=True)
    return result.returncode == 0 or bool(evidence)


def run(command):
    """Keep genuine build failures fatal; repository throttling retries with exponential backoff."""
    for attempt in range(ATTEMPTS):
        code, transient, hidden = stream(command)
        if code == 0 or attempt == ATTEMPTS - 1:
            return code
        if not transient and not (hidden and plugin_failure_is_transient(command)):
            return code
        delay = 30 * 2 ** attempt
        print(f'Dependency repository throttled or unavailable; retrying in {delay}s.', flush=True)
        time.sleep(delay)


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit('Usage: retry-android.py COMMAND [ARG ...]')
    sys.exit(run(sys.argv[1:]))
