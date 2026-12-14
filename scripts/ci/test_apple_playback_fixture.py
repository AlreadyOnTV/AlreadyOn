"""Check the simulator's loopback MP4 and HLS transport with disposable media."""
from contextlib import ExitStack
from http.client import HTTPConnection
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

import apple_playback_fixture


class FixtureConfigTests(unittest.TestCase):
    def test_existing_config_is_preserved(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / 'PlaybackFixture.json'
            config.write_text('existing resource')
            result = subprocess.run([sys.executable, apple_playback_fixture.__file__, 'unused.mp4',
                                     str(config), sys.executable, '-c', 'pass'], capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(config.read_text(), 'existing resource')


@unittest.skipUnless(shutil.which('ffmpeg'), 'FFmpeg unavailable')
class PlaybackFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        encoders = subprocess.check_output(['ffmpeg', '-hide_banner', '-encoders'], text=True)
        if 'libx264 ' not in encoders:
            raise unittest.SkipTest('FFmpeg has no libx264 encoder')
        stack = ExitStack()
        cls.addClassCleanup(stack.close)
        workspace = stack.enter_context(tempfile.TemporaryDirectory())
        cls.movie = Path(workspace) / 'household.mp4'
        subprocess.run([
            'ffmpeg', '-nostdin', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=96x64:rate=12',
            '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000', '-t', '6',
            '-c:v', 'libx264', '-g', '24', '-sc_threshold', '0', '-c:a', 'aac', str(cls.movie),
        ], check=True, timeout=30)
        cls.port = stack.enter_context(apple_playback_fixture.serve(cls.movie))

    def request(self, path, method='GET', byte_range=None):
        # Avoid proxy environment settings for these loopback-only requests.
        connection = HTTPConnection('127.0.0.1', self.port, timeout=5)
        try:
            headers = {'Range': byte_range} if byte_range else {}
            connection.request(method, path, headers=headers)
            response = connection.getresponse()
            return response.status, response.headers, response.read()
        finally:
            connection.close()

    def test_mp4_head_and_random_access(self):
        movie = self.movie.read_bytes()
        status, headers, data = self.request('/media/101/source', 'HEAD')
        self.assertEqual((status, headers.get_content_type(), data), (200, 'application/octet-stream', b''))
        self.assertEqual(headers['Accept-Ranges'], 'bytes')
        self.assertEqual(int(headers['Content-Length']), len(movie))
        for value, start, end in [('0-1', 0, 2), ('-10', len(movie) - 10, len(movie)), ('20-', 20, len(movie))]:
            with self.subTest(value=value):
                status, headers, data = self.request('/media/101/source', byte_range='bytes=' + value)
                self.assertEqual(status, 206)
                self.assertEqual(headers['Content-Range'], f'bytes {start}-{end - 1}/{len(movie)}')
                self.assertEqual(data, movie[start:end])
        for value in (f'{len(movie)}-', '20-10', '-0', '0-1,3-4'):
            with self.subTest(value=value):
                status, headers, _ = self.request('/media/101/source', byte_range='bytes=' + value)
                self.assertEqual(status, 416)
                self.assertEqual(headers['Content-Range'], f'bytes */{len(movie)}')

    def test_playlist_dates_and_transport_segments(self):
        status, headers, data = self.request('/index.m3u8')
        self.assertEqual((status, headers.get_content_type()), (200, 'application/vnd.apple.mpegurl'))
        lines = data.decode().splitlines()
        self.assertEqual(lines[0], '#EXTM3U')
        self.assertIn('#EXT-X-ENDLIST', lines)
        dates = [line for line in lines if line.startswith('#EXT-X-PROGRAM-DATE-TIME:')]
        self.assertEqual(dates, [f'#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:{s:02d}.000Z' for s in (0, 2, 4)])
        segments = [line for line in lines if line and not line.startswith('#')]
        self.assertEqual(segments, ['segment000.ts', 'segment001.ts', 'segment002.ts'])
        for segment in segments:
            status, headers, data = self.request('/' + segment)
            self.assertEqual((status, headers.get_content_type()), (200, 'video/mp2t'))
            self.assertGreater(len(data), 0)
            self.assertEqual(len(data) % 188, 0)
            self.assertEqual(data[::188], b'\x47' * (len(data) // 188))

    def test_only_expected_media_routes_are_exposed(self):
        self.movie.with_name('extra.mp4').write_bytes(b'not a fixture')
        for path in ('/', '/household.mp4', '/media/102/source', '/extra.mp4', '/segment999.ts',
                     '/media/101/source?unexpected=1'):
            with self.subTest(path=path):
                self.assertEqual(self.request(path)[0], 404)

    def test_cli_serves_during_child_and_cleans_up_after_failure(self):
        config = self.movie.with_name('PlaybackFixture.json')
        config.touch()
        probe = """
import http.client, json, pathlib, sys
port = json.loads(pathlib.Path(sys.argv[1]).read_text())['port']
connection = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
connection.request('GET', '/index.m3u8')
response = connection.getresponse()
sys.exit(17 if response.status == 200 and response.read().startswith(b'#EXTM3U') else 1)
"""
        result = subprocess.run([sys.executable, apple_playback_fixture.__file__, str(self.movie), str(config),
                                 sys.executable, '-c', probe, str(config)], timeout=30)
        self.assertEqual(result.returncode, 17)
        self.assertFalse(config.exists())
