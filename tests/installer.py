"""HoldKeys installer regression tests. Run with python -I tests/installer.py -v.

Only synthetic game trees are passed to PowerShell. No Electron or Steam needed.
"""

import ctypes
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest
from contextlib import contextmanager


MOD = Path(__file__).resolve().parents[1]
SCRIPT = MOD / 'Manage-HoldKeys.ps1'
MANIFEST = MOD / 'mod-manifest.json'
MAIN = 'main.js'
INDEX = 'AppFiles/index.html'
APP = 'AppFiles/js/app.js'
RENDERER = 'AppFiles/js/hold-keys.js'
HOOKS = (
    b"require('./AppFiles/js/hold-keys-main')",
    b'holdKeysMain.install()',
    b'holdKeysMain.attachWindow(mainWindow)',
    b'disable-background-timer-throttling',
    b'disable-renderer-backgrounding',
    b'disable-backgrounding-occluded-windows',
)


def pack(files):
    """Encode ASAR's two little-endian pickles and packed file data."""
    tree = {'files': {}}
    data = bytearray()
    for name, content in files.items():
        node = tree
        *parents, leaf = name.split('/')
        for part in parents:
            node = node['files'].setdefault(part, {'files': {}})
        node['files'][leaf] = {'size': len(content), 'offset': str(len(data))}
        data.extend(content)
    header = json.dumps(tree, separators=(',', ':')).encode()
    padded = (len(header) + 3) & ~3
    prefix = struct.pack('<4I', 4, padded + 8, padded + 4, len(header))
    return prefix + header.ljust(padded, b'\0') + data


def unpack(archive):
    raw = archive.read_bytes()
    first, outer, inner, length = struct.unpack_from('<4I', raw)
    padded = (length + 3) & ~3
    if (first, outer, inner) != (4, padded + 8, padded + 4) or len(raw) < 8 + outer:
        raise ValueError('Invalid ASAR pickle lengths')
    files = {}

    def visit(directory, prefix):
        for name, entry in directory['files'].items():
            path = prefix + name
            if 'files' in entry:
                visit(entry, path + '/')
            else:
                offset, size = int(entry['offset']), entry['size']
                start = 8 + outer + offset
                if min(offset, size) < 0 or start + size > len(raw):
                    raise ValueError('Invalid ASAR range: ' + path)
                files[path] = raw[start:start + size]

    visit(json.loads(raw[16:16 + length]), '')
    return files


def snapshot(root):
    return {p.relative_to(root): p.read_bytes() for p in root.rglob('*') if p.is_file()}


