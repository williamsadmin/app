#!/usr/bin/env python3
"""App Store signing for the cloud build, using the App Store Connect API.

  ci_signing.py setup    Creates a distribution certificate and App Store
                         provisioning profiles for the app and the widgets,
                         puts them where Xcode looks, and writes their names
                         to $GITHUB_ENV for the build.
  ci_signing.py cleanup  Removes the temporary keychain.

No Mac or registered iPhone is needed: App Store profiles don't list devices.

One distribution certificate is made and reused for its whole year. Its
private key is kept in signing/identity.enc, encrypted (AES-GCM) with a key
derived from the ASC_KEY_P8 secret, so only these builds can unlock it; the
workflow commits that file when a new certificate is made. A month before it
expires (or if it's been revoked) a new one replaces it.

Each build makes fresh provisioning profiles for that certificate and deletes
earlier builds' profiles once they're over an hour old. Certificates are only
revoked if they're not the one in use (left over from before this was kept).

Needs: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_P8 (the .p8 file's text),
APPLE_TEAM_ID. Python packages: pyjwt, cryptography.
"""
import base64
import datetime
import json
import os
import pathlib
import re
import secrets
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

import jwt
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.hazmat.primitives.serialization import pkcs12
from cryptography.x509.oid import NameOID

API = 'https://api.appstoreconnect.apple.com/v1'
BUNDLES = {
    'APP': 'uk.co.williamsadmin.app',
    'WIDGETS': 'uk.co.williamsadmin.app.widgets',
}
PROFILE_PREFIX = 'Homestead CI'
WWDR_URL = 'https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer'
RUNNER_TEMP = pathlib.Path(os.environ.get('RUNNER_TEMP', '/tmp'))
KEYCHAIN = RUNNER_TEMP / 'homestead-signing.keychain-db'
IDENTITY = pathlib.Path(__file__).resolve().parent.parent / 'signing' / 'identity.enc'
RENEW_DAYS = 30


def fail(msg):
    print(f'::error::{msg}')
    sys.exit(1)


def token():
    key = os.environ['ASC_KEY_P8'].strip()
    now = int(time.time())
    return jwt.encode(
        {'iss': os.environ['ASC_ISSUER_ID'].strip(), 'iat': now, 'exp': now + 15 * 60, 'aud': 'appstoreconnect-v1'},
        key, algorithm='ES256', headers={'kid': os.environ['ASC_KEY_ID'].strip(), 'typ': 'JWT'})


def api(method, path, body=None, ok_missing=False):
    req = urllib.request.Request(
        API + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={'Authorization': f'Bearer {token()}', 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=60) as res:
            raw = res.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        # Already gone (404), or already revoked (409): nothing to do.
        if ok_missing and e.code in (404, 409):
            return {}
        detail = e.read().decode(errors='replace')
        try:
            errs = json.loads(detail).get('errors', [])
            detail = '; '.join(f"{x.get('title')}: {x.get('detail')}" for x in errs) or detail
        except ValueError:
            pass
        raise RuntimeError(f'{method} {path} failed ({e.code}): {detail}') from None


def sh(*args, **kw):
    return subprocess.run(args, check=True, text=True, capture_output=True, **kw).stdout


def tidy_old(keep_cert=None, max_age_s=3600, force=False):
    """Deletes earlier builds' profiles, and revokes their certificates unless
    it's the one in use. Each profile's name records its certificate and
    when it was made."""
    profiles = api('GET', '/profiles?limit=200')['data']
    now = time.time()
    revoked = set()  # each certificate has two profiles (app and widgets)
    for p in profiles:
        name = p['attributes']['name']
        parts = name.split()
        # "Homestead CI <cert id> <unix time> <APP|WIDGETS>"
        if not name.startswith(PROFILE_PREFIX + ' ') or len(parts) != 5:
            continue
        cert_id, made = parts[2], parts[3]
        if not force and made.isdigit() and now - int(made) < max_age_s:
            continue
        api('DELETE', f"/profiles/{p['id']}", ok_missing=True)
        if cert_id != keep_cert and cert_id not in revoked:
            api('DELETE', f'/certificates/{cert_id}', ok_missing=True)
            revoked.add(cert_id)
        print(f'Tidied up {name}')


def make_certificate():
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    csr = (x509.CertificateSigningRequestBuilder()
           .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'Homestead build')]))
           .sign(key, hashes.SHA256()))
    csr_pem = csr.public_bytes(serialization.Encoding.PEM).decode()
    body = {'data': {'type': 'certificates', 'attributes': {'certificateType': 'DISTRIBUTION', 'csrContent': csr_pem}}}
    try:
        res = api('POST', '/certificates', body)
    except RuntimeError as e:
        # Too many certificates: clear out every earlier build's, then retry.
        print(f'First try: {e}')
        tidy_old(keep_cert=None, force=True)
        res = api('POST', '/certificates', body)
    cert = x509.load_der_x509_certificate(base64.b64decode(res['data']['attributes']['certificateContent']))
    return res['data']['id'], key, cert


