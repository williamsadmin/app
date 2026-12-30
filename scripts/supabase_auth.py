"""Sets Supabase's login settings for all the Homestead apps:

  * where links in login emails go (Home, unless the app that sent the
    email is one of the allowed websites), and
  * the wording and look of those emails, so they say Homestead.

Run by the "Supabase functions" workflow with SUPABASE_ACCESS_TOKEN.
    python3 scripts/supabase_auth.py
"""
import json, os, sys, urllib.error, urllib.request

PROJECT = os.environ.get('PROJECT', 'hiaqlvjsbxhiqgxkyclt')
API = f'https://api.supabase.com/v1/projects/{PROJECT}/config/auth'
HOME = 'https://home.williamsadmin.co.uk'
# Every site can ask for its own page back; anything else goes to Home.
ALLOW = [
    'https://home.williamsadmin.co.uk/**',
    'https://keeper.williamsadmin.co.uk/**',
    'https://fuel.williamsadmin.co.uk/**',
    'https://todo.williamsadmin.co.uk/**',
    'https://gift.williamsadmin.co.uk/**',
]

PAGE = '''<!DOCTYPE html>
<html lang="en-GB"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light only"><title>@@TITLE@@</title></head>
<body style="margin:0;padding:0;background:#EEF0EA;">
<div style="display:none;max-height:0;overflow:hidden;">@@TEXT@@</div>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#EEF0EA;padding:32px 12px;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;">
<tr><td align="center">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:500px;">
<tr><td style="padding:0 4px 18px;">
  <table role="presentation" cellpadding="0" cellspacing="0"><tr>
    <td style="padding-right:12px;"><img src="https://home.williamsadmin.co.uk/email-logo.png" width="44" height="44" alt="Homestead" style="display:block;border:0;"></td>
    <td><div style="font-size:21px;font-weight:800;color:#1B2A1C;letter-spacing:-0.3px;line-height:1.15;">Homestead</div>
        <div style="font-size:12.5px;color:#6A7166;margin-top:2px;">Keeper &middot; Fuel &middot; To Do &middot; Occasions &middot; Wishlists</div></td>
  </tr></table>
</td></tr>
<tr><td style="background:#FFFFFF;border-radius:18px;border:1px solid #DFE3D9;overflow:hidden;">
  <div style="height:6px;background:#293A2A;border-radius:18px 18px 0 0;font-size:0;line-height:0;">&nbsp;</div>
  <div style="padding:28px 28px 30px;">
  <h1 style="margin:0 0 12px;font-size:22px;line-height:1.3;color:#141A14;font-weight:800;letter-spacing:-0.2px;">@@TITLE@@</h1>
  <p style="margin:0 0 24px;font-size:15.5px;line-height:1.6;color:#3B4339;">@@TEXT@@</p>
  <table role="presentation" cellpadding="0" cellspacing="0"><tr><td style="border-radius:12px;background:#293A2A;">
    <a href="{{ .ConfirmationURL }}" style="display:inline-block;padding:14px 26px;font-size:15.5px;font-weight:700;color:#F3EBD2;text-decoration:none;border-radius:12px;">@@BUTTON@@</a>
  </td></tr></table>
  <p style="margin:26px 0 0;padding-top:18px;border-top:1px solid #ECEEE8;font-size:12.5px;line-height:1.55;color:#7A8176;">If the button doesn't work, copy this link into your browser:<br><a href="{{ .ConfirmationURL }}" style="color:#3D5A3F;word-break:break-all;">{{ .ConfirmationURL }}</a></p>
  </div>
</td></tr>
<tr><td style="padding:18px 8px 0;font-size:12.5px;line-height:1.6;color:#7A8176;">
  @@WHY@@
</td></tr>
<tr><td style="padding:14px 8px 0;font-size:12px;line-height:1.6;color:#8E9489;">
  Homestead is made by Williams Administration Ltd.<br>
  <a href="https://home.williamsadmin.co.uk/about/" style="color:#5B6657;">About</a> &middot;
  <a href="https://home.williamsadmin.co.uk/privacy/" style="color:#5B6657;">Privacy</a> &middot;
  <a href="mailto:contact@williamsadmin.co.uk" style="color:#5B6657;">contact@williamsadmin.co.uk</a>
</td></tr>
</table>
</td></tr></table>
</body></html>'''

