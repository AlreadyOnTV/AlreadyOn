"""Generate public DER certificates for the Apple simulator trust tests."""

import argparse
from pathlib import Path
import subprocess
import tempfile


OPENSSL_CONFIG = """
[req]
distinguished_name = names

[names]

[authority]
basicConstraints = critical,CA:TRUE,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash

[server]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = DNS:media.test
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
"""


def generate_fixtures(output):
    with tempfile.TemporaryDirectory(prefix='alreadyon-apple-trust-') as temporary:
        workspace = Path(temporary)
        (workspace / 'openssl.cnf').write_text(OPENSSL_CONFIG, encoding='ascii')

        def openssl(*arguments):
            subprocess.run(['openssl', *arguments], cwd=workspace, check=True)

        def generate_key(name):
            openssl('ecparam', '-name', 'prime256v1', '-genkey', '-noout', '-out', f'{name}.key')

        for name, common_name in (
            ('generated', 'AlreadyOn private CA 0123'),
            ('rotated', 'AlreadyOn private CA 4567'),
            ('custom', 'Household CA'),
        ):
            generate_key(name)
            openssl(
                'req', '-new', '-x509', '-sha256', '-days', '365', '-set_serial', '1',
                '-key', f'{name}.key', '-subj', f'/CN={common_name}',
                '-config', 'openssl.cnf', '-extensions', 'authority', '-out', f'{name}.pem',
            )
            openssl('x509', '-in', f'{name}.pem', '-outform', 'DER', '-out', f'{name}.der')

        # The renewal uses a new key and serial while preserving the original root.
        for name, issuer, serial in (
            ('leaf', 'generated', '2'),
            ('renewed', 'generated', '3'),
            ('rotatedLeaf', 'rotated', '2'),
            ('customLeaf', 'custom', '2'),
        ):
            generate_key(name)
            openssl(
                'req', '-new', '-sha256', '-key', f'{name}.key', '-subj', '/CN=media.test',
                '-config', 'openssl.cnf', '-out', f'{name}.csr',
            )
            openssl(
                'x509', '-req', '-sha256', '-days', '30', '-set_serial', serial,
                '-in', f'{name}.csr', '-CA', f'{issuer}.pem', '-CAkey', f'{issuer}.key',
                '-extfile', 'openssl.cnf', '-extensions', 'server',
                '-outform', 'DER', '-out', f'{name}.der',
            )

        output.mkdir(parents=True, exist_ok=True)
        for certificate in workspace.glob('*.der'):
            (output / certificate.name).write_bytes(certificate.read_bytes())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path, help='directory for public DER certificates')
    args = parser.parse_args()
    generate_fixtures(args.output)


if __name__ == '__main__':
    main()