def install_identity(key, cert):
    password = secrets.token_hex(16)
    # The older PKCS#12 encryption: macOS keychains can't import the newer AES kind.
    encryption = (serialization.PrivateFormat.PKCS12.encryption_builder()
                  .kdf_rounds(50000)
                  .key_cert_algorithm(pkcs12.PBES.PBESv1SHA1And3KeyTripleDESCBC)
                  .hmac_hash(hashes.SHA1())
                  .build(password.encode()))
    p12 = pkcs12.serialize_key_and_certificates(b'homestead', key, cert, None, encryption)
    p12_path = RUNNER_TEMP / 'homestead.p12'
    p12_path.write_bytes(p12)
    kc_pass = secrets.token_hex(16)
    sh('security', 'create-keychain', '-p', kc_pass, str(KEYCHAIN))
    sh('security', 'set-keychain-settings', '-lut', '21600', str(KEYCHAIN))
    sh('security', 'unlock-keychain', '-p', kc_pass, str(KEYCHAIN))
    sh('security', 'import', str(p12_path), '-k', str(KEYCHAIN), '-P', password, '-f', 'pkcs12',
       '-T', '/usr/bin/codesign', '-T', '/usr/bin/security', '-T', '/usr/bin/productbuild')
    # Apple's intermediate certificate, so the chain is complete.
    wwdr = RUNNER_TEMP / 'AppleWWDRCAG3.cer'
    urllib.request.urlretrieve(WWDR_URL, wwdr)
    subprocess.run(['security', 'import', str(wwdr), '-k', str(KEYCHAIN)], capture_output=True)
    sh('security', 'set-key-partition-list', '-S', 'apple-tool:,apple:,codesign:', '-s', '-k', kc_pass, str(KEYCHAIN))
    existing = [k.strip().strip('"') for k in sh('security', 'list-keychains', '-d', 'user').splitlines() if k.strip()]
    sh('security', 'list-keychains', '-d', 'user', '-s', str(KEYCHAIN), *existing)
    p12_path.unlink()
    print(sh('security', 'find-identity', '-v', '-p', 'codesigning', str(KEYCHAIN)))


def bundle_id_resource(identifier):
    res = api('GET', f'/bundleIds?limit=200&filter[identifier]={urllib.parse.quote(identifier)}')
    for b in res['data']:
        if b['attributes']['identifier'] == identifier:
            return b['id']
    fail(f'App ID {identifier} is not registered. Add it under Certificates, IDs & Profiles → Identifiers.')


def ensure_capability(identifier, capability):
    """Switches a capability on for an App ID if it isn't already, so new
    profiles include it (e.g. Associated Domains for links that open the app)."""
    rid = bundle_id_resource(identifier)
    caps = [c['attributes'].get('capabilityType') for c in api('GET', f'/bundleIds/{rid}/bundleIdCapabilities')['data']]
    if capability in caps:
        return
    try:
        api('POST', '/bundleIdCapabilities', {'data': {
            'type': 'bundleIdCapabilities',
            'attributes': {'capabilityType': capability},
            'relationships': {'bundleId': {'data': {'type': 'bundleIds', 'id': rid}}}}})
        print(f'Turned on {capability} for {identifier}')
    except RuntimeError as e:
        print(f'::warning::Couldn\'t turn on {capability} for {identifier} ({e}). '
              'Fix: developer.apple.com → Identifiers → this ID → tick Associated Domains → Save.')