NOT_YOU = "If this wasn't you, you can ignore this email."
EMAILS = {
    'confirmation': ('Confirm your Homestead account', 'Confirm your email address',
                     'Thanks for signing up. Tap below to confirm your email address and finish setting up your account. One account works in all the Homestead apps.',
                     'Confirm email address', "You're getting this because this email address was used to sign up to Homestead. " + NOT_YOU),
    'recovery': ('Reset your Homestead password', 'Reset your password',
                 'Tap below to choose a new password for your Homestead account. The link works once and expires soon.',
                 'Choose a new password', "You're getting this because someone asked to reset the password for this email address. " + NOT_YOU),
    'magic_link': ('Your Homestead login link', 'Log in to Homestead',
                   'Tap below to log in. The link works once and expires soon.',
                   'Log in', "You're getting this because someone asked to log in with this email address. " + NOT_YOU),
    'email_change': ('Confirm your new email for Homestead', 'Confirm your new email address',
                     'Tap below to change your Homestead account\'s email address from {{ .Email }} to {{ .NewEmail }}.',
                     'Confirm new email', "You're getting this because someone asked to change a Homestead account's email address. " + NOT_YOU),
    'invite': ("You've been invited to Homestead", "You've been invited to Homestead",
               'Tap below to accept the invitation and set up your account.',
               'Accept invitation', "You're getting this because someone invited this email address to Homestead. " + NOT_YOU),
}


def call(method, body=None, fail=True):
    req = urllib.request.Request(API, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={'Authorization': 'Bearer ' + os.environ['SUPABASE_ACCESS_TOKEN'],
                                          'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        msg = f'Supabase said {e.code}: {e.read().decode()[:500]}'
        if fail:
            sys.exit('::error::' + msg)
        print('::warning::' + msg)
        return None


def main():
    now = call('GET')
    print('Before: site_url =', now.get('site_url'))
    print('Before: redirect URLs =', now.get('uri_allow_list'))
    have = [u.strip() for u in (now.get('uri_allow_list') or '').split(',') if u.strip()]
    allow = have + [u for u in ALLOW if u not in have]
    change = {'site_url': HOME, 'uri_allow_list': ','.join(allow)}
    for kind, (subject, title, text, button, why) in EMAILS.items():
        change[f'mailer_subjects_{kind}'] = subject
        change[f'mailer_templates_{kind}_content'] = (PAGE.replace('@@TITLE@@', title).replace('@@TEXT@@', text)
                                                     .replace('@@BUTTON@@', button).replace('@@WHY@@', why))
    # In parts, so one refusal doesn't stop the rest.
    links = {k: change.pop(k) for k in ('site_url', 'uri_allow_list')}
    ok = True
    after = call('PATCH', links, fail=False)
    if after:
        print('After: site_url =', after.get('site_url'))
        print('After: redirect URLs =', after.get('uri_allow_list'))
    else:
        ok = False
        print('::warning::Login links not changed.')
    if not now.get('smtp_host'):
        # Supabase's free plan only allows custom emails with your own sender.
        print('::notice::Login links done. The Homestead emails need your own email sender first (Supabase → Authentication → '
              'Emails → SMTP settings; see "Login emails" in store/README.md), as Supabase\'s free plan only allows them with one. Then run this again.')
        sys.exit(0 if ok else 1)
    for kind in EMAILS:
        part = {k: v for k, v in change.items() if f'_{kind}' in k}
        if call('PATCH', part, fail=False) is None:
            ok = False
            print(f'::warning::The {kind} email wasn\'t changed.')
        else:
            print('Email updated:', kind)
    after = call('GET')
    if after.get('smtp_host'):
        print('Sent from your own email server:', after.get('smtp_admin_email'))
    else:
        print('::notice::Emails still come from Supabase\'s built-in sender ("Supabase Auth"). Its name can only change with your own email sender (custom SMTP).')
    if not ok:
        sys.exit(1)


if __name__ == '__main__':
    main()
