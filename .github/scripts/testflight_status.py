"""Reports where Homestead's iPhone builds are with Apple's TestFlight.

Run by .github/workflows/testflight-status.yml (Actions -> TestFlight
status -> Run workflow). It only asks Apple, through the App Store Connect
key the iPhone build already uses, and changes nothing. It shows, for the
latest builds, Apple's beta review (Waiting for Review, In Review,
Approved or Rejected) and whether external testers can install it, and for
each tester group how many testers and builds it has. No tester's name or
email is shown.

Needs ASC_KEY_P8, ASC_KEY_ID and ASC_ISSUER_ID. Python packages: pyjwt,
cryptography.
"""
import datetime
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

import jwt

API = 'https://api.appstoreconnect.apple.com'
BUNDLE_ID = 'uk.co.williamsadmin.app'

WORDS = {
    # Apple's beta review
    'WAITING_FOR_REVIEW': 'Waiting for Review', 'IN_REVIEW': 'In Review',
    'APPROVED': 'Approved', 'REJECTED': 'Rejected',
    # Whether testers can install a build
    'PROCESSING': 'Processing', 'PROCESSING_EXCEPTION': 'Processing failed',
    'MISSING_EXPORT_COMPLIANCE': 'Missing export compliance', 'READY_FOR_BETA_TESTING': 'Ready to test',
    'IN_BETA_TESTING': 'Testing', 'EXPIRED': 'Expired', 'READY_FOR_BETA_SUBMISSION': 'Ready to submit',
    'IN_EXPORT_COMPLIANCE_REVIEW': 'Export compliance review', 'WAITING_FOR_BETA_REVIEW': 'Waiting for Review',
    'IN_BETA_REVIEW': 'In Review', 'BETA_REJECTED': 'Rejected', 'BETA_APPROVED': 'Approved',
    'VALID': 'Ready', 'FAILED': 'Failed', 'INVALID': 'Invalid',
}


def word(v):
    return WORDS.get(v, (v or '-').replace('_', ' ').capitalize())


def uk_time(v):
    # Apple gives US Pacific time; show UK time (UTC, or BST in summer).
    if not v:
        return ''
    t = datetime.datetime.fromisoformat(v.replace('Z', '+00:00')).astimezone(datetime.timezone.utc)
    return t.strftime('%d %b %H:%M') + ' UTC'


def token():
    now = int(time.time())
    return jwt.encode(
        {'iss': os.environ['ASC_ISSUER_ID'].strip(), 'iat': now, 'exp': now + 10 * 60, 'aud': 'appstoreconnect-v1'},
        os.environ['ASC_KEY_P8'].strip(), algorithm='ES256',
        headers={'kid': os.environ['ASC_KEY_ID'].strip(), 'typ': 'JWT'})


def get(path, **params):
    url = API + path + ('?' + urllib.parse.urlencode(params) if params else '')
    req = urllib.request.Request(url, headers={'Authorization': f'Bearer {token()}'})  # GET only
    try:
        with urllib.request.urlopen(req, timeout=60) as res:
            return json.loads(res.read() or b'{}')
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return {'data': None}
        raise SystemExit(f'::error::Apple said {e.code} for {path}: {e.read().decode(errors="replace")[:300]}')


def main():
    for k in ('ASC_KEY_P8', 'ASC_KEY_ID', 'ASC_ISSUER_ID'):
        if not os.environ.get(k, '').strip():
            raise SystemExit(f'::error::{k} is not set in the repository secrets.')
    apps = get('/v1/apps', **{'filter[bundleId]': BUNDLE_ID, 'fields[apps]': 'name'})['data']
    if not apps:
        raise SystemExit(f'::error::No app with bundle ID {BUNDLE_ID} in App Store Connect.')
    app = apps[0]['id']

    lines = ['## Homestead on TestFlight', '',
             '| Build | Uploaded | Apple beta review | External testers | Internal testers |',
             '|---|---|---|---|---|']
    # Newest by build number: a build Apple is still processing may have no upload date yet.
    builds = get('/v1/builds', **{'filter[app]': app, 'sort': '-version', 'limit': '6',
                                  'fields[builds]': 'version,uploadedDate,processingState,expired'})['data']
    for b in builds:
        a = b['attributes']
        review = get(f"/v1/builds/{b['id']}/betaAppReviewSubmission")['data']
        detail = get(f"/v1/builds/{b['id']}/buildBetaDetail")['data'] or {'attributes': {}}
        d = detail['attributes']
        rv = word(review['attributes'].get('betaReviewState')) if review else 'Not submitted'
        if review and review['attributes'].get('submittedDate'):
            rv += f" (sent {review['attributes']['submittedDate'][:10]})"
        ext = 'Expired' if a.get('expired') else word(d.get('externalBuildState'))
        intl = 'Expired' if a.get('expired') else word(d.get('internalBuildState'))
        if a.get('processingState') not in (None, 'VALID'):
            ext = intl = word(a['processingState'])
        lines.append(f"| {a.get('version')} | {uk_time(a.get('uploadedDate')) or 'Processing'} | {rv} | {ext} | {intl} |")

    lines += ['', '| Tester group | Kind | Testers | Builds in it | Public link |', '|---|---|---|---|---|']
    groups = get('/v1/betaGroups', **{'filter[app]': app, 'limit': '50',
                                      'fields[betaGroups]': 'name,isInternalGroup,publicLinkEnabled,publicLink'})['data']
    for g in groups:
        a = g['attributes']
        testers = get(f"/v1/betaGroups/{g['id']}/relationships/betaTesters", limit='200')
        n_testers = testers.get('meta', {}).get('paging', {}).get('total', len(testers.get('data') or []))
        gb = get(f"/v1/betaGroups/{g['id']}/builds", limit='50', **{'fields[builds]': 'version'})['data'] or []
        versions = ', '.join(sorted({x['attributes']['version'] for x in gb}, key=lambda v: int(v) if v.isdigit() else 0)) or 'none'
        link = (a.get('publicLink') or 'on') if a.get('publicLinkEnabled') else 'off'
        lines.append(f"| {a.get('name')} | {'Internal' if a.get('isInternalGroup') else 'External'} | {n_testers} | {versions} | {link} |")

    out = '\n'.join(lines) + '\n'
    print(out)
    summary = os.environ.get('GITHUB_STEP_SUMMARY')
    if summary:
        with open(summary, 'a') as f:
            f.write(out)


if __name__ == '__main__':
    main()
