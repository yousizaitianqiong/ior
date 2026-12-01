"""Prepare three IOR RPM builds from one pinned openSUSE Factory source revision."""

import hashlib
import subprocess
import sys
import tarfile
from pathlib import Path
from urllib.request import Request, urlopen


OBS_REV = '3edcc7f31ab42c7c80c880cdb0290fda'
OBS_URL = 'https://api.opensuse.org/public/source/openSUSE:Factory/ior'
BASE = '24705075c725874fb06ec564a325b44e1d17ed78'
HEAD = '00570b6ca67f6fe31c2617551826bb169be4539a'
PATCH_HASH = '51a116fe3fc54917f86b6c452a42ce1dcd468395ef67816a65a490fcbbbb9b93'
FILES = {
    'ior.spec': 'aaeb72de26becc29fb80551e8238b407767a4acbbfcf016a4032a4eb7d6a9e05',
    'ior.changes': '35a3d4395f1b0eef471e613698766cb03d89a427a2f15ca1e45b0be96b0135d1',
    'ior-4.0.0.tar.gz': '510b7d4ad0f287375848121aa5a1f9842db077c1d81ad0dde738e96255298158',
    'ior-4.0.0-option-c23-fp.patch': 'a1b1dd54cab0e05a8b6c8c2e27b9ea803d356d107b3fbc8d952becd995483d71',
}


def replace_once(data, needle, replacement):
    if data.count(needle) != 1:
        raise ValueError(f'Expected exactly one occurrence of {needle!r}')
    return data.replace(needle, replacement)


def main(repo, output):
    inputs = output / 'inputs'
    inputs.mkdir(parents=True, exist_ok=False)
    for name, digest in FILES.items():
        request = Request(f'{OBS_URL}/{name}?rev={OBS_REV}', headers={'User-Agent': 'IOR-RPM-validation'})
        with urlopen(request, timeout=90) as response:
            raw = response.read()
        if hashlib.sha256(raw).hexdigest() != digest:
            raise ValueError(f'Unexpected OBS source digest for {name}')
        (inputs / name).write_bytes(raw)

    def git(*args):
        return subprocess.check_output(['git', '-C', str(repo), '-c', 'core.autocrlf=false', *args])

    patch = git('diff', '--no-color', '--no-ext-diff', '--no-textconv', '--full-index', '--binary', BASE, HEAD)
    if hashlib.sha256(patch).hexdigest() != PATCH_HASH:
        raise ValueError('The two-file PR diff does not match the frozen input')
    (inputs / 'ior-rados-backport.patch').write_bytes(patch)
    with tarfile.open(inputs / 'ior-4.0.0.tar.gz', 'r:gz') as archive:
        for name in ('src/aiori-RADOS.c', 'src/ior.h', 'src/option.c'):
            member = archive.extractfile('ior-4.0.0/' + name)
            if member is None or member.read() != git('show', BASE + ':' + name):
                raise ValueError(f'Release tarball differs from PR base at {name}')
    spec = (inputs / 'ior.spec').read_bytes()
    rados = replace_once(spec, b'BuildRequires:  make\n', b'BuildRequires:  make\nBuildRequires:  librados-devel\n')
    rados = replace_once(rados, b'  --with-posix ', b'  --with-rados \\\n  --with-posix ')
    fixed = replace_once(rados, b'Patch0:         ior-4.0.0-option-c23-fp.patch\n',
                         b'Patch0:         ior-4.0.0-option-c23-fp.patch\nPatch1:         ior-rados-backport.patch\n')
    for case, recipe in [('packaged', spec), ('unpatched-rados', rados), ('patched-rados', fixed)]:
        case_dir = inputs / case
        case_dir.mkdir()
        (case_dir / 'ior.spec').write_bytes(recipe)
        lines = []
        for name in ('src/aiori-RADOS.c', 'src/ior.h', 'src/option.c'):
            source = git('show', (HEAD if case == 'patched-rados' else BASE) + ':' + name)
            if name == 'src/option.c':
                source = replace_once(source, b'void(*fp)() = o->variable;', b'void(*fp)(void*) = o->variable;')
            lines.append(f'{hashlib.sha256(source).hexdigest()}  {name}')
        (case_dir / 'source.sha256').write_bytes(('\n'.join(lines) + '\n').encode())
    paths = sorted(p for p in inputs.rglob('*') if p.is_file())
    manifest = ''.join(f'{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.relative_to(inputs).as_posix()}\n' for p in paths)
    (output / 'inputs.sha256').write_bytes(manifest.encode())
    print(f'{len(paths)} inputs prepared for three builds. PR patch SHA-256 {PATCH_HASH}')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
