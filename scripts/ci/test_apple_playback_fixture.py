"""Check the simulator's loopback MP4 and HLS transport with disposable media."""
from contextlib import ExitStack
import hashlib
from http.client import HTTPSConnection
from pathlib import Path
import shutil
import ssl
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


@unittest.skipUnless(shutil.which('ffmpeg') and shutil.which('openssl'), 'FFmpeg or OpenSSL unavailable')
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
        cls.config = stack.enter_context(apple_playback_fixture.serve(cls.movie))
        cls.context = ssl.create_default_context(cadata=cls.config['certificatePEM'])

    def request(self, path, method='GET', byte_range=None, **headers):
        # Avoid proxy environment settings for these loopback-only requests.
        connection = HTTPSConnection('127.0.0.1', self.config['port'], context=self.context, timeout=5)
        try:
            if byte_range:
                headers['Range'] = byte_range
            connection.request(method, path, headers=headers)
            response = connection.getresponse()
            return response.status, response.headers, response.read()
        finally:
            connection.close()

    def test_only_public_instance_trust_is_exposed(self):
        self.assertEqual(set(self.config), {'port', 'certificatePEM', 'fingerprint'})
        pem = self.config['certificatePEM']
        self.assertNotIn('PRIVATE KEY', pem)
        self.assertEqual(self.config['fingerprint'], hashlib.sha256(ssl.PEM_cert_to_DER_cert(pem)).hexdigest())
        for context in (ssl.create_default_context(), ssl.create_default_context(
                cadata=apple_playback_fixture.instance_tls()[1]['certificatePEM'])):
            connection = HTTPSConnection('127.0.0.1', self.config['port'], context=context, timeout=5)
            try:
                with self.assertRaises(ssl.SSLCertVerificationError):
                    connection.connect()
            finally:
                connection.close()

    def test_readiness_is_credential_free_and_returns_no_media(self):
        status, _, body = self.request('/healthz')
        self.assertEqual((status, body), (204, b''))
        self.assertEqual(self.request('/healthz?token=fixture')[0], 403)
        self.assertEqual(self.request('/healthz', Cookie='session=fixture')[0], 403)
        self.assertEqual(self.request('/healthz', Authorization='Bearer fixture')[0], 403)

    def test_all_resources_require_the_scoped_token_alone(self):
        for resource in ('source', 'index.m3u8', 'segment-000000000.ts'):
            path = '/media/101/' + resource
            for query in ('', '?token=wrong', '?token=fixture&token=duplicate', '?token=fixture&other=1'):
                with self.subTest(path=path, query=query):
                    self.assertEqual(self.request(path + query)[0], 403)
            for headers in ({'Cookie': 'session=synthetic'}, {'Authorization': 'Bearer synthetic'}):
                with self.subTest(path=path, headers=headers):
                    self.assertEqual(self.request(path + '?token=fixture', **headers)[0], 403)

    def test_opening_lease_is_limited_to_the_first_direct_file(self):
        self.assertEqual(self.request('/media/101/source?token=opening', 'HEAD')[0], 200)
        for path in ('index.m3u8', 'segment-000000000.ts'):
            self.assertEqual(self.request('/media/101/' + path + '?token=opening')[0], 403)

    def test_mp4_head_and_random_access(self):
        movie = self.movie.read_bytes()
        status, headers, data = self.request('/media/101/source?token=fixture', 'HEAD')
        self.assertEqual((status, headers.get_content_type(), data), (200, 'application/octet-stream', b''))
        self.assertEqual(headers['Accept-Ranges'], 'bytes')
        self.assertEqual(int(headers['Content-Length']), len(movie))
        for value, start, end in [('0-1', 0, 2), ('-10', len(movie) - 10, len(movie)), ('20-', 20, len(movie))]:
            with self.subTest(value=value):
                status, headers, data = self.request('/media/101/source?token=fixture', byte_range='bytes=' + value)
                self.assertEqual(status, 206)
                self.assertEqual(headers['Content-Range'], f'bytes {start}-{end - 1}/{len(movie)}')
                self.assertEqual(data, movie[start:end])
        for value in (f'{len(movie)}-', '20-10', '-0', '0-1,3-4'):
            with self.subTest(value=value):
                status, headers, _ = self.request('/media/101/source?token=fixture', byte_range='bytes=' + value)
                self.assertEqual(status, 416)
                self.assertEqual(headers['Content-Range'], f'bytes */{len(movie)}')

    def test_playlist_dates_and_transport_segments(self):
        status, headers, data = self.request('/media/101/index.m3u8?token=fixture')
        self.assertEqual((status, headers.get_content_type()), (200, 'application/vnd.apple.mpegurl'))
        lines = data.decode().splitlines()
        self.assertEqual(lines[0], '#EXTM3U')
        self.assertIn('#EXT-X-ENDLIST', lines)
        dates = [line for line in lines if line.startswith('#EXT-X-PROGRAM-DATE-TIME:')]
        self.assertEqual(dates, [f'#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:{s:02d}.000Z' for s in (0, 2, 4)])
        segments = [line for line in lines if line and not line.startswith('#')]
        self.assertEqual(segments, [f'segment-{i:09d}.ts?token=fixture' for i in range(3)])
        for segment in segments:
            status, headers, data = self.request('/media/101/' + segment)
            self.assertEqual((status, headers.get_content_type()), (200, 'video/mp2t'))
            self.assertGreater(len(data), 0)
            self.assertEqual(len(data) % 188, 0)
            self.assertEqual(data[::188], b'\x47' * (len(data) // 188))

    def test_only_expected_media_routes_are_exposed(self):
        self.movie.with_name('extra.mp4').write_bytes(b'not a fixture')
        for path in ('/', '/household.mp4', '/media/102/source', '/extra.mp4', '/media/101/segment-000000999.ts?token=fixture',
                     '/media/102/source?token=fixture'):
            with self.subTest(path=path):
                self.assertEqual(self.request(path)[0], 404)

    def test_cli_serves_during_child_and_cleans_up_after_failure(self):
        config = self.movie.with_name('PlaybackFixture.json')
        config.touch()
        probe = """
import http.client, json, pathlib, ssl, sys
config = json.loads(pathlib.Path(sys.argv[1]).read_text())
tls = ssl.create_default_context(cadata=config['certificatePEM'])
connection = http.client.HTTPSConnection('127.0.0.1', config['port'], context=tls, timeout=5)
connection.request('GET', '/media/101/index.m3u8?token=fixture')
response = connection.getresponse()
sys.exit(17 if response.status == 200 and response.read().startswith(b'#EXTM3U') else 1)
"""
        result = subprocess.run([sys.executable, apple_playback_fixture.__file__, str(self.movie), str(config),
                                 sys.executable, '-c', probe, str(config)], timeout=30)
        self.assertEqual(result.returncode, 17)
        self.assertFalse(config.exists())
