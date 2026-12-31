"""Puts Homestead's Google Play store listing in place: name, short and full
descriptions, contact details, icon, feature graphic and phone screenshots.

Everything comes from store/: play-listing.json for the words, and the
pictures in store/ and store/play-phone/ (made with the brand kit). Run by
the "Play store listing" workflow with PLAY_SERVICE_ACCOUNT_JSON. The
service account needs "Manage store presence" in Play Console.
"""
import glob, json, os, sys
sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', '..', 'scripts'))
from play_upload import API, UPLOAD, PlayError, access_token, call  # noqa: E402

STORE = os.path.join(os.path.dirname(__file__), '..', '..', 'store')


def main():
    text = json.load(open(os.path.join(STORE, 'play-listing.json')))
    assert len(text['title']) <= 30 and len(text['shortDescription']) <= 80 and len(text['fullDescription']) <= 4000
    pics = {
        'icon': [os.path.join(STORE, 'play-icon-512.png')],
        'featureGraphic': [os.path.join(STORE, 'play-feature-graphic-1024x500.png')],
        'phoneScreenshots': sorted(glob.glob(os.path.join(STORE, 'play-phone', '*.png'))),
    }
    token = access_token(json.loads(os.environ['PLAY_SERVICE_ACCOUNT_JSON']))
    edit = call(token, 'POST', f'{API}/edits', {})['id']
    try:
        details = call(token, 'GET', f'{API}/edits/{edit}/details')
        lang = details.get('defaultLanguage') or 'en-GB'
        print('Default language:', lang)
        call(token, 'PUT', f'{API}/edits/{edit}/listings/{lang}',
             {'language': lang, 'title': text['title'], 'shortDescription': text['shortDescription'],
              'fullDescription': text['fullDescription']})
        print('Name and descriptions set.')
        for kind, files in pics.items():
            call(token, 'DELETE', f'{API}/edits/{edit}/listings/{lang}/{kind}')
            for f in files:
                call(token, 'POST', f'{UPLOAD}/edits/{edit}/listings/{lang}/{kind}?uploadType=media',
                     data=open(f, 'rb').read(), ctype='image/png')
            print(f'{kind}: {len(files)} uploaded')
        try:
            call(token, 'POST', f'{API}/edits/{edit}:commit')
            print('::notice::Store listing saved and sent to Google.')
        except PlayError as e:
            print('Commit said', e.status, e)
            if e.status == 403:
                raise
            call(token, 'POST', f'{API}/edits/{edit}:commit?changesNotSentForReview=true')
            print('::notice::Store listing saved. Send it for review in Play Console → Publishing overview.')
        # Contact details are a separate setting: try them on their own.
        try:
            edit = call(token, 'POST', f'{API}/edits', {})['id']
            call(token, 'PATCH', f'{API}/edits/{edit}/details',
                 {'contactEmail': text['contactEmail'], 'contactWebsite': text['contactWebsite'], 'defaultLanguage': lang})
            try:
                call(token, 'POST', f'{API}/edits/{edit}:commit')
            except PlayError:
                call(token, 'POST', f'{API}/edits/{edit}:commit?changesNotSentForReview=true')
            print('Contact details saved.')
        except PlayError as e:
            print(f'::warning::Contact details not saved ({e.status}: {e}). Add them in Play Console → Store settings.')
    except PlayError as e:
        try:
            call(token, 'DELETE', f'{API}/edits/{edit}')
        except PlayError:
            pass
        if e.status == 403 or 'permission' in str(e).lower():
            # Not allowed (yet): Google can take a while to apply a new
            # permission. A warning rather than a failure, so retries don't
            # send a "run failed" email each time.
            print('::warning::Google Play hasn\'t allowed the store listing yet (needs "Manage store presence": '
                  'Play Console → Users and permissions → the service account → App permissions → Homestead). Nothing was changed.')
            print('NOT_ALLOWED_YET')
            return
        sys.exit(f'::error::Google Play said {e.status}: {e}.')


if __name__ == '__main__':
    main()
