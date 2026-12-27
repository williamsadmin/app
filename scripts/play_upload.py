"""Uploads the Android app to Google Play's internal testing track.

Needs the PLAY_SERVICE_ACCOUNT_JSON secret: the key of a Google Cloud
service account that has been invited to Play Console with permission to
release to testing tracks (see README).

    python3 scripts/play_upload.py path/to/app.aab
"""
import json, os, sys, time, urllib.error, urllib.parse, urllib.request
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding
import base64

PACKAGE = 'uk.co.williamsadmin.app'
TRACK = 'internal'
API = f'https://androidpublisher.googleapis.com/androidpublisher/v3/applications/{PACKAGE}'
UPLOAD = f'https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications/{PACKAGE}'


def b64(b):
    return base64.urlsafe_b64encode(b).rstrip(b'=').decode()


def access_token(sa):
    now = int(time.time())
    head = b64(json.dumps({'alg': 'RS256', 'typ': 'JWT'}).encode())
    claims = b64(json.dumps({'iss': sa['client_email'], 'scope': 'https://www.googleapis.com/auth/androidpublisher',
                             'aud': sa.get('token_uri', 'https://oauth2.googleapis.com/token'), 'iat': now, 'exp': now + 3600}).encode())
    key = serialization.load_pem_private_key(sa['private_key'].encode(), password=None)
    sig = b64(key.sign(f'{head}.{claims}'.encode(), padding.PKCS1v15(), hashes.SHA256()))
    body = urllib.parse.urlencode({'grant_type': 'urn:ietf:params:oauth:grant-type:jwt-bearer', 'assertion': f'{head}.{claims}.{sig}'}).encode()
    with urllib.request.urlopen(sa.get('token_uri', 'https://oauth2.googleapis.com/token'), body) as r:
        return json.load(r)['access_token']


class PlayError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def call(token, method, url, body=None, data=None, ctype='application/json'):
    if body is not None:
        data = json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={'Authorization': f'Bearer {token}', 'Content-Type': ctype})
    try:
        with urllib.request.urlopen(req, timeout=600) as r:
            text = r.read()
            return json.loads(text) if text else {}
    except urllib.error.HTTPError as e:
        try:
            msg = json.load(e)['error']['message']
        except Exception:
            msg = str(e)
        raise PlayError(e.code, msg)


def release(token, aab, status):
    edit = call(token, 'POST', f'{API}/edits', {})['id']
    with open(aab, 'rb') as f:
        bundle = call(token, 'POST', f'{UPLOAD}/edits/{edit}/bundles?uploadType=media', data=f.read(), ctype='application/octet-stream')
    code = str(bundle['versionCode'])
    call(token, 'PUT', f'{API}/edits/{edit}/tracks/{TRACK}',
         {'track': TRACK, 'releases': [{'name': f'1.0.{code}', 'versionCodes': [code], 'status': status}]})
    call(token, 'POST', f'{API}/edits/{edit}:commit')
    return code


def main():
    sa = json.loads(os.environ['PLAY_SERVICE_ACCOUNT_JSON'])
    token = access_token(sa)
    try:
        code = release(token, sys.argv[1], 'completed')
        print(f'::notice::Build {code} is in Google Play internal testing. Testers get it from the Play Store in a few minutes.')
    except PlayError as e:
        if 'draft' in str(e).lower():
            # Until the app's first release has been rolled out by hand,
            # Google only accepts drafts.
            code = release(token, sys.argv[1], 'draft')
            print(f'::warning::Build {code} is in Play Console as a draft: until the first release is rolled out, Google only takes drafts. '
                  'Play Console → Test and release → Internal testing → Edit release → Save → Roll out.')
        elif e.status == 404 or 'not found' in str(e).lower():
            sys.exit(f'::error::Google Play doesn\'t know this app yet ({e}). Create it in Play Console and upload the first build by hand '
                     '(Homestead.aab from the "android" release on GitHub): after that, builds upload on their own.')
        elif e.status in (401, 403):
            sys.exit(f'::error::Google Play refused the upload ({e}). In Play Console → Users and permissions, check the service account '
                     'has "Release to testing tracks" for Homestead.')
        else:
            sys.exit(f'::error::Google Play upload failed: {e}')


if __name__ == '__main__':
    main()
