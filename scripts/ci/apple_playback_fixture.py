"""Serve synthetic direct MP4 and HLS on runner loopback during simulator tests."""

import argparse
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import re
import ssl
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread

from apple_trust_fixtures import OPENSSL_CONFIG


def instance_tls():
    """Keep the generated private keys only until the server loads its leaf."""
    with TemporaryDirectory(prefix='alreadyon-apple-tls-') as output:
        directory = Path(output)
        (directory / 'openssl.cnf').write_text(OPENSSL_CONFIG + """
[loopback]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = IP:127.0.0.1
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
""", encoding='ascii')

        def openssl(*args):
            subprocess.run(['openssl', *args], cwd=directory, check=True, timeout=15)

        for name in ('ca', 'server'):
            openssl('ecparam', '-name', 'prime256v1', '-genkey', '-noout', '-out', f'{name}.key')
        openssl('req', '-new', '-x509', '-sha256', '-days', '2', '-set_serial', '1',
                '-key', 'ca.key', '-subj', '/CN=AlreadyOn private CA abcdef12',
                '-config', 'openssl.cnf', '-extensions', 'authority', '-out', 'ca.pem')
        openssl('req', '-new', '-sha256', '-key', 'server.key', '-subj', '/CN=127.0.0.1',
                '-config', 'openssl.cnf', '-out', 'server.csr')
        openssl('x509', '-req', '-sha256', '-days', '1', '-set_serial', '2',
                '-in', 'server.csr', '-CA', 'ca.pem', '-CAkey', 'ca.key',
                '-extfile', 'openssl.cnf', '-extensions', 'loopback', '-out', 'server.pem')
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(directory / 'server.pem', directory / 'server.key')
        pem = (directory / 'ca.pem').read_text(encoding='ascii')
        fingerprint = hashlib.sha256(ssl.PEM_cert_to_DER_cert(pem)).hexdigest()
        return context, {'certificatePEM': pem, 'fingerprint': fingerprint}


def media_files(movie):
    # Keep the finite fixture in memory. Never map request paths to runner files.
    files = {'/media/101/source': ('application/octet-stream', movie.read_bytes())}
    with TemporaryDirectory(prefix='alreadyon-apple-hls-') as output:
        subprocess.run([
            'ffmpeg', '-nostdin', '-v', 'error', '-protocol_whitelist', 'file',
            '-i', str(movie.resolve()), '-map', '0:v:0', '-map', '0:a:0', '-c', 'copy',
            '-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod',
            '-hls_segment_filename', 'segment-%09d.ts', 'index.m3u8',
        ], cwd=output, check=True)

        # Anchor AVPlayer's date seeks to the synthetic tune response, regardless
        # of when this job starts. Follow actual segment lengths from the muxer.
        date = datetime(2026, 1, 1, tzinfo=timezone.utc)
        playlist = []
        for line in (Path(output) / 'index.m3u8').read_text(encoding='ascii').splitlines():
            if line.startswith('#EXTINF:'):
                playlist.append('#EXT-X-PROGRAM-DATE-TIME:' + date.strftime('%Y-%m-%dT%H:%M:%S.%f')[:-3] + 'Z')
                date += timedelta(seconds=float(line.split(':', 1)[1].split(',')[0]))
            elif line and not line.startswith('#'):
                if not re.fullmatch(r'segment-[0-9]{9}\.ts', line):
                    raise ValueError('Unexpected HLS segment name')
                files['/media/101/' + line] = ('video/mp2t', (Path(output) / line).read_bytes())
                line += '?token=fixture'
            playlist.append(line)
    files['/media/101/index.m3u8'] = ('application/vnd.apple.mpegurl', ('\n'.join(playlist) + '\n').encode('ascii'))
    return files


def byte_range(header, size):
    """Resolve a single request, including open-ended and suffix byte ranges."""
    match = re.fullmatch(r'bytes=([0-9]{0,20})-([0-9]{0,20})', header)
    if not match or not any(match.groups()):
        return None
    first, last = match.groups()
    start = int(first) if first else max(0, size - int(last))
    end = min(size - 1, int(last)) if first and last else size - 1
    return (start, end) if start <= end else None


@contextmanager
def serve(movie):
    files = media_files(movie)
    tls, config = instance_tls()

    class Handler(BaseHTTPRequestHandler):
        timeout = 30

        def log_message(self, *args):
            pass

        def handle(self):
            try:
                super().handle()
            except (ssl.SSLError, ConnectionError, TimeoutError):
                # A rejected certificate or a seek may cancel a connection.
                pass

        def do_GET(self):
            path, _, query = self.path.partition('?')
            # Let the simulator establish private HTTPS before the timed
            # playback journey. This endpoint serves no media or secrets.
            if path == '/healthz':
                if query or 'Cookie' in self.headers or 'Authorization' in self.headers:
                    self.send_error(403)
                    return
                self.send_response(204)
                self.end_headers()
                return
            if path not in files:
                self.send_error(404)
                return
            # Every request, including a segment fetch or seek, must rely on
            # the channel token alone. The fixture never accepts an account.
            opening = path == '/media/101/source' and query == 'token=opening'
            if (not opening and query != 'token=fixture') or 'Cookie' in self.headers or 'Authorization' in self.headers:
                self.send_error(403)
                return
            mime, data = files[path]
            size = len(data)
            if 'Range' in self.headers:
                span = byte_range(self.headers['Range'], size)
                if span is None:
                    self.send_response(416)
                    self.send_header('Content-Range', f'bytes */{size}')
                    self.send_header('Content-Length', '0')
                    self.end_headers()
                    return
                start, end = span
                self.send_response(206)
                self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
                data = data[start:end + 1]
            else:
                self.send_response(200)
            self.send_header('Accept-Ranges', 'bytes')
            self.send_header('Content-Type', mime)
            self.send_header('Content-Length', str(len(data)))
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            if self.command == 'GET':
                self.wfile.write(data)

        do_HEAD = do_GET

    with ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        # Defer the handshake to the request thread so speculative connections
        # cannot block other HLS segment requests or fixture shutdown.
        server.socket = tls.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield {**config, 'port': server.server_port}
        finally:
            server.shutdown()
            thread.join()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('movie', type=Path)
    parser.add_argument('config', type=Path)
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if not args.command:
        parser.error('expected a simulator test command')
    # XcodeGen may already have registered an empty resource placeholder.
    config = args.config
    if config.is_symlink() or (config.exists() and (not config.is_file() or config.stat().st_size)):
        parser.error('unexpected playback fixture configuration')
    with serve(args.movie) as settings:
        try:
            config.write_text(json.dumps(settings), encoding='ascii')
            return subprocess.run(args.command).returncode
        finally:
            config.unlink(missing_ok=True)


if __name__ == '__main__':
    raise SystemExit(main())
