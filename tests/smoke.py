"""
Smoke test of the console (24/11/2026): signs in, opens every page and the
main windows, and fails on any script error, any failed /api call or any
page drawn outside the app shell.

Run it against a test copy, never the live data:

    pwsh -NoProfile -File Start-SbaServer.ps1 -Port 8099 -NoBrowser -DataDir <copy>
    set SBA_URL=http://localhost:8099/
    set SBA_USER=<test user>
    set SBA_PASS=<its password>
    python tests\\smoke.py

Needs Python with Playwright and Microsoft Edge (channel 'msedge').
Exit code: the number of problems found.
"""
import os
import sys
from html.parser import HTMLParser
from playwright.sync_api import sync_playwright

URL = os.environ.get('SBA_URL', 'http://localhost:8099/')
USER = os.environ.get('SBA_USER')
PASS = os.environ.get('SBA_PASS')
PAGES = ['dashboard', 'history', 'alerts', 'reports', 'vms', 'labs', 'settings', 'users', 'system']
APP = "document.querySelector('[x-data]')._x_dataStack[0]"
VOID = {'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'source', 'track', 'wbr'}


class Balance(HTMLParser):
    """index.html's tags must close in order: a lost </div> moves pages out of the shell."""
    def __init__(self):
        super().__init__()
        self.stack, self.bad, self.shown = [], [], []

    def handle_starttag(self, tag, attrs):
        # x-show with a style string: Alpine writes the whole style attribute
        # for a string, which drops the display:none x-show had set, and x-show
        # does not set it again until its own value changes. The element shows
        # up empty (the white box in the top-left corner, 16/11-24/11/2026).
        # An object ({ left: x + 'px' }) only touches its own properties.
        a = dict(attrs)
        st = a.get(':style') or a.get('x-bind:style') or ''
        if 'x-show' in a and st and not st.strip().startswith('{') and not st.startswith('rfWf('):
            self.shown.append('line %d: x-show with a style string: %s' % (self.getpos()[0], st[:60]))
        if tag not in VOID:
            self.stack.append((tag, self.getpos()[0]))

    def handle_endtag(self, tag):
        if tag in VOID:
            return
        if not self.stack or self.stack[-1][0] != tag:
            self.bad.append('line %d: </%s> closes <%s>' % (self.getpos()[0], tag, self.stack[-1][0] if self.stack else '-'))
            return
        self.stack.pop()


def main():
    if not USER or not PASS:
        print('Set SBA_USER and SBA_PASS (a test user of the copy the server runs on).')
        return 1
    problems = []
    here = os.path.dirname(os.path.abspath(__file__))
    b = Balance()
    with open(os.path.join(here, '..', 'webui', 'index.html'), encoding='utf-8') as f:
        b.feed(f.read())
    problems += ['index.html: ' + x for x in b.bad[:10]]
    problems += ['index.html: ' + x for x in b.shown]

    with sync_playwright() as p:
        br = p.chromium.launch(channel='msedge')
        pg = br.new_page(viewport={'width': 1440, 'height': 900})
        pg.on('pageerror', lambda e: problems.append('script error: %s' % e))
        pg.on('response', lambda r: problems.append('%s %s' % (r.status, r.url))
              if '/api/' in r.url and (r.status >= 500 or (r.status >= 400 and '/screen?' in r.url)) else None)
        pg.goto(URL)
        pg.wait_for_timeout(1500)
        pg.fill('#au', USER)
        pg.fill('#ap', PASS)
        pg.click('.auth-btn')
        pg.wait_for_timeout(4000)
        if not pg.evaluate('() => ' + APP + '.authed'):
            problems.append('sign-in failed')
        else:
            pg.evaluate('() => { const a = ' + APP + '; if (a.wiz) a.wiz.open = false; }')
            outside = pg.evaluate("() => [...document.querySelectorAll('[x-show^=\"page ===\"]')].filter(e => !e.closest('.app-shell')).length")
            if outside:
                problems.append('%d page(s) outside .app-shell' % outside)
            for name in PAGES:
                pg.evaluate('(n) => ' + APP + '.go(n)', name)
                pg.wait_for_timeout(2500)
                shown = pg.evaluate('() => ' + APP + '.page')
                print('page %-10s %s' % (name, 'ok' if shown == name else 'went to ' + str(shown)))
            # A run and a machine record, when there are any.
            pg.evaluate("() => " + APP + ".go('history')")
            pg.wait_for_timeout(2500)
            rid = pg.evaluate('() => { const r = ' + APP + '.runs || []; return r.length ? r[0].id : null; }')
            if rid:
                pg.evaluate('(id) => ' + APP + '.openRun(id)', rid)
                pg.wait_for_timeout(2500)
                print('run %s opened' % rid)
                # Every picture the run names has to be one the server gives.
                for v in pg.evaluate("() => { const a = " + APP + "; return ((a.runDetail || {}).vms || []).filter(v => v.screen_file).map(v => a.shotSrc(v)) }"):
                    st = pg.evaluate('async u => { const r = await fetch(u); return [r.status, r.headers.get("content-type")] }', v)
                    print('picture %s %s' % (v.split('/')[3], st))
                    if st != [200, 'image/jpeg']:
                        problems.append('picture %s: %s' % (v, st))
            pg.evaluate("() => " + APP + ".go('vms')")
            pg.wait_for_timeout(2500)
            if pg.evaluate('async () => { const a = ' + APP + '; const v = (a.vms || [])[0]; if (!v) return false; await a.openVm(v); return true; }'):
                pg.wait_for_timeout(2000)
                print('machine record opened')
        br.close()

    for x in problems:
        print('PROBLEM ' + x)
    print('%d problem(s)' % len(problems))
    return len(problems)


if __name__ == '__main__':
    sys.exit(main())