def make_profiles(cert_id):
    # Links to home.williamsadmin.co.uk/add/ open the app (Universal Links).
    ensure_capability(BUNDLES['APP'], 'ASSOCIATED_DOMAINS')
    made = int(time.time())
    names = {}
    dirs = [pathlib.Path.home() / 'Library/MobileDevice/Provisioning Profiles',
            pathlib.Path.home() / 'Library/Developer/Xcode/UserData/Provisioning Profiles']
    for d in dirs:
        d.mkdir(parents=True, exist_ok=True)
    for label, identifier in BUNDLES.items():
        name = f'{PROFILE_PREFIX} {cert_id} {made} {label}'
        res = api('POST', '/profiles', {'data': {
            'type': 'profiles',
            'attributes': {'name': name, 'profileType': 'IOS_APP_STORE'},
            'relationships': {
                'bundleId': {'data': {'type': 'bundleIds', 'id': bundle_id_resource(identifier)}},
                'certificates': {'data': [{'type': 'certificates', 'id': cert_id}]},
            }}})
        attrs = res['data']['attributes']
        content = base64.b64decode(attrs['profileContent'])
        for d in dirs:
            (d / f"{attrs['uuid']}.mobileprovision").write_bytes(content)
        names[label] = name
        print(f'Profile for {identifier}: {name}')
        # What the profile allows for sharing data with the widgets (the App Group).
        m = re.search(rb'<key>com.apple.security.application-groups</key>\s*<array>(.*?)</array>', content, re.S)
        groups = re.findall(rb'<string>(.*?)</string>', m.group(1)) if m else None
        caps = [c['attributes'].get('capabilityType') for c in api('GET', f'/bundleIds/{bundle_id_resource(identifier)}/bundleIdCapabilities')['data']]
        print(f'  capabilities: {", ".join(sorted(caps))}')
        print(f'  App Groups in profile: {[g.decode() for g in groups] if groups is not None else "none"}')
        if not groups or b'group.uk.co.williamsadmin.app' not in groups:
            print(f'::warning::{identifier} has no App Group group.uk.co.williamsadmin.app, so the widgets can\'t see the app\'s data. '
                  'Fix: developer.apple.com → Identifiers → this ID → App Groups → Configure → tick it.')
    return names


def identity_key():
    """The key that locks signing/identity.enc, derived from the API key
    secret, so only a build with that secret can read the file."""
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=b'homestead-signing-identity',
                info=b'v1').derive(os.environ['ASC_KEY_P8'].strip().encode())


def save_identity(cert_id, key, cert):
    blob = json.dumps({
        'cert_id': cert_id,
        'key': key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                 serialization.NoEncryption()).decode(),
        'cert': base64.b64encode(cert.public_bytes(serialization.Encoding.DER)).decode(),
    }).encode()
    nonce = secrets.token_bytes(12)
    sealed = AESGCM(identity_key()).encrypt(nonce, blob, b'homestead')
    IDENTITY.parent.mkdir(exist_ok=True)
    IDENTITY.write_text(json.dumps({'v': 1, 'nonce': base64.b64encode(nonce).decode(),
                                    'data': base64.b64encode(sealed).decode()}) + '\n')


def load_identity():
    """The stored certificate, if it's still valid for more than a month."""
    if not IDENTITY.exists():
        return None
    try:
        box = json.loads(IDENTITY.read_text())
        blob = AESGCM(identity_key()).decrypt(base64.b64decode(box['nonce']), base64.b64decode(box['data']), b'homestead')
        d = json.loads(blob)
        key = serialization.load_pem_private_key(d['key'].encode(), password=None)
        cert = x509.load_der_x509_certificate(base64.b64decode(d['cert']))
        cert_id = d['cert_id']
    except Exception as e:  # e.g. the API key secret was replaced
        print(f'Stored certificate unreadable ({type(e).__name__}); making a new one.')
        return None
    left = cert.not_valid_after_utc - datetime.datetime.now(datetime.timezone.utc)
    if left < datetime.timedelta(days=RENEW_DAYS):
        print('Stored certificate expires soon; making a new one.')
        return None
    if not api('GET', f'/certificates/{cert_id}', ok_missing=True):
        print('Stored certificate was revoked; making a new one.')
        return None
    return cert_id, key, cert


def setup():
    for v in ('ASC_KEY_ID', 'ASC_ISSUER_ID', 'ASC_KEY_P8', 'APPLE_TEAM_ID'):
        if not os.environ.get(v, '').strip():
            fail(f'The {v} secret is missing.')
    stored = load_identity()
    tidy_old(keep_cert=stored[0] if stored else None)
    changed = stored is None
    if stored:
        cert_id, key, cert = stored
        print(f'Using the stored certificate {cert_id}, valid until {cert.not_valid_after_utc:%d %b %Y}')
    else:
        cert_id, key, cert = make_certificate()
        save_identity(cert_id, key, cert)
        print(f'Made distribution certificate {cert_id}, valid until {cert.not_valid_after_utc:%d %b %Y}')
    install_identity(key, cert)
    names = make_profiles(cert_id)
    with open(os.environ.get('GITHUB_ENV', '/dev/null'), 'a') as env:
        env.write(f"HS_APP_PROFILE={names['APP']}\n")
        env.write(f"HS_WIDGET_PROFILE={names['WIDGETS']}\n")
        env.write(f'HS_KEYCHAIN={KEYCHAIN}\n')
        env.write(f"SIGNING_IDENTITY_CHANGED={'1' if changed else '0'}\n")


def cleanup():
    if KEYCHAIN.exists():
        subprocess.run(['security', 'delete-keychain', str(KEYCHAIN)], capture_output=True)


if __name__ == '__main__':
    {'setup': setup, 'cleanup': cleanup}.get(sys.argv[1] if len(sys.argv) > 1 else '', lambda: fail('Use setup or cleanup'))()
