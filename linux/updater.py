"""Release discovery and verified, rollback-safe per-user Linux updates."""
import base64
import binascii
import hashlib
import io
import json
from pathlib import Path
import re
import shutil
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parent
FILES = ('blackout.py', 'desktop.py', 'updater.py', 'VERSION')
MAX_DOWNLOAD = 16 * 1024 * 1024
API = 'https://api.github.com/repos/tacoz234/blackout/releases/latest'
# Public half of the release signing key (DER). The private half is kept off GitHub; see release/sign.ps1.
PUBLIC_KEY = 'MIIBigKCAYEAwv3KSwgymwW/4W33SvpxeWWb4hwbfLPFryk9nS+MngJz019OKn4VRtSeLbQUBENymLjAHShSQ7RTH7ckggdd28ZIMV8BDJ+2p05m+wU/yAZ1pUwKLtXvLpknPfD1bg0EYp7UaWjpmbeB0dE7BHZ2NAn2ukdoMFzAJm0hYOY2cGa6mUr5/h4vj3SlnCZvlj9CaOg3e8fPv8NeMceCHI/oJqncDwgTKLwM5iyQ8e3p3EoSfTpIrPgQnyK17LLCb2f3HmMAxP77VjNvhLNkVqj+BMXn2skAYN36V6PiboQ6rt5Kurn1AxT+n2yDUPKbcsGV01aK3Lrti6UaQ7X/wW0ELVN7roWFolCyzYz7ljpf28R57dsou/uHT6aaB5QWWInxK5jppf/qO93w0CeFMgusZSuixXGJ6vHDfWVWCb1Zx/RQRzbsc6aEboDyUePhmGPHjxB2au694b8ZPfGIKHGiX4dhcL3bofowf/2GVDLjm3V8lSqGtdL0W6mxv+8cobWlAgMBAAE='


def current_version():
    try:
        return (ROOT / 'VERSION').read_text().strip()
    except OSError:
        return '0.0.0-dev'


def version_tuple(value):
    if not re.fullmatch(r'\d+\.\d+\.\d+(?:[-+][A-Za-z0-9.+-]+)?', value):
        raise ValueError('Invalid release version')
    return tuple(map(int, value.split('-')[0].split('+')[0].split('.')))


def fetch(url, limit=MAX_DOWNLOAD):
    if not url.startswith('https://'):
        raise ValueError('An HTTPS download is required')
    request = urllib.request.Request(url, headers={'User-Agent': 'Blackout/' + current_version(),
                                                   'Accept': 'application/vnd.github+json'})
    with urllib.request.urlopen(request, timeout=30) as response:
        data = response.read(limit + 1)
    if len(data) > limit:
        raise ValueError('Release exceeds download size limit')
    return data


def find_newer():
    release = json.loads(fetch(API, 2 * 1024 * 1024))
    version = release['tag_name'].removeprefix('v')
    if release.get('draft') or release.get('prerelease') or version_tuple(version) <= version_tuple(current_version()):
        return None
    urls = {asset['name']: asset['browser_download_url'] for asset in release['assets']}
    name = f'Blackout-{version}-linux.tar.gz'
    if name not in urls:
        return None
    manifest = f'Blackout-{version}-checksums.txt'
    return {'version': version, 'asset': name, 'url': urls[name],
            'manifest_url': urls.get(manifest), 'signature_url': urls.get(manifest + '.sig')}


def signature_valid(data, signature):
    """RSA PKCS#1 v1.5 with SHA-256. Checking uses only public values, so plain integers are safe."""
    modulus = base64.b64decode(PUBLIC_KEY)[9:393]
    try:
        signature = base64.b64decode(signature.strip(), validate=True)
    except (binascii.Error, ValueError):
        return False
    size, n = len(modulus), int.from_bytes(modulus, 'big')
    value = int.from_bytes(signature, 'big')
    if len(signature) != size or value >= n:
        return False
    suffix = b'\0' + bytes.fromhex('3031300d060960864801650304020105000420') + hashlib.sha256(data).digest()
    expected = b'\0\1' + b'\xff' * (size - 2 - len(suffix)) + suffix
    return pow(value, 65537, n).to_bytes(size, 'big') == expected


def signed_hash(manifest, signature, version, asset):
    """The hash the signed checksum list gives for a file.

    GitHub's own hashes only catch corruption: whoever can replace a release can replace those too.
    """
    if not signature_valid(manifest, signature):
        raise ValueError("The update's signature isn't valid")
    lines = manifest.decode('ascii').split('\n')
    if lines[0] != 'Blackout ' + version:
        raise ValueError('The update signature is for another version')
    for line in lines[1:]:
        if line[64:] == '  ' + asset:
            return line[:64]
    raise ValueError(f"The signed release doesn't include {asset}")


def install(release, destination):
    if not release['manifest_url'] or not release['signature_url']:
        raise ValueError("This release isn't signed")
    expected = signed_hash(fetch(release['manifest_url'], 64 * 1024), fetch(release['signature_url'], 64 * 1024),
                           release['version'], release['asset'])
    data = fetch(release['url'])
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError('The update failed SHA-256 verification')
    destination = Path(destination)
    with tempfile.TemporaryDirectory(prefix='.blackout-update-', dir=destination.parent) as temporary:
        stage = Path(temporary) / 'new'
        stage.mkdir()
        with tarfile.open(fileobj=io.BytesIO(data), mode='r:gz') as archive:
            for filename in FILES:
                members = [m for m in archive.getmembers() if m.name == 'linux/' + filename]
                if len(members) != 1 or not members[0].isfile() or members[0].size > 2 * 1024 * 1024:
                    raise ValueError('Incomplete or unsafe Linux release archive')
                with archive.extractfile(members[0]) as source:
                    (stage / filename).write_bytes(source.read())
        if (stage / 'VERSION').read_text().strip() != release['version']:
            raise ValueError('Release version does not match its contents')
        for filename in FILES:
            if filename.endswith('.py'):
                compile((stage / filename).read_bytes(), filename, 'exec')
        backup = Path(temporary) / 'previous'
        destination.rename(backup)
        try:
            stage.rename(destination)
        except BaseException:
            backup.rename(destination)
            raise
