#!/usr/bin/env python3
"""App Store signing for the cloud build, using the App Store Connect API.

  ci_signing.py setup    Creates a distribution certificate and App Store
                         provisioning profiles for the app and the widgets,
                         puts them where Xcode looks, and writes their names
                         to $GITHUB_ENV for the build.
  ci_signing.py cleanup  Removes the temporary keychain.

No Mac or registered iPhone is needed: App Store profiles don't list devices.
Each build makes its own certificate (its private key only ever exists on
the build machine) and revokes the ones earlier builds made, once they're
over an hour old so a build still being processed by Apple isn't affected.
Revoking a distribution certificate doesn't affect builds already uploaded.

Needs: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_P8 (the .p8 file's text),
APPLE_TEAM_ID. Python packages: pyjwt, cryptography.
"""
import base64
import datetime
import json
import os
import pathlib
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


def tidy_old(max_age_s=3600, force=False):
    """Revokes certificates (and deletes profiles) from earlier builds.
    Each profile's name records its certificate and when it was made."""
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
        if cert_id not in revoked:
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
        tidy_old(force=True)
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


def make_profiles(cert_id):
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
    return names


def setup():
    for v in ('ASC_KEY_ID', 'ASC_ISSUER_ID', 'ASC_KEY_P8', 'APPLE_TEAM_ID'):
        if not os.environ.get(v, '').strip():
            fail(f'The {v} secret is missing.')
    tidy_old()
    cert_id, key, cert = make_certificate()
    print(f'Made distribution certificate {cert_id}, valid until {cert.not_valid_after_utc:%d %b %Y}')
    install_identity(key, cert)
    names = make_profiles(cert_id)
    with open(os.environ.get('GITHUB_ENV', '/dev/null'), 'a') as env:
        env.write(f"HS_APP_PROFILE={names['APP']}\n")
        env.write(f"HS_WIDGET_PROFILE={names['WIDGETS']}\n")
        env.write(f'HS_KEYCHAIN={KEYCHAIN}\n')


def cleanup():
    if KEYCHAIN.exists():
        subprocess.run(['security', 'delete-keychain', str(KEYCHAIN)], capture_output=True)


if __name__ == '__main__':
    {'setup': setup, 'cleanup': cleanup}.get(sys.argv[1] if len(sys.argv) > 1 else '', lambda: fail('Use setup or cleanup'))()
