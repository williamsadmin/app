"""The Android upload key, for the Android build on GitHub.

Google Play re-signs the app with its own key; this one only proves to
Google that an upload came from these builds. It's made by the first build
and kept in signing/android-upload.enc, encrypted (AES-GCM) with a key
derived from the ASC_KEY_P8 secret (as the iPhone certificate is), so only
these builds can unlock it.

If it's ever lost (or ASC_KEY_P8 is replaced), delete the file: the next
build makes a new key, and Play Console → Test and release → App integrity
→ "Request upload key reset" swaps Google's copy over.

    python3 scripts/android_signing.py unlock   # sets HS_KEYSTORE, HS_KEYSTORE_PASSWORD
"""
import base64, json, os, pathlib, secrets, subprocess, sys
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

STORE = pathlib.Path(__file__).resolve().parent.parent / 'signing' / 'android-upload.enc'


def lock_key():
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=b'homestead-android-upload',
                info=b'v1').derive(os.environ['ASC_KEY_P8'].strip().encode())


def env(name, value, secret=False):
    if secret:
        print(f'::add-mask::{value}')
    with open(os.environ['GITHUB_ENV'], 'a') as f:
        f.write(f'{name}={value}\n')


def make(path):
    password = secrets.token_urlsafe(24)
    subprocess.run(['keytool', '-genkeypair', '-keystore', str(path), '-storetype', 'PKCS12',
                    '-alias', 'homestead', '-keyalg', 'RSA', '-keysize', '4096', '-validity', '36500',
                    '-dname', 'CN=Homestead, C=GB', '-storepass', password, '-keypass', password],
                   check=True, capture_output=True)
    blob = json.dumps({'password': password, 'keystore': base64.b64encode(path.read_bytes()).decode()}).encode()
    nonce = secrets.token_bytes(12)
    sealed = AESGCM(lock_key()).encrypt(nonce, blob, b'homestead-android')
    STORE.parent.mkdir(exist_ok=True)
    STORE.write_text(json.dumps({'v': 1, 'nonce': base64.b64encode(nonce).decode(),
                                 'data': base64.b64encode(sealed).decode()}) + '\n')
    return password


def unlock():
    path = pathlib.Path(os.environ['RUNNER_TEMP']) / 'upload.p12'
    if STORE.exists():
        box = json.loads(STORE.read_text())
        try:
            d = json.loads(AESGCM(lock_key()).decrypt(base64.b64decode(box['nonce']), base64.b64decode(box['data']), b'homestead-android'))
        except Exception:
            sys.exit('::error::signing/android-upload.enc won\'t unlock: ASC_KEY_P8 has changed since it was made. '
                     'Delete the file to make a new upload key, then reset it in Play Console (App integrity → Request upload key reset).')
        path.write_bytes(base64.b64decode(d['keystore']))
        password = d['password']
        print('Using the stored upload key.')
    else:
        password = make(path)
        env('ANDROID_KEY_CHANGED', '1')
        print('Made a new upload key (saved encrypted in signing/android-upload.enc).')
    env('HS_KEYSTORE_PASSWORD', password, secret=True)
    env('HS_KEYSTORE', str(path))
    # Its fingerprint: what Play Console shows for the upload key.
    out = subprocess.run(['keytool', '-list', '-v', '-keystore', str(path), '-storepass', password, '-alias', 'homestead'],
                         check=True, capture_output=True, text=True).stdout
    for line in out.splitlines():
        if line.strip().startswith(('SHA1:', 'SHA256:')):
            print('Upload key', line.strip())


if __name__ == '__main__':
    if sys.argv[1:] != ['unlock']:
        sys.exit(__doc__)
    unlock()