@contextmanager
def read_lock(path):
    """Allow validation reads, but deny both replacement and in-place writes."""
    from ctypes import wintypes as win
    kernel = ctypes.WinDLL('kernel32', use_last_error=True)
    create = kernel.CreateFileW
    create.argtypes = (win.LPCWSTR, win.DWORD, win.DWORD, win.LPVOID,
                       win.DWORD, win.DWORD, win.HANDLE)
    create.restype = win.HANDLE
    kernel.CloseHandle.argtypes = (win.HANDLE,)
    handle = create(str(path), 0x80000000, 1, None, 3, 0, None)  # READ, SHARE_READ, OPEN_EXISTING
    if handle == win.HANDLE(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        yield
    finally:
        kernel.CloseHandle(handle)


class Installer(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.manifest = json.loads(MANIFEST.read_text(encoding='utf-8-sig'))
        cls.compat = cls.manifest['compat']
        cls.marker = cls.manifest['indexMarker'].encode()
        cls.tags = tuple(cls.compat[k].encode() for k in ('modScriptTag', 'modStyleTag'))
        cls.payload = {item['archivePath']: (MOD / item['source'].replace('\\', '/')).read_bytes()
                       for item in cls.manifest['payload']}

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='HoldKeys test ')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.state = self.root / 'shared state'
        self.archive, self.original = self.game('A')

    def game(self, label, newline='\n'):
        root = self.root / ('fake game ' + label)
        archive = root / 'resources' / 'app.asar'
        archive.parent.mkdir(parents=True)
        (root / 'Antimatter Dimensions.exe').write_bytes(b'not an executable')
        main = newline.join((
            '// synthetic ' + label,
            "const {app, BrowserWindow} = require('electron')",
            "const path = require('path')", '',
            'function createWindow () {',
            '  const mainWindow = new BrowserWindow({})', '',
            '  // and load the index.html of the app.',
            "  mainWindow.loadFile('AppFiles/index.html')", '}', '',
        ))
        html = newline.join(('<html><head>', '<!-- AD-ZH-CN-PATCH:0.3.2 -->',
                             '  ' + self.compat['scriptAnchor'], self.compat['styleAnchor'],
                             '<body>测试 ' + label + '</body></html>', ''))
        game = self.manifest['game']
        files = {name: b'// fixture\n' for name in self.compat['requiredEntries']}
        files.update({MAIN: main.encode(), INDEX: html.encode(),
                      APP: ('// ' + ' '.join(self.compat['hotkeySignatures'])).encode(),
                      'package.json': b'{"main":"main.js"}',
                      game['versionFile']: game['expectedVersion'].encode(),
                      'AppFiles/stylesheets/game.css': b'body {}\n',
                      'unrelated.bin': b'\x00\xff\x80\x00'})
        archive.write_bytes(pack(files))
        return archive, files

    def snapshot_targets(self):
        # Exclude pwsh's own LOCALAPPDATA caches from the transaction comparison.
        trees = [self.state, *self.root.glob('fake game *')]
        return {tree.relative_to(self.root) / p: content
                for tree in trees if tree.exists()
                for p, content in snapshot(tree).items()}

    def invoke(self, action, archive=None, *, success=True, script=SCRIPT):
        archive = archive or self.archive
        game = archive.parent.parent
        self.assertEqual(game.parent, self.root)
        before = self.snapshot_targets() if action == 'Check' or not success else None
        result = subprocess.run(
            ['pwsh', '-NoProfile', '-File', str(script), '-Action', action,
             '-GameRoot', str(game), '-StateDirectory', str(self.state), '-SkipProcessCheck'],
            cwd=self.root, env=dict(os.environ, LOCALAPPDATA=str(self.root / 'local')),
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            encoding='utf-8', errors='replace', timeout=60,
        )
        info = f'{action} on {game.name}, exit {result.returncode}\n{result.stdout}'
        if before is not None:
            after = self.snapshot_targets()
            changed = [str(p) for p in before.keys() | after.keys() if before.get(p) != after.get(p)]
            self.assertEqual(changed, [], info)
        self.assertEqual(result.returncode == 0, success, info)

    def installed(self):
        self.invoke('Install')
        self.invoke('Check')
        files = unpack(self.archive)
        for token in HOOKS:
            self.assertEqual(files[MAIN].count(token), 1, token)
        for token in (self.marker, *self.tags):
            self.assertEqual(files[INDEX].count(token), 1, token)
        expected = {**self.original, **self.payload, MAIN: files[MAIN], INDEX: files[INDEX]}
        self.assertEqual(files, expected)
        return files

    def reject(self, files, *actions):
        self.archive.write_bytes(pack(files))
        for action in actions:
            with self.subTest(action=action):
                self.invoke(action, success=False)

    def state_file(self, pattern):
        matches = list(self.state.rglob(pattern))
        self.assertEqual(len(matches), 1, matches)
        return matches[0]

    def test_lifecycle_and_size(self):
        self.invoke('Check')
        sizes = []
        for cycle in range(3):
            self.installed()
            patched = self.archive.read_bytes()
            if cycle == 0:
                self.invoke('Install')
                self.assertEqual(self.archive.read_bytes(), patched)
            self.invoke('Uninstall')
            self.assertEqual(unpack(self.archive), self.original)
            sizes.append((len(patched), self.archive.stat().st_size))
        self.assertEqual(len(set(sizes)), 1, sizes)
        self.invoke('Check')
        self.invoke('Uninstall')
        self.assertEqual(unpack(self.archive), self.original)

    def test_shared_state_separates_targets(self):
        other, original_b = self.game('B', '\r\n')
        self.invoke('Install')
        self.invoke('Install', other)
        records = list(self.state.rglob('state.json'))
        self.assertEqual(len(records), 2, records)
        by_game = {Path(json.loads(p.read_text(encoding='utf-8-sig'))['gameRoot']): p.parent
                   for p in records}
        for target, files in ((self.archive, self.original), (other, original_b)):
            backups = snapshot(by_game[target.parent.parent]).values()
            self.assertIn(pack(files), backups)
            self.assertIn(files[MAIN], backups)
        patched_b = other.read_bytes()
        self.invoke('Uninstall')
        self.assertEqual(unpack(self.archive), self.original)
        self.assertEqual(other.read_bytes(), patched_b)
        self.invoke('Uninstall', other)
        self.assertEqual(unpack(other), original_b)

    def test_uninstall_preserves_later_edits(self):
        files = self.installed()
        expected = self.original.copy()
        for name, extra in ((MAIN, b"require('./third-party')\n"), (INDEX, b'<!-- later -->\n')):
            files[name] += extra
            expected[name] += extra
        files['third-party.js'] = expected['third-party.js'] = b'// later\n'
        self.archive.write_bytes(pack(files))
        self.invoke('Uninstall')
        self.assertEqual(unpack(self.archive), expected)

    def test_broken_injections_and_payload(self):
        files = self.installed()
        for name, token in ([(MAIN, h) for h in HOOKS] + [(INDEX, tag) for tag in self.tags]):
            with self.subTest(missing=token):
                damaged = files[name].replace(token, b'', 1)
                self.reject({**files, name: damaged}, 'Check', 'Install')
        data = files[RENDERER]
        corrupt = bytes([data[0] ^ 1]) + data[1:]
        self.reject({**files, RENDERER: corrupt}, 'Check', 'Install')

    def test_unknown_marker(self):
        files = self.installed()
        files[INDEX] = files[INDEX].replace(self.marker, b'AD-HOLDKEYS-MOD:99.0.0')
        self.reject(files, 'Check', 'Install', 'Uninstall')

    def test_foreign_file_without_marker(self):
        self.invoke('Check')
        self.reject({**self.original, RENDERER: b'// unrelated extension\n'},
                    'Check', 'Install', 'Uninstall')

    def test_orphan_html_and_main(self):
        self.invoke('Check')
        for name, residue in ((INDEX, self.tags[0]), (INDEX, self.tags[1]), (MAIN, HOOKS[2])):
            with self.subTest(residue=residue):
                self.reject({**self.original, name: self.original[name] + residue + b'\n'},
                            'Check', 'Install')

    def test_marker_removed_after_install(self):
        files = self.installed()
        files[INDEX] = self.original[INDEX]
        self.reject(files, 'Check', 'Install')

    def test_missing_entry_and_signature(self):
        self.invoke('Check')
        missing = self.original.copy()
        del missing['preload.js']
        self.reject(missing, 'Check', 'Install')
        signature = self.compat['hotkeySignatures'][0].encode()
        self.reject({**self.original, APP: self.original[APP].replace(signature, b'')},
                    'Check', 'Install')

    def test_uninstall_without_payload_directory(self):
        self.installed()
        bare = self.root / 'no payload'
        bare.mkdir()
        for path in (SCRIPT, MANIFEST):
            shutil.copyfile(path, bare / path.name)
        self.invoke('Uninstall', script=bare / SCRIPT.name)
        self.assertEqual(unpack(self.archive), self.original)

    def test_corrupt_state(self):
        self.installed()
        self.state_file('state.json').write_bytes(b'{"status":')
        self.invoke('Uninstall', success=False)

    def test_empty_safety_backup(self):
        self.installed()
        self.invoke('Uninstall')
        backup = next(self.state.rglob('pre-install-app.asar.bak'))
        self.assertEqual(backup.read_bytes(), pack(self.original))
        backup.write_bytes(b'')
        self.invoke('Install', success=False)

    @unittest.skipUnless(os.name == 'nt', 'Windows sharing violations')
    def test_failed_replacement_is_atomic(self):
        self.installed()
        for path in (self.archive, self.state_file('state.json')):
            with self.subTest(locked=path.name), read_lock(path):
                self.invoke('Uninstall', success=False)
        self.invoke('Uninstall')
        with read_lock(self.archive):
            self.invoke('Install', success=False)


if __name__ == '__main__':
    unittest.main()
