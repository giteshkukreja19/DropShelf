#!/usr/bin/env python3
"""Local signing identity pinning; no TCC modifications or secret storage."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

BUNDLE_ID = 'com.boski.dropshelf'
CONFIG = Path.home() / 'Library/Application Support/DropShelfBuild/signing-identity'
HASH = re.compile(r'[0-9A-Fa-f]{40}')


def run(*args):
    p = subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode:
        raise RuntimeError(f'{args[0]} failed: {p.stderr.strip() or p.stdout.strip()}')
    return p.stdout + p.stderr


def available():
    output = run('/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning')
    return {m[0].upper(): m[1] for m in re.findall(
        r'^\s*\d+\)\s+([A-Fa-f0-9]{40})\s+"((?:Apple Development|Developer ID Application):[^"\n]+)"\s*$',
        output, re.M)}


def choose(identities, explicit='', pinned=''):
    chosen = (explicit or pinned).strip().upper()
    if chosen:
        if not HASH.fullmatch(chosen) or chosen not in identities:
            raise RuntimeError('Configured signing certificate is unavailable or invalid. No ad-hoc fallback. Restore it in Keychain or explicitly select a valid certificate with DROPSHELF_SIGN_IDENTITY=<40-character SHA-1 fingerprint>.')
        return chosen
    if len(identities) == 1:
        return next(iter(identities))
    if not identities:
        raise RuntimeError('No valid Apple Development or Developer ID Application identity. Create or repair the certificate in Xcode/Keychain. The installed app has not been replaced.')
    raise RuntimeError('Multiple valid signing identities. Select the correct fingerprint using DROPSHELF_SIGN_IDENTITY.\n' + '\n'.join(f'{key} {name}' for key, name in identities.items()))


def resolve():
    explicit = os.environ.get('DROPSHELF_SIGN_IDENTITY', '')
    pinned = CONFIG.read_text().strip() if CONFIG.exists() else ''
    if CONFIG.exists() and not pinned and not explicit:
        raise RuntimeError('Signing configuration is empty; specify the intended identity explicitly.')
    return choose(available(), explicit, pinned)


def signature(app):
    info = run('/usr/bin/codesign', '-dv', '--verbose=4', str(app))
    fields = dict(line.split('=', 1) for line in info.splitlines() if '=' in line)
    if fields.get('Identifier') != BUNDLE_ID:
        raise RuntimeError('Unexpected code-signing bundle identifier: ' + str(app))
    return fields


def requirement(app):
    output = run('/usr/bin/codesign', '-d', '-r-', str(app))
    match = re.search(r'^\s*(?:#\s*)?designated\s*=>\s*(.+)$', output, re.M)
    if not match:
        raise RuntimeError('Cannot read designated requirement: ' + str(app))
    return match.group(1).strip()


def test_requirement(app, req):
    run('/usr/bin/codesign', '--verify', '--strict', '-R=' + req, str(app))


def verify(app, identity):
    if not HASH.fullmatch(identity):
        raise RuntimeError('Invalid signing fingerprint.')
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', str(app))
    fields = signature(app)
    if fields.get('Signature') == 'adhoc' or fields.get('TeamIdentifier') in (None, '', 'not set'):
        raise RuntimeError('New app does not have a certificate-backed Apple team signature.')
    req = requirement(app)
    if req.lower().startswith('cdhash'):
        raise RuntimeError('New app uses a build-specific designated requirement.')
    test_requirement(app, f'anchor apple generic and identifier "{BUNDLE_ID}" and certificate leaf = H"{identity.lower()}"')
    return req


def verify_upgrade(old, new, identity, allow_migration=False):
    new_req = verify(new, identity)
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', str(old))
    old_fields = signature(old)
    old_req = requirement(old)
    if old_fields.get('Signature') == 'adhoc':
        if not allow_migration:
            raise RuntimeError('Installed app is ad-hoc signed. A deliberate one-time signing migration is required.')
        print('One-time migration from ad-hoc signing: macOS may ask for permissions again.', file=sys.stderr)
        return
    # Both directions: reject signing/team changes or narrowed/widened requirements.
    test_requirement(new, old_req)
    test_requirement(old, new_req)
    print('Installed and replacement designated requirements are compatible.', file=sys.stderr)


def remember(identity):
    if identity not in available():
        raise RuntimeError('Cannot persist an unavailable signing identity.')
    CONFIG.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(prefix='.identity-', dir=CONFIG.parent)
    try:
        with os.fdopen(fd, 'w') as f:
            f.write(identity + '\n')
        os.replace(name, CONFIG)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest='command', required=True)
    sub.add_parser('resolve')
    v = sub.add_parser('verify'); v.add_argument('app'); v.add_argument('identity')
    u = sub.add_parser('verify-upgrade'); u.add_argument('old'); u.add_argument('new'); u.add_argument('identity'); u.add_argument('--allow-ad-hoc-migration', action='store_true')
    r = sub.add_parser('remember'); r.add_argument('identity')
    a = p.parse_args()
    try:
        if a.command == 'resolve': print(resolve())
        elif a.command == 'verify': verify(a.app, a.identity)
        elif a.command == 'verify-upgrade': verify_upgrade(a.old, a.new, a.identity, a.allow_ad_hoc_migration)
        elif a.command == 'remember': remember(a.identity)
    except (RuntimeError, OSError) as e:
        print('SIGNING ERROR: ' + str(e), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
