"""Sends an iPhone build to the External Testers group and Apple's beta review.

Run by .github/workflows/testflight-external.yml: by hand (Actions ->
Send to external testers -> Run workflow), or by the iOS build when its
"Also send to external testers" box is ticked. Every build goes to the
internal Family group anyway; this is only for external testers.

Steps: wait for Apple to finish processing the build, add it to the group,
fill in "What to Test", and submit it for beta review (testers get it once
Apple approves). Each step is skipped if it's already been done, so running
it twice is harmless.

Needs ASC_KEY_P8, ASC_KEY_ID and ASC_ISSUER_ID; BUILD ('latest' or a build
number), GROUP (default "External Testers"), NOTES (What to Test) and
WAIT_MINUTES. Python packages: pyjwt, cryptography.
"""
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

import jwt

API = 'https://api.appstoreconnect.apple.com'
BUNDLE_ID = 'uk.co.williamsadmin.app'
DEFAULT_NOTES = ('The latest Homestead update. Please try Home and any apps you use '
                 '(Keeper, Fuel, To Do, Occasions, Wishlists), and tell us if anything '
                 "looks wrong or doesn't work.")


def token():
    now = int(time.time())
    return jwt.encode(
        {'iss': os.environ['ASC_ISSUER_ID'].strip(), 'iat': now, 'exp': now + 10 * 60, 'aud': 'appstoreconnect-v1'},
        os.environ['ASC_KEY_P8'].strip(), algorithm='ES256',
        headers={'kid': os.environ['ASC_KEY_ID'].strip(), 'typ': 'JWT'})


def api(method, path, body=None, **params):
    url = API + path + ('?' + urllib.parse.urlencode(params) if params else '')
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={'Authorization': f'Bearer {token()}', 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=60) as res:
            raw = res.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        if method == 'GET' and e.code == 404:
            return {'data': None}
        detail = e.read().decode(errors='replace')
        try:
            detail = '; '.join(f"{x.get('title')}: {x.get('detail')}" for x in json.loads(detail).get('errors', [])) or detail
        except ValueError:
            pass
        raise SystemExit(f'::error::{method} {path} failed ({e.code}): {detail[:500]}')


def find_build(app, wanted):
    params = {'filter[app]': app, 'limit': '1', 'fields[builds]': 'version,processingState,expired'}
    if wanted == 'latest':
        params['sort'] = '-version'
    else:
        params['filter[version]'] = wanted
    data = api('GET', '/v1/builds', **params)['data']
    return data[0] if data else None


def main():
    for k in ('ASC_KEY_P8', 'ASC_KEY_ID', 'ASC_ISSUER_ID'):
        if not os.environ.get(k, '').strip():
            raise SystemExit(f'::error::{k} is not set in the repository secrets.')
    wanted = (os.environ.get('BUILD') or 'latest').strip()
    group_name = (os.environ.get('GROUP') or 'External Testers').strip()
    notes = (os.environ.get('NOTES') or '').strip() or DEFAULT_NOTES
    wait = int(os.environ.get('WAIT_MINUTES') or '60')

    apps = api('GET', '/v1/apps', **{'filter[bundleId]': BUNDLE_ID, 'fields[apps]': 'primaryLocale'})['data']
    if not apps:
        raise SystemExit(f'::error::No app with bundle ID {BUNDLE_ID} in App Store Connect.')
    app, locale = apps[0]['id'], apps[0]['attributes'].get('primaryLocale') or 'en-GB'

    # 1. Wait for Apple to finish processing it.
    deadline = time.time() + wait * 60
    while True:
        b = find_build(app, wanted)
        state = b and b['attributes'].get('processingState')
        if b and state == 'VALID':
            break
        if b and state in ('FAILED', 'INVALID'):
            raise SystemExit(f"::error::Apple couldn't process build {b['attributes']['version']} ({state}).")
        if time.time() > deadline:
            raise SystemExit(f'::error::Build {wanted} still isn\'t ready after {wait} minutes. Run "Send to external testers" again later.')
        print(f"Waiting for Apple to process build {wanted}…" + (f' ({state})' if state else ' (not there yet)'), flush=True)
        time.sleep(60)
    build, number = b['id'], b['attributes']['version']
    if b['attributes'].get('expired'):
        raise SystemExit(f'::error::Build {number} has expired.')
    print(f'Build {number} is processed.')

    # 2. Into the external group.
    groups = api('GET', '/v1/betaGroups', **{'filter[app]': app, 'filter[name]': group_name,
                                              'fields[betaGroups]': 'name,isInternalGroup'})['data'] or []
    groups = [g for g in groups if g['attributes']['name'] == group_name and not g['attributes'].get('isInternalGroup')]
    if not groups:
        raise SystemExit(f'::error::No external TestFlight group called "{group_name}".')
    group = groups[0]['id']
    in_group = {x['id'] for x in (api('GET', f'/v1/betaGroups/{group}/relationships/builds', limit='200')['data'] or [])}
    if build in in_group:
        print(f'Already in {group_name}.')
    else:
        api('POST', f'/v1/betaGroups/{group}/relationships/builds', {'data': [{'type': 'builds', 'id': build}]})
        print(f'Added to {group_name}.')

    # 3. What to Test.
    locs = api('GET', f'/v1/builds/{build}/betaBuildLocalizations', limit='50')['data'] or []
    if locs:
        for loc in locs:
            api('PATCH', f"/v1/betaBuildLocalizations/{loc['id']}",
                {'data': {'type': 'betaBuildLocalizations', 'id': loc['id'], 'attributes': {'whatsNew': notes}}})
    else:
        api('POST', '/v1/betaBuildLocalizations', {'data': {
            'type': 'betaBuildLocalizations', 'attributes': {'locale': locale, 'whatsNew': notes},
            'relationships': {'build': {'data': {'type': 'builds', 'id': build}}}}})
    print('What to Test filled in.')

    # 4. Apple's beta review.
    review = api('GET', f'/v1/builds/{build}/betaAppReviewSubmission')['data']
    approved = bool(review) and review['attributes'].get('betaReviewState') == 'APPROVED'
    if review:
        print(f"Already sent for review: {review['attributes'].get('betaReviewState')}.")
    else:
        api('POST', '/v1/betaAppReviewSubmissions', {'data': {
            'type': 'betaAppReviewSubmissions', 'relationships': {'build': {'data': {'type': 'builds', 'id': build}}}}})
        print('Sent to Apple for beta review.')

    msg = (f'Build {number} is in {group_name} and Apple has approved it, so external testers can install it now.'
           if approved else
           f'Build {number} is in {group_name} and with Apple for beta review. '
           'External testers get it once Apple approves (often within hours now the first build is approved).')
    print(f'::notice::{msg}')
    summary = os.environ.get('GITHUB_STEP_SUMMARY')
    if summary:
        with open(summary, 'a') as f:
            f.write(f'## Sent to external testers\n\n{msg}\n\nWhat to Test: {notes}\n')


if __name__ == '__main__':
    main()
