/* ---------------------------------------------------------------------------
   SureBackupAutomation UI logic (Alpine.js)

   One state object for the whole app, the same shape the sibling stallwatch
   project uses. No build step, no bundler, no framework beyond Alpine.

   Every fetch goes through api(), which centralises error handling so a failed
   request surfaces as a toast and a server-side log line rather than a silent
   dead page.
--------------------------------------------------------------------------- */

// What's new: the console's areas a release note is sorted into, tried in
// order. Outside sba() on purpose -- Alpine wraps state in proxies, and a
// RegExp behind a proxy throws on test().
const WN_AREAS = [
  { key: 'console', name: 'Console', re: /\b(corner docks?|tabs follow|sidebar|sign[- ]?out|account menu|theme|accent colou?r)/i,
    icon: '<rect x="3" y="4" width="18" height="16"/><path d="M3 9h18M8 9v11"/>' },
  { key: 'dashboard', name: 'Dashboard', re: /\bdashboard/i,
    icon: '<rect x="3" y="3" width="7" height="9"/><rect x="14" y="3" width="7" height="5"/><rect x="14" y="12" width="7" height="9"/><rect x="3" y="16" width="7" height="5"/>' },
  { key: 'setup', name: 'Setup & system', re: /\b(setup|install\w*|upgrade|schema \d+|licen[cs]e|backup server|database|elevat\w*|uac)\b/i,
    icon: '<path d="M14.5 6.5a4 4 0 0 0-5.3 5.3L3 18l3 3 6.2-6.2a4 4 0 0 0 5.3-5.3l-2.6 2.6-2.4-.6-.6-2.4z"/>' },
  { key: 'machines', name: 'Machines', re: /\b(machine list|machine's (record|tests|own|name)|machines page|virtual machines|tests (window|cell|column)|folders? view|tags? view|folder|tag row|exclud)/i,
    icon: '<rect x="3" y="4" width="18" height="12"/><path d="M8 20h8M12 16v4"/>' },
  { key: 'labs', name: 'Virtual labs', re: /\b(virtual labs?|labs?\b|sandbox|proxy appliance|vpower|masquerade)/i,
    icon: '<path d="M9 3h6M10 3v6L4.5 19a1.5 1.5 0 0 0 1.3 2h12.4a1.5 1.5 0 0 0 1.3-2L14 9V3"/><path d="M7.5 14h9"/>' },
  { key: 'runs', name: 'Runs', re: /\b(run dock|run's|run now|verify now|runs?\b|schedule|cycle|night)/i,
    icon: '<circle cx="12" cy="12" r="9"/><path d="M10 8.5l5.5 3.5-5.5 3.5z"/>' },
  { key: 'inventory', name: 'Inventory', re: /\b(inventory|refresh|discover)/i,
    icon: '<path d="M4 7l8-4 8 4-8 4z"/><path d="M4 12l8 4 8-4M4 17l8 4 8-4"/>' },
  { key: 'reports', name: 'History & reports', re: /\b(history|report|pdf|pptx|digest|e-?mail)/i,
    icon: '<path d="M6 3h9l4 4v14H6z"/><path d="M9 12h7M9 16h7M9 8h3"/>' },
  { key: 'settings', name: 'Settings', re: /\bsettings?\b/i,
    icon: '<circle cx="12" cy="12" r="3"/><path d="M12 2v3M12 19v3M2 12h3M19 12h3M4.9 4.9l2.1 2.1M17 17l2.1 2.1M4.9 19.1L7 17M17 7l2.1-2.1"/>' },
];
const WN_PARSED = new WeakMap();
// The order the areas are shown in, the way the sidebar reads.
const WN_ORDER = ['dashboard', 'machines', 'labs', 'runs', 'inventory', 'reports', 'settings', 'setup', 'console'];

function sba() {
  // Kept OUTSIDE the reactive object on purpose. Anything written into the
  // object below is wrapped by Alpine, and a memo written from inside a
  // render effect would itself trigger the render it was meant to save.
  //
  // vmMemo holds the one computed view of the VM table (see vmView). vmCache
  // holds the last answer per scope and search, so switching tabs or pressing
  // F5 paints the previous list at once while the fresh one is fetched.
  // vmReq numbers the requests so a slow answer for a tab the operator has
  // already left can never overwrite the one they moved to.
  let vmOptMemo = { vms: null, f: {} };
let vmMemo = { vms: null, key: null, sortKey: null, sorted: null, out: null };
  // The folder tree of the rows vmRows() returned last (see vmTreeOf).
  let vmTreeMemo = { rows: null, multi: null, lay: null, out: null };
  // placement.testVCenter as SAVED, parsed once per save (see savedTestVcMap).
  let tvcMemo = { base: null, map: {} };
  let tfMemo = { base: null, map: {} };
  let grMemo = { base: null, rules: {}, tags: {} };
  const vmCache = new Map();
  let vmReq = 0;
  let vmShownScope = null;
  // The saved Test Profile parsed once per save, for the Tests cell of every row.
  let vmtProf = { src: null, val: {} };
  // One collator for every table. localeCompare with an options object
  // builds a new ICU collator on every call, and a sort makes thousands of
  // calls: measured 2026-09-28, that was most of the cost of sorting 500 rows.
  const collator = new Intl.Collator(undefined, { numeric: true, sensitivity: 'base' });

  return {
    // ---- shell state ----
    page: 'dashboard',
    // Light is the default now. The stored value still wins, so anyone who
    // chose dark before keeps it.
    theme: localStorage.getItem('sba.theme') || 'light',
    // The accent colour. The account's choice once signed in (me.Theme); until
    // then the last one this browser showed, so the sign-in page does not
    // flash another color before switching. Petrol is the default (24/11/2026).
    accent: (() => { try { return localStorage.getItem('sba.accent') || 'petrol'; } catch (_) { return 'petrol'; } })(),
    themes: [
      // c: in the light theme, d: in the dark one (the same as tokens.css).
      { k: 'ink',    label: 'Ink',    c: '#111111', d: '#F2F3F5' },
      { k: 'petrol', label: 'Petrol', c: '#067190', d: '#52C0E9' },
      { k: 'cobalt', label: 'Cobalt', c: '#093EDA', d: '#719EFE' },
      { k: 'iris',   label: 'Iris',   c: '#7432D1', d: '#B397F9' },
      { k: 'plum',   label: 'Plum',   c: '#98116F', d: '#ED8CC5' },
      { k: 'veeam',  label: 'Veeam',  c: '#00B336', d: '#00B336', t: '#03210C' }
    ],
    ready: false,          // auth state resolved; nothing renders before this
    busy: false,

    // ---- session ----
    authed: false,
    bootstrap: false,      // no account exists yet -> show "create the first"
    me: null,
    policy: null,
    authVersion: '',   // shown on the sign-in poster, from /api/auth/state
    authError: '',
    loginForm: { username: '', password: '', confirm: '', displayName: '' },

    // ---- users (admin only) ----
    users: [],
    // The three user dialogs. See openUserAdd / openPwReset / askUser*.
    userDlg: { open: false, mode: 'add', user: null, isSelf: false, username: '', displayName: '', role: 'readonly',
               enabled: true, pw: '', pw2: '', show: false, generated: false, mustChange: true, busy: false, error: '' },
    pwDlg: { open: false, mode: 'reset', user: null, current: '', showCur: false, pw: '', pw2: '', show: false,
             generated: false, busy: false, error: '', done: false },
    confirmDlg: { open: false, title: '', body: '', confirmText: 'Confirm', danger: false, busy: false, run: null, input: null, resolve: null },
    userMenu: false,
    // Which user row has its action menu open, by id. One at a time.
    rowMenu: null,
    // Machines ticked on the inventory page, by id, for "Verify now".
    vmPick: {},
    // What "Run now" opens: the plan the run would carry out, and the two
    // questions worth asking before real machines boot.
    runAsk: { open: false, busy: false, alreadyRan: null },
    // What the inventory list is narrowed by. The scope tabs choose WHICH
    // population; these choose WITHIN it.
    vmFilter: { result: '', verified: '', job: '', vc: '', dc: '', cluster: '', host: '', folder: '', tag: '', tvc: '', repo: '', role: '', freq: '', depth: '' },
    vmLimit: 2000,
    // Wall clock for the next-run countdown. Only advanced while the dashboard
    // is on screen, so nothing else in the console re-renders once a second.
    tick: 0,
    _dueSince: 0,

    // ---- inventory refresh progress ----
    // `mini` shrinks the modal to the same corner dock the live run uses: a
    // refresh takes about ninety seconds and there is no reason to hold the
    // console hostage for all of it.
    refresh: { open: false, mini: false, steps: [], done: false, error: '', elapsed: 0, summary: null, cid: '' },
    _refreshTimer: null,

    // ---- live run dock ----
    // A run is a detached process that can take hours, so this is a dock, not
    // a modal: minimised it keeps ticking in the corner and the rest of the
    // console stays usable.
    live: { open: false, mini: false, run: null, vms: [], spawn: null, alive: false, onDemand: false,
            logTail: '', steps: {}, startSteps: [], spawnedUtc: null, stageOpen: {}, showLog: false },
    // Which machines' timelines are open in the dock, by run_vm id.
    liveOpen: {},
    _liveTimer: null,
    toast: { text: '', kind: 'ok' },
    _toastTimer: null,

    // ---- data ----
    summary: null,
    health: null,
    // The first-run checklist. Null until it has been asked for, so the panel
    // cannot flash on screen and disappear again on a console that is already
    // configured -- which is every console after the first day.
    setup: null,
    setupBusy: '',
    // The first-run connection wizard. Opens once, on the first sign-in of a
    // console that has no VBR or vCenter yet, and never again unless it is
    // asked for: dismissing it is remembered server-side, because a dialog
    // that reappears at every sign-in stops being help and becomes an
    // obstacle. The dashboard checklist is what remains as the reminder.
    wiz: {
      open: false, step: 1, busy: false, error: '',
      vbrUser: '', vbrPw: '', vbrResult: null,
      vcs: [], vcOut: [], vcResults: null, discovered: false,
      manualOpen: false, manual: { host: '', username: '', password: '' }
    },
    // The first-time schedule guide (17/11/2026): four short steps -- when,
    // how often every machine is verified, how many per run, and a summary --
    // for someone setting the nightly run up for the first time. Opens by
    // itself once, on Settings > Schedule & rotation while there is no task;
    // "Not now" or finishing is remembered in this browser.
    sw: { open: false, step: 1, busy: false, error: '', time: '22:00', stop: 240, mode: 'calendarMonth', days: 30, quota: 1, quotaTouched: false, acct: 'system', user: '', pass: '' },
    // One list, not three. Configuration findings, third-party job conflicts
    // and machines whose latest verdict was a failure are all the same
    // question -- what wants my attention - and they now live on the Alerts
    // page behind the bell rather than as cards competing with coverage.
    alerts: [],
    alertsShowSuppressed: false,
    alertsBusy: false,
    // The next run, in the two lines a dashboard should carry: when, and how
    // much. Not the full placement preview the old card showed -- that lives
    // in the dry run, where somebody has actually asked for the detail.
    nextRun: null,
    planQuota: 0,
    rotation: null,
    quotaDraft: 1,
    quotaPreview: null,
    labs: [],
    labsKnown: false,       // the lab list has been read at least once
    noLabText: 'No usable virtual lab. Create an advanced single-host lab in the Veeam console, then refresh the inventory.',
    labOpen: {},           // Virtual Labs: which benches show their Limits
    labExpanded: {},       // ... which benches are unfolded in the list view
    // Virtual Labs as cards (every bench open) or as a list (one line each,
    // a click opens one). The operator's choice, kept in this browser; until
    // one is made, the list (30/10/2026; it used to be cards up to four labs).
    labView: (() => { try { const v = localStorage.getItem('sba.labView'); return v === 'list' || v === 'cards' ? v : ''; } catch (_) { return ''; } })(),
    labHist: { open: false, lab: null, days: 30, loading: false, error: '', data: null, calc: null, want: '', tip: null, tab: 'overview', mf: 'all', sf: 'all', win: null, shown: 25, errOpen: {} },
    // Frozen rows in a frozen array (see prepVms): Alpine does not proxy a
    // frozen object, so reading a row is a plain property read rather than a
    // tracked one. A row is never edited in place -- replaceVm swaps it.
    vms: [],
    vmScope: 'eligible',
    vmSearch: '',
    vmMultiVc: false,
    vmJobList: [],
    vmVcList: [],
    // A request for the list is in flight. With a cached list on screen this
    // shows as "updating" beside the count; with nothing on screen, as a
    // loading line instead of "no machines", which would be untrue.
    vmLoading: false,
    // How many rows are in the DOM. The count, the tabs, select-all and the
    // export all read the whole filtered list; only the drawing is windowed,
    // and it grows as the operator scrolls.
    // The machine list in pages (30/10/2026). It used to grow by 60 rows as
    // it was scrolled: with hundreds of machines there was no end to it, no
    // way back to a row, and "Show all" drew the lot. The page size is the
    // operator's, kept in this browser.
    vmPg: 1,
    // List or Folders (06/11/2026): the machines flat, or in their vCenter
    // VM folders as a tree. Always opens as the List (user, 06/11/2026);
    // Folders is a click away and lasts until the page is reloaded.
    vmLayout: 'list',
    // Folders the operator opened (true) or closed (false); a folder not in
    // here follows vmFolderIsOpen's default.
    vmFolderOpen: {},
    vmPgSize: (() => { try { const n = +localStorage.getItem('sba.vmPageSize'); return [25, 50, 100, 500].includes(n) ? n : 25; } catch (_) { return 25; } })(),
    // The "Verify now" confirmation and the plan it shows.
    verifyAsk: { open: false, loading: false, busy: false, error: '', plan: null, ids: [] },
    // "Create a sandbox", and the sandboxes themselves (Sba.Sandbox).
    // The licence's word on the malware and YARA scans (/api/license).
    scanLic: null,
    // "What's new in this build" (/api/whatsnew), on System & Diagnostics.
    whatsNew: { open: false, data: null, loading: false },
    sbAsk: { open: false, loading: false, busy: false, error: '', opts: null, labId: null, ids: [] },
    sandboxes: { Active: [], Recent: [], loaded: false },
    sbStepsOpen: {},
    // Run dock: the machine in the lab now, its steps folded away (by run_vm id).
    liveNowFolded: {},
    // The steps of the machines in the labs now (20/11/2026): one open at a
    // time, under a head that names the machine. With one machine they start
    // open; with several, folded, each still showing its step and clock.
    liveNowList() { return (this.live.vms || []).filter(x => this.liveIsCurrent(x) && this.liveHasSteps(x)); },
    liveNowIsFolded(v) {
      const k = String(v.id);
      if (k in this.liveNowFolded) return !!this.liveNowFolded[k];
      return this.liveNowList().length > 1;
    },
    liveNowToggle(v) {
      const open = this.liveNowIsFolded(v), next = {};
      for (const x of this.liveNowList()) next[String(x.id)] = true;
      next[String(v.id)] = !open;
      this.liveNowFolded = next;
    },
    // Sandboxes followed in the corner dock, like a run: [{ id, mini, sb }].
    // Opened by Create and Stop, and for one started from another browser;
    // stays after the sandbox is ready or gone until it is closed.
    sbDocks: [],
    sbDockSeen: {},
    // The inventory's own clock: when the stored inventory was last made
    // current, when the console will next do it on its own, and whether a
    // refresh is running now (and who started it).
    inv: { state: 'idle', trigger: null, lastRefreshUtc: null, nextAutoUtc: null, intervalMinutes: 60, autoOwner: 'task' },
    invIntervalDraft: 60,
    runs: [],

    // ---- history table: filtering and sorting, both client-side ----
    // /api/runs returns every run and the estate produces one row per run, so
    // the whole table is small enough to filter in the browser. A round trip
    // per keystroke would be slower and would queue behind whatever else the
    // single-request listener is doing.
    // Filters, sort and page all go to the server (Get-SbaRunPage): the
    // table used to hold the newest 200 runs and filter those, so anything
    // older was simply not there.
    hist: { q: '', outcome: '', trigger: '', status: '', from: '', to: '',
            sort: '_started', dir: 'desc', page: 1, size: 50 },
    histCounts: {},   // runs per outcome button, under the other filters
    histPeriod: '',   // the period button that is on ('' all, 7, 30, month, custom)
    histTotal: 0,     // runs matching the filters
    histAll: 0,       // runs recorded at all
    histLoading: false,
    // Runs and the calendar are two projections of the same data, so they are
    // two tabs on one page rather than two entries in the sidebar. 'runs' is
    // the default because it is the one that answers a question on its own.
    historyView: 'runs',
    // The Runs tab remembers whether it was a list or a month.
    runsView: (() => { try { return localStorage.getItem('sba.runsView') === 'calendar' ? 'calendar' : 'runs'; } catch (_) { return 'runs'; } })(),
    // History > Sandboxes (20/11/2026): every sandbox on record, filtered and
    // sorted here (they are few), and the one opened in the drawer.
    sbHist: { rows: [], loaded: false, loading: false },
    sbh: { q: '', outcome: '', period: '', from: '', to: '', sort: 'CreatedUtc', dir: 'desc' },
    sbDetail: { open: false, loading: false, s: null, error: '' },

    runDetail: null,
    vmDetail: null,
    vmLog: null,
    vmLogName: '',
    vmLogVm: null,
    // Veeam's own wording under each of its steps, for support.
    vmLogRaw: false,
    // The SureBackup job's own log for the machine shown, read when
    // "Show Veeam log" is pressed (20/11/2026).
    vmVlog: null,
    settings: {},
    idleWarn: 0,       // seconds left before the idle sign-out; 0 while the warning is hidden
    _idleLast: Date.now(),
    config: { vbr: {}, vcenters: [], run: {}, logging: {}, server: {}, secrets: {} },
    smtp: { To: [], Cc: [] },
    schedule: null,

    // ---- form drafts. Kept separate from `config` so a password is never
    // round-tripped back to the server as part of a settings save.
    vbrPassword: '',
    smtpPassword: '',
    runTimeDraft: '22:00',
    runAsDraft: 'SYSTEM',
    runAsPassword: '',
    connResult: {},
    // Connections page (05/10/2026 "status list"): the edit dialog, and the
    // quiet test of every connection when the page is opened.
    cxDlg: { open: false, kind: 'vbr', isNew: false, origHost: '', host: '', username: '', port: '9419', pw: '', stored: false, busy: false, error: '' },
    cxChecking: false,
    _cxCheckedAt: 0,
    // vCenter results are keyed by host: with several configured, one shared
    // slot would show the last test and hide the rest.
    vcResults: {},

    // ---- system ----
    maint: null,
    bundling: false,
    lastBundle: '',
    bundleOpts: { includeDatabase: true, includeRunLogs: true, runHealthChecks: true },
    backupKeepDraft: 7, backupTimeDraft: '02:00', backupBusy: false,
    cleanupResult: null,

    calMonth: (d => d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0'))(new Date()),
    calRuns: [],

    // The tabs say WHICH population; the filter bar says which machines
    // within it. "Never verified" and "Failed" used to be tabs as well, which
    // meant the same question had two homes and the answers could disagree --
    // the Failed tab ignored the filter bar entirely. Both are now values of
    // the Result filter, on any population you like.
    vmScopes: [
      { k: 'eligible',       label: 'In rotation' },
      { k: 'all',            label: 'All' },
      { k: 'excluded',       label: 'Don\'t verify' },
      { k: 'unprotected',    label: 'Unprotected' },
      { k: 'infrastructure', label: 'Infrastructure' },
      { k: 'stale',          label: 'Stale' }
    ],
    // Don't verify (23/11/2026, was Paused): every machine set so, also the
    // ones gone from vCenter or with no restore point; the hover says how
    // many of them a run could otherwise verify (Settings counts only those).
    vmScopeTip(k) {
      const i = this.summary && this.summary.inventory; if (k !== 'excluded' || !i) return null;
      const all = i.ExcludedAny !== undefined ? i.ExcludedAny : i.Excluded, n = i.Excluded || 0;
      if (!all) return 'Machines set to Don\'t verify: no run picks them';
      return all === n ? 'Set to Don\'t verify: no run picks them'
                       : 'Set to Don\'t verify: ' + n + ' of them could otherwise be verified; the others are gone from vCenter or have no restore point';
    },
    // How many machines each scope tab holds, from the inventory summary.
    vmScopeCount(k) {
      const i = this.summary && this.summary.inventory; if (!i) return null;
      const n = ({ eligible: i.Eligible, all: i.Total, excluded: i.ExcludedAny !== undefined ? i.ExcludedAny : i.Excluded,
                   unprotected: i.Unprotected, infrastructure: i.Infrastructure, stale: i.Stale })[k];
      return n === undefined || n === null ? null : n;
    },

    // Veeam's VBRSureBackupRole values.
    roles: [
      'DNSServer', 'GlobalCatalog', 'MailServer', 'SQLServer', 'WebServer',
      'DomainControllerAuthoritative', 'DomainControllerNonAuthoritative', 'VBO'
    ],

    // The values above are Veeam's API identifiers and have to be sent back
    // verbatim, but 'DomainControllerNonAuthoritative' is an enum member, not
    // a thing to put in a dropdown. The Veeam console spells them out too.
    roleLabels: {
      DNSServer:                        'DNS server',
      GlobalCatalog:                    'Global catalog',
      MailServer:                       'Mail server',
      SQLServer:                        'Microsoft SQL Server',
      WebServer:                        'Web server',
      DomainControllerAuthoritative:    'Domain controller (authoritative)',
      DomainControllerNonAuthoritative: 'Domain controller (non-authoritative)',
      VBO:                              'Veeam Backup for Microsoft 365'
    },

    // ------------------------------------------------------------------
    async init() {
      this.applyFavicon();
      // Forward uncaught browser errors to the server log so a UI crash in a
      // customer environment still reaches the diagnostic bundle. Without
      // this, an air-gapped site cannot share a browser console at all.
      window.addEventListener('error', (e) =>
        this.sendClientError(e.error || e.message, { source: e.filename, line: e.lineno, column: e.colno }));
      window.addEventListener('unhandledrejection', (e) =>
        this.sendClientError(e.reason, { kind: 'unhandledrejection' }));

      this.historyView = this.runsView;
      const hash = location.hash.replace('#', '');
      if (hash) {
        const r = this.route(hash); this.page = r.page; this._hash = hash;
        if (r.page === 'system') this.sysSec = r.sec || 'health';
        else if (r.page === 'history') { if (r.sec === 'calendar' || r.sec === 'sandboxes') this.historyView = r.sec; }
        else this.setSec = r.sec || this.setSec;
      }

      // The list this tab showed before F5, ready to paint the moment the
      // session is confirmed.
      this.restoreVmSession();

      // A new filter or sort starts drawing from the top again; keeping a
      // window of 900 rows open for a filter that matches 12 is pointless,
      // and one opened for 12 must not cap a list that now has 500.
      this.$watch('vmFilter', () => { this.vmPg = 1; });
      // A vCenter, datacenter or cluster chosen drops a narrower choice that
      // is not in it, so the list never goes empty for a stale pick.
      for (const k of ['vc', 'dc', 'cluster']) this.$watch('vmFilter.' + k, () => this.vmPrunePlace());
      // History: one request per change, a search box typed into is asked
      // once it settles, and any change other than the page goes back to 1.
      let histKey = '', histTimer = null;
      this.$watch('hist', () => {
        const h = this.hist;
        const key = [h.q, h.outcome, h.trigger, h.status, h.from, h.to, h.sort, h.dir, h.size].join('|');
        if (key !== histKey) { histKey = key; if (h.page !== 1) { h.page = 1; return; } }
        clearTimeout(histTimer);
        histTimer = setTimeout(() => { if (this.page === 'history' && this.historyView === 'runs') this.loadRuns(); }, 250);
      });
      this.$watch('tbl.vms', () => { this.vmPg = 1; });
      // The first-time schedule guide offers itself when the Schedule tab is
      // in front and there is no task yet.
      this.$watch('setSec', () => this.maybeOpenSchedWizard());
      this.$watch('page', () => this.maybeOpenSchedWizard());
      this.$watch('schedule', () => this.maybeOpenSchedWizard());

      // Without this, changing the hash -- a bookmark, the back button, a
      // pasted deep link -- moves the address bar and nothing else.
      // Closing or reloading the tab with Settings changes not saved.
      window.addEventListener('beforeunload', (e) => {
        if (this.page === 'settings' && this.pendingTabs().length) { e.preventDefault(); e.returnValue = ''; }
      });
      window.addEventListener('hashchange', () => {
        const h = location.hash.replace('#', '');
        if (h && h !== this._hash) this.go(h);
      });

      this.idleStart();

      // Every other endpoint answers 401 without a session, so the auth state
      // has to resolve before anything else is attempted.
      await this.loadAuth();
      this.ready = true;
      if (!this.authed) return;
      if (this.me && this.me.MustChange) { this.openPwForced(); return; }
      await this.loadApp();

      // Poll while a run is in progress so the UI tracks it live. The run is a
      // separate process, so the database is the only channel.
      setInterval(() => {
        if (!this.authed) return;
        if (this.summary && (this.summary.activeRunId || this.summary.runStarting)) this.loadSummary(true);
        // A run started elsewhere -- another browser, the Scheduled Task, a
        // Run now on another page -- is picked up within one tick: every
        // Run now button then says Starting / Running instead of offering a
        // second run. /api/run/active is the cheap question to ask.
        else if (this.authed && !this._liveTimer) {
          this.api('/api/run/active', { quiet: true }).then(d => {
            if (d && (d.processAlive || (d.run && d.run.status === 'running'))) { this.watchRunQuietly(); this.loadSummary(true); }
          }).catch(() => {});
        }
        // The lab floor shows what each chamber holds; keep it moving.
        if (this.page === 'labs' && this.runIsLive()) this.loadLabs(true);
        // Sandboxes: the list on the labs page, and the count in the menu.
        if (this.page === 'labs' || (this.sandboxes.Active || []).length) {
          if (!this.sbBusy()) this.loadSandboxes();
        }
      }, 15000);

      // A sandbox being built or stopped moves every few seconds.
      setInterval(() => { if (this.authed && this.sbBusy()) this.loadSandboxes(); }, 5000);

      // One second, because the countdown shows seconds. Guarded on the page
      // so the rest of the console is not re-evaluated by a clock nobody is
      // looking at.
      setInterval(() => {
        // The run dock is on every page and its elapsed time reads this
        // clock too; guarded on the dashboard alone it froze everywhere else.
        const dockLive = this.live && this.live.run && this.live.run.status === 'running';
        // A timeline with a running step shows its clock: the run page's
        // machine, and a sandbox on the labs page.
        const tlLive = (this.vmLog && this.vmLog.some(x => x.State === 'running')) ||
                       (this.page === 'labs' && (this.sandboxes.Active || []).length > 0) ||
                       this.sbDocks.some(d => d.sb && this.sbDockLive(d.sb));
        if (this.page !== 'dashboard' && !dockLive && !tlLive) return;
        this.tick = Date.now();
        if (this.page !== 'dashboard') return;

        // The moment it reaches zero the task is firing, and Windows rewrites
        // NextRunTime as it does. Ask the server once, a few seconds later,
        // rather than leaving "due now" on screen until the next manual
        // refresh.
        const ms = this.nextRunIn();
        if (ms !== null && ms <= 0) {
          if (!this._dueSince) this._dueSince = Date.now();
          if (Date.now() - this._dueSince > 20000) { this._dueSince = 0; this.loadSummary(true); }
        } else {
          this._dueSince = 0;
        }
      }, 1000);
    },

    // ---- helpers -----------------------------------------------------
    // opts.quiet suppresses the error toast. For anything on a timer: a
    // background poll that fails because the server was restarted, or the
    // laptop slept, must not paint a red toast every few seconds for as long
    // as it stays down. The caller still gets the rejection.
    async api(path, opts) {
      try {
        const r = await fetch(path, Object.assign({ headers: { 'Content-Type': 'application/json' } }, opts || {}));
        if (!r.ok) {
          let msg = r.status + ' ' + r.statusText;
          let payload = null;
          try { payload = await r.json(); } catch (_) {}
          if (payload && payload.error) msg = payload.error;
          // The session expired, or an administrator disabled the account, or
          // a password change revoked it. Drop straight to the sign-in screen
          // rather than letting every panel fill with the same red toast.
          // A temporary password: the server refuses everything else until it
          // is changed, and says so. Answered with the dialog, not a toast.
          if (r.status === 403 && payload && payload.mustChange) {
            this.openPwForced();
            const e403 = new Error(msg); e403.silent = true; throw e403;
          }
          if (r.status === 401) {
            this.authed = false;
            this.me = null;
            this.authError = 'Your session has ended. Sign in again.';
            const e401 = new Error(msg); e401.silent = true; throw e401;
          }
          throw new Error(msg);
        }
        if (r.status === 204) return null;
        const ct = r.headers.get('content-type') || '';
        return ct.includes('json') ? await r.json() : await r.text();
      } catch (e) {
        if (!e.silent && !(opts && opts.quiet)) this.notify(e.message || String(e), 'crit');
        throw e;
      }
    },

    notify(text, kind) {
      // saveAll says once what it saved; the savers it calls stay quiet.
      if (this._muteOk && (!kind || kind === 'ok')) return;
      this.toast = { text: text, kind: kind || 'ok' };
      if (this._toastTimer) clearTimeout(this._toastTimer);
      this._toastTimer = setTimeout(() => { this.toast = { text: '', kind: 'ok' }; }, 6000);
    },

    _clientErrorSeen: {},
    sendClientError(err, context) {
      const msg = err && err.message ? err.message : String(err || 'unknown');
      const stack = (err && err.stack) ? String(err.stack).slice(0, 4000) : '';
      // Dedupe for a minute: a render loop would otherwise flood the log with
      // the same line and bury everything useful.
      const key = (msg + '|' + (stack.split('\n')[0] || '')).slice(0, 200);
      const now = Date.now();
      if (this._clientErrorSeen[key] && (now - this._clientErrorSeen[key]) < 60000) return;
      this._clientErrorSeen[key] = now;
      fetch('/api/maintenance/log', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          level: 'ERROR', message: msg,
          context: Object.assign({ url: location.pathname + location.hash, page: this.page,
                                   userAgent: navigator.userAgent, stack: stack }, context || {})
        }),
        keepalive: true
      }).catch(() => {});
    },

    // An address as a page and, on Settings, a section. The pages whose
    // settings moved to Settings (27/10/2026) still answer to their old names,
    // from bookmarks and from links elsewhere in the console.
    route(h) {
      const moved = { schedule: 'schedule', tests: 'tests', notify: 'notify', connections: 'connections' };
      if (moved[h]) return { page: 'settings', sec: moved[h] };
      // The two lab tabs became one (27/10/2026).
      if (h === 'settings/labsel' || h === 'settings/capacity') return { page: 'settings', sec: 'labs' };
      if (h.startsWith('settings/')) return { page: 'settings', sec: h.slice(9) };
      // The calendar used to be a page of its own; it is a view of History.
      if (h === 'calendar' || h === 'history/calendar') return { page: 'history', sec: 'calendar' };
      if (h === 'history/sandboxes') return { page: 'history', sec: 'sandboxes' };
      // The audit log is a tab of System & Diagnostics (30/10/2026).
      if (h === 'audit' || h === 'system/audit') return { page: 'system', sec: 'audit' };
      if (h.startsWith('system/')) return { page: 'system', sec: 'health' };
      return { page: h, sec: null };
    },

    go(p) {
      // Leaving Settings with changes not saved: asked first, never lost
      // quietly and never saved behind the operator's back.
      if (this.page === 'settings' && this.route(p).page !== 'settings' && this.pendingTabs().length && !this._leaveOk) {
        history.replaceState(null, '', '#' + this._hash);
        this.ask({ title: 'Leave without saving?', body: 'Changes in ' + this.pendingTabs().map(t => t.title).join(', ') + ' are not saved yet. Leaving discards them.',
                   confirmText: 'Discard and leave', danger: true }).then(r => {
          if (!r) return;
          this.discardAll(); this._leaveOk = true;
          try { this.go(p); } finally { this._leaveOk = false; }
        });
        return;
      }
      // The calendar used to be its own page. Old bookmarks and the back
      // button still send '#calendar', so it lands where the calendar now
      // lives instead of on a blank screen.
      if (p === 'calendar') { this.historyView = 'calendar'; p = 'history'; }
      const r = this.route(p);
      p = r.page;
      if (p === 'history' && r.sec) this.historyView = r.sec;
      if (this.adminPages.includes(p) && !this.canEdit) p = 'dashboard';
      const fresh = this.page !== p;
      this.page = p;
      this._hash = (p === 'settings' && r.sec) ? 'settings/' + r.sec : p;
      location.hash = this._hash;
      if (p === 'settings') {
        if (r.sec && this.setTabs.some(t => t.id === r.sec)) this.setSec = r.sec;
        this._hash = 'settings/' + this.setSec;
        history.replaceState(null, '', '#' + this._hash);
        if (fresh || r.sec) window.scrollTo(0, 0);
      }
      if (p === 'system') {
        // The audit log is for administrators only; anyone else gets the board.
        this.sysSec = (r.sec === 'audit' && this.canEdit) ? 'audit' : (r.sec || (fresh ? 'health' : this.sysSec));
        if (this.sysSec === 'audit' && !this.canEdit) this.sysSec = 'health';
        this._hash = this.sysSec === 'audit' ? 'system/audit' : 'system';
        history.replaceState(null, '', '#' + this._hash);
      }
      this.loadPageData(p);
    },

    // What each page fetches for itself. Called by go() and, once, for the
    // page the console was opened on: a page reached by F5 or a bookmark
    // never went through go(), so its data was never asked for -- the
    // System page's Environment card, the Alerts list and the History table
    // all sat empty until the operator clicked away and back.
    loadPageData(p) {
      if (p === 'users') this.loadUsers();
      if (p === 'labs') { this.loadLabs(); this.loadSandboxes(); }
      if (p === 'tests' || p === 'settings') { this.loadOverrideList(); this.loadScanLicense(); this.loadVbrCreds(); }
      if (p === 'connections' || p === 'settings') this.cxCheck(false);
      if (p === 'dashboard' && this.ready) this.refreshPlanning();
      // Every visit, not only the first: the cached list paints at once and
      // the fresh one replaces it, so returning to the page is instant and
      // still current.
      if (p === 'vms') { this.loadVms(); this.loadLabs(true).catch(() => {}); }
      if (p === 'history') { this.showHistoryView(this.historyView); this.loadReportAuto(); }
      if (p === 'notify' || p === 'settings') this.loadSmtp();
      if (p === 'schedule' || p === 'settings') this.loadSchedule();
      if (p === 'system' || p === 'settings') this.loadMaint();
      if (p === 'alerts') this.loadAlerts();
      if (p === 'reports') { this.loadTrends(); this.loadReportAuto(); }
      if (p === 'system' && this.sysSec === 'audit') this.loadAudit();
      if (p === 'schedule' || p === 'settings') this.loadWindows();
    },

    // The single source of truth in the UI for "may this person change
    // anything". The server enforces the same rule independently -- this only
    // decides what is worth showing.
    get canEdit() { return this.me && this.me.Role === 'admin'; },

    // What the bell counts: only things nobody has looked at yet. An alert
    // marked read stays on the page but stops nagging, which is the whole
    // point of having the two states.
    get alertsNew() { return this.alerts.filter(a => a.Status === 'new').length; },
    get alertsWorst() {
      const n = this.alerts.filter(a => a.Status === 'new');
      if (n.some(a => a.Severity === 'error')) return 'crit';
      if (n.some(a => a.Severity === 'warning')) return 'warn';
      return '';
    },


    async markAllAlertsRead() {
      for (const a of this.alerts.filter(x => x.Status === 'new')) {
        await this.setAlertState(a, 'read');
      }
    },

    applyAccent(k) {
      this.accent = this.themes.some(t => t.k === k) ? k : 'petrol';
      try { localStorage.setItem('sba.accent', this.accent); } catch (_) {}
      this.applyFavicon();
    },
    // The tab icon is the console's mark in the viewer's accent. Ink keeps the
    // static favicon.svg, which turns light on a dark tab strip by itself; the
    // other accents are mid-tone and read on either, so one colour will do.
    applyFavicon() {
      const link = document.querySelector('link[rel="icon"]');
      if (!link) return;
      const t = this.themes.find(x => x.k === this.accent);
      if (!t || t.k === 'ink') { link.href = 'favicon.svg?v=2'; return; }
      const seg = ['M19.03 7.74A17 17 0 0 1 28.97 7.74', 'M31.98 8.99A17 17 0 0 1 39.01 16.02', 'M40.26 19.03A17 17 0 0 1 40.26 28.97',
                   'M39.01 31.98A17 17 0 0 1 31.98 39.01', 'M28.97 40.26A17 17 0 0 1 19.03 40.26', 'M16.02 39.01A17 17 0 0 1 8.99 31.98'];
      const svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48"><g fill="none" stroke-width="5.2" stroke-linecap="round">' +
        seg.map(d => '<path stroke="' + t.c + '" d="' + d + '"/>').join('') +
        '<path stroke="#CFD2D8" d="M7.74 28.97A17 17 0 0 1 7.74 19.03"/><path stroke="#CFD2D8" d="M8.99 16.02A17 17 0 0 1 16.02 8.99"/></g>' +
        '<path d="M16.4 24.7L21.6 29.9L32.3 17.7" fill="none" stroke="' + t.c + '" stroke-width="4.6" stroke-linecap="round" stroke-linejoin="round"/></svg>';
      link.href = 'data:image/svg+xml,' + encodeURIComponent(svg);
    },
    async setAccent(k) {
      const before = this.accent;
      this.applyAccent(k);
      try {
        const r = await this.api('/api/auth/theme', { method: 'POST', body: JSON.stringify({ theme: k }) });
        if (r && r.user) this.me = Object.assign({}, this.me, { Theme: r.user.Theme });
      } catch (_) { this.applyAccent(before); }
    },

    toggleTheme() {
      this.theme = this.theme === 'light' ? 'dark' : 'light';
      localStorage.setItem('sba.theme', this.theme);
    },

    pageTitle() {
      return ({
        dashboard: 'Dashboard', vms: 'Virtual Machines',
        labs: 'Virtual Labs', schedule: 'Schedule & Rotation', tests: 'Test Profile',
        history: 'History', notify: 'Notifications', connections: 'Connections',
        users: 'Users', system: 'System & Diagnostics', alerts: 'Alerts', settings: 'Settings',
        reports: 'Reports', audit: 'Audit log'
      })[this.page] || '';
    },


    // ---- governance: reports, trends, audit, maintenance windows ---------
    trends: null,
    reportMonth: '',
    reportBusy: false,
    async loadTrends() {
      this.trends = await this.api('/api/trends?months=12', { quiet: true });
      if (!this.reportMonth) {
        // Always the current month. The first five days used to open the
        // previous one, which read as a wrong default to an operator on
        // 01/10/2026 ("October'dayiz"). Last month is one pick away in the
        // list, and the monthly e-mail sends it on its own.
        const d = new Date();
        this.reportMonth = d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0');
      }
    },
    trendMonth(k) { return ((this.trends && this.trends.Months) || []).find(m => m.Month === k) || null; },
    // Download: the PDF the server prints from the same report, or the deck
    // (pptx). Fetched rather than linked, so a failure is a toast and not a
    // browser error page. Anything else opens the report in its own window.
    reportDl: '',
    async openReport(kind) {
      if (kind === 'pdf' || kind === 'pptx') {
        if (this.reportDl) return;
        this.reportDl = kind;
        try {
          const r = await fetch('/api/report/compliance?month=' + encodeURIComponent(this.reportMonth) + '&format=' + kind);
          if (!r.ok) {
            let msg = r.status + ' ' + r.statusText;
            try { const j = await r.json(); if (j && j.error) msg = j.error; } catch (_) {}
            throw new Error(msg);
          }
          const blob = await r.blob();
          const href = URL.createObjectURL(blob);
          const a = document.createElement('a');
          a.href = href; a.download = 'SureBackup-verification-report-' + this.reportMonth + '.' + kind;
          document.body.appendChild(a); a.click(); a.remove();
          setTimeout(() => URL.revokeObjectURL(href), 10000);
        } catch (e) {
          this.notify('The ' + kind.toUpperCase() + ' could not be created: ' + (e.message || e), 'crit');
        } finally { this.reportDl = ''; }
        return;
      }
      const url = '/api/report/compliance?month=' + encodeURIComponent(this.reportMonth);
      const w = 980, h = Math.min(1100, screen.availHeight - 60);
      const left = Math.round((window.screenX || 0) + (window.outerWidth - w) / 2);
      const top = Math.round((window.screenY || 0) + Math.max(20, (window.outerHeight - h) / 2));
      const win = window.open(url, 'sbaReport', 'popup=yes,width=' + w + ',height=' + h + ',left=' + left + ',top=' + top + ',resizable=yes,scrollbars=yes');
      if (win) win.focus(); else this.notify('The browser blocked the report window. Allow pop-ups for this console.', 'warn');
    },
    // E-mail now opens the send dialog; only its Send button sends.
    sendDlg: { open: false, to: '', subject: '', error: '' },
    openSendReport() {
      this.sendDlg = { open: true, to: (this.reportAuto.recipients || []).join(', '), subject: this.rpSubjectFor(this.reportMonth), error: '' };
      this.$nextTick(() => this.$refs.sendTo && this.$refs.sendTo.focus());
    },
    sendList() { return Array.from(new Set(String(this.sendDlg.to || '').split(/[,;\s]+/).map(s => s.trim()).filter(Boolean))); },
    async sendReport() {
      const to = this.sendList();
      if (!to.length) { this.sendDlg.error = 'Name at least one recipient.'; return; }
      const bad = to.filter(s => !this.recipValid(s));
      if (bad.length) { this.sendDlg.error = 'Not an e-mail address: ' + bad.join(', '); return; }
      if (this.reportBusy) return;
      this.reportBusy = true; this.sendDlg.error = '';
      try {
        const r = await this.api('/api/report/compliance/send', { method: 'POST', quiet: true,
          body: JSON.stringify({ month: this.reportMonth, to: to.join(', '), subject: (this.sendDlg.subject || '').trim() }) });
        const sent = (r && r.to) || to;
        this.sendDlg.open = false;
        this.notify('Report sent to ' + sent.join(', ') + '.');
        this.loadReportAuto();
      } catch (e) { this.sendDlg.error = e.message || String(e); }
      finally { this.reportBusy = false; }
    },

    // The monthly e-mail. Switching it on asks who gets it; it is never on
    // with nobody to send to.
    reportAuto: { enabled: false, recipients: [], own: false },
    recipDlg: { open: false, list: [], draft: '', subject: '', day: 1, time: '08:00', error: '', busy: false },
    mseH: 900,
    mseScale: 0.7,
    mseLoading: false,
    async loadReportAuto() {
      try { this.reportAuto = await this.api('/api/report/auto', { quiet: true }); } catch (_) {}
    },
    recipValid(s) { return /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(s); },
    openRecipients() {
      const a = this.reportAuto;
      this.recipDlg = { open: true, list: (a.recipients || []).slice(), draft: '', subject: (a.subject || '').trim() || a.defaultSubject || '', day: Number(a.sendDay) || 1, time: a.sendTime || '08:00', error: '', busy: false };
      this.mseLoading = true;
      if (!this.recipDlg.list.length) this.$nextTick(() => this.$refs.recipText && this.$refs.recipText.focus());
    },
    // What was typed or pasted becomes addresses; the last one may still be a draft.
    recipTake() {
      const add = String(this.recipDlg.draft || '').split(/[,;\s]+/).map(s => s.trim()).filter(Boolean);
      for (const x of add) if (!this.recipDlg.list.some(y => y.toLowerCase() === x.toLowerCase())) this.recipDlg.list.push(x);
      this.recipDlg.draft = '';
      this.recipDlg.error = '';
    },
    recipKey(ev) {
      if (ev.isComposing) return;
      if (ev.key === 'Enter' || ev.key === ',' || ev.key === ';' || ev.key === ' ') { if ((this.recipDlg.draft || '').trim()) { ev.preventDefault(); this.recipTake(); } else if (ev.key !== 'Enter') ev.preventDefault(); }
      else if (ev.key === 'Backspace' && !this.recipDlg.draft && this.recipDlg.list.length) this.recipDlg.list.pop();
    },
    recipDrop(i) { this.recipDlg.list.splice(i, 1); this.recipDlg.error = ''; },
    // The digest's recipients not in the list yet: one click adds one.
    recipHints() { const have = this.recipDlg.list.map(x => x.toLowerCase()); return (this.reportAuto.digestTo || []).filter(x => !have.includes(x.toLowerCase())).slice(0, 4); },
    mseBad() { return this.recipDlg.list.filter(x => !this.recipValid(x)); },
    mseTime() { const m = /^([01]?\d|2[0-3]):([0-5]\d)$/.exec(String(this.recipDlg.time || '').trim()); return m ? { h: +m[1], mi: +m[2], text: m[1].padStart(2, '0') + ':' + m[2] } : null; },
    mseReady() { return !!(this.mseTime() && !this.mseBad().length && (this.recipDlg.list.length || this.recipValid((this.recipDlg.draft || '').trim()))); },
    // The next three to go out, as the tool will do it: the finished month
    // that has not gone yet first, at once when its day has already passed.
    mseNext() {
      const t = this.mseTime(); if (!t) return [];
      const now = new Date(), y = now.getFullYear(), mo = now.getMonth(), D = this.recipDlg.day;
      const name = k => new Date(y, mo + k, 1).toLocaleString('en-GB', { month: 'long', year: 'numeric' });
      const p = new Date(y, mo - 1, 1), prevKey = p.getFullYear() + '-' + String(p.getMonth() + 1).padStart(2, '0');
      const at = k => new Date(y, mo + k, D, t.h, t.mi);
      const row = (k, when) => ({ key: k, month: name(k - 1), when: when, now: !when,
        day: when ? when.toLocaleString('en-GB', { weekday: 'long' }) : '', date: when ? this.fmtDay(when) : (this.reportAuto.smtp ? 'In a few minutes' : 'Once e-mail is set up'), left: when ? this.mseLeft(when) : '' });
      const out = [];
      let k = 0;
      if (this.reportAuto.lastSent !== prevKey) out.push(row(0, now < at(0) ? at(0) : null));
      for (k = 1; out.length < 3; k++) out.push(row(k, at(k)));
      return out;
    },
    mseLeft(d) {
      const a = new Date(), n = Math.round((new Date(d.getFullYear(), d.getMonth(), d.getDate()) - new Date(a.getFullYear(), a.getMonth(), a.getDate())) / 86400000);
      return n <= 0 ? 'today' : n === 1 ? 'tomorrow' : 'in ' + n + ' days';
    },
    msePrevKey() { const n = new Date(), p = new Date(n.getFullYear(), n.getMonth() - 1, 1); return p.getFullYear() + '-' + String(p.getMonth() + 1).padStart(2, '0'); },
    mseSubject() { return this.rpSubjectFor(this.msePrevKey(), this.recipDlg.subject); },
    mseTokens: [['{month}', 'Month'], ['{coverage}', 'Coverage'], ['{proven}', 'Verified'], ['{eligible}', 'In rotation'], ['{failed}', 'Failed']],
    mseInsert(tok) {
      const el = this.$refs.mseSubj, v = this.recipDlg.subject || '';
      const i = el && el.selectionStart != null ? el.selectionStart : v.length, j = el && el.selectionEnd != null ? el.selectionEnd : i;
      this.recipDlg.subject = (v.slice(0, i) + tok + v.slice(j)).slice(0, 200);
      this.$nextTick(() => { if (el) { el.focus(); el.setSelectionRange(i + tok.length, i + tok.length); } });
    },
    mseFit(ev) {
      this.mseLoading = false;
      try { const d = ev.target.contentDocument; if (d && d.body) { d.body.style.background = '#fff'; this.mseH = Math.ceil(d.documentElement.scrollHeight); } } catch (_) {}
      const box = this.$refs.mseBox;
      if (box) this.mseScale = Math.min(1, box.clientWidth / 704);
    },
    async saveRecipients() {
      this.recipTake();
      const list = this.recipDlg.list, bad = this.mseBad(), t = this.mseTime();
      if (!list.length) { this.recipDlg.error = 'Name at least one recipient.'; return; }
      if (!t) { this.recipDlg.error = 'Enter the time as HH:MM, 24-hour.'; return; }
      if (bad.length) { this.recipDlg.error = 'Not an e-mail address: ' + bad.join(', '); return; }
      this.recipDlg.busy = true; this.recipDlg.error = '';
      try {
        let subject = (this.recipDlg.subject || '').trim();
        if (subject === (this.reportAuto.defaultSubject || '')) subject = '';
        const day = this.recipDlg.day;
        this.reportAuto = await this.api('/api/report/auto', { method: 'POST', quiet: true, body: JSON.stringify({ enabled: true, recipients: list.join(', '), subject: subject, sendDay: day, sendTime: t.text }) });
        this.settingsSynced({ 'report.monthlyEmail': true, 'report.recipients': list.join(', '), 'report.subject': subject, 'report.sendDay': day, 'report.sendTime': t.text });
        this.recipDlg.open = false;
        this.notify('The report will be e-mailed on ' + this.rpWhenText() + ' to ' + list.join(', ') + '.');
      } catch (e) { this.recipDlg.error = e.message || String(e); }
      finally { this.recipDlg.busy = false; }
    },
    async mseOff() { this.recipDlg.open = false; await this.setMonthlyReport(false); },
    async setMonthlyReport(on, el) {
      if (on) { if (el) el.checked = false; this.openRecipients(); return; }
      this.reportAuto = await this.api('/api/report/auto', { method: 'POST', body: JSON.stringify({ enabled: false, recipients: this.reportAuto.own ? this.reportAuto.recipients.join(', ') : '' }) });
      this.settingsSynced({ 'report.monthlyEmail': false });
      this.notify('Monthly e-mail of the report is off.');
    },

    // Audit log: same shape as History -- filters and pages on the server.
    audit: { rows: [], total: 0, users: [] },
    auditQ: { q: '', user: '', from: '', to: '', page: 1, size: 50 },
    auditLoading: false,
    async loadAudit() {
      const f = this.auditQ, q = new URLSearchParams();
      for (const k of ['q', 'user', 'from', 'to', 'page', 'size']) { if (f[k]) q.set(k, f[k]); }
      this.auditLoading = true;
      try { const r = await this.api('/api/audit?' + q.toString(), { quiet: true }); if (r) this.audit = r; }
      finally { this.auditLoading = false; }
    },
    auditPages() { return Math.max(1, Math.ceil((this.audit.total || 0) / this.auditQ.size)); },
    auditGo(p) { const n = Math.min(this.auditPages(), Math.max(1, p)); if (n !== this.auditQ.page) { this.auditQ.page = n; this.loadAudit(); } },
    auditDirty() { const f = this.auditQ; return !!(f.q || f.user || f.from || f.to); },
    auditClear() { Object.assign(this.auditQ, { q: '', user: '', from: '', to: '' }); this.auditFilter(); },
    auditFilter() { this.auditQ.page = 1; clearTimeout(this._auditT); this._auditT = setTimeout(() => this.loadAudit(), 250); },
    auditRangeText() {
      const t = this.audit.total || 0; if (!t) return 'Nothing recorded yet';
      const a = (this.auditQ.page - 1) * this.auditQ.size + 1, b = Math.min(t, a + (this.audit.rows || []).length - 1);
      return a.toLocaleString('en-GB') + '–' + b.toLocaleString('en-GB') + ' of ' + t.toLocaleString('en-GB');
    },
    auditRefused(r) { return (r.status || 0) >= 400; },
    // The same word in the CSV and the PDF (23/11/2026).
    auditFrom(r) { return String(r.remote || '').replace(/:\d+$/, '').replace(/^\[|\]$/g, ''); },
    auditStatusText(r) { return this.auditRefused(r) ? 'Refused (' + r.status + ')' : (r.status ? 'Done' : ''); },
    auditDetail(r) {
      if (!r.detail) return '';
      try { const o = JSON.parse(r.detail); return Object.keys(o).map(k => k + ': ' + (typeof o[k] === 'object' ? JSON.stringify(o[k]) : o[k])).join('\n'); }
      catch (_) { return r.detail; }
    },
    // Export the entries the filters show -- all of them, not only this page.
    auditExporting: false,
    async auditAll() {
      const f = this.auditQ, q = new URLSearchParams({ page: 1, size: 100000 });
      for (const k of ['q', 'user', 'from', 'to']) { if (f[k]) q.set(k, f[k]); }
      const r = await this.api('/api/audit?' + q.toString());
      return (r && r.rows) || [];
    },
    auditFilterText() {
      const f = this.auditQ, b = [];
      if (f.user) b.push('by ' + f.user);
      if (f.from || f.to) b.push((f.from ? this.fmtDay(f.from) : '…') + ' – ' + (f.to ? this.fmtDay(f.to) : 'today'));
      if (f.q) b.push('matching "' + f.q + '"');
      return b.join(' · ');
    },
    async auditExport(kind) {
      if (this.auditExporting) return;
      this.auditExporting = true;
      try {
        const rows = await this.auditAll();
        const stamp = this.isoDate(new Date());
        if (kind === 'csv') {
          const out = [['When', 'Who', 'What', 'Target', 'Status', 'From', 'Details']];
          for (const x of rows) out.push([this.csvDate(x.at_utc), x.username || '', x.action, x.target || '', this.auditStatusText(x), this.auditFrom(x), this.auditDetail(x)]);
          this.downloadCsv('SureBackup-audit-' + stamp + '.csv', out);
          return;
        }
        const filt = this.auditFilterText();
        const doc = {
          kind: 'Audit log', landscape: true,
          title: 'Audit log',
          subtitle: this.plural(rows.length, 'entry', 'entries') + (filt ? ' · ' + filt : ''),
          filename: 'SureBackup-audit-' + stamp,
          sections: [{ type: 'table', columns: ['When', 'Who', 'What', 'Target', 'Status', 'From'],
            rows: rows.map(x => [this.fmtDate(x.at_utc), x.username || '—',
              this.auditRefused(x) ? { v: x.action, tone: 'crit' } : x.action, x.target || '',
              this.auditRefused(x) ? { v: this.auditStatusText(x), tone: 'crit' } : this.auditStatusText(x), this.auditFrom(x)]) }]
        };
        if (kind === 'pdf') await this.exportDocPdf(doc);
        else this.openMailDlg(doc);
      } finally { this.auditExporting = false; }
    },

    // Maintenance windows.
    windows: [],
    winForm: { start: '', end: '', reason: '' },
    winPast: [], winPastOpen: false, ctOpen: false,
    // Windows that have ended, newest first, read only: they are the record
    // behind the monthly report, not something to act on.
    async togglePastWindows() {
      this.winPastOpen = !this.winPastOpen;
      if (!this.winPastOpen) return;
      const today = new Date(); const iso = today.getFullYear() + '-' + String(today.getMonth() + 1).padStart(2, '0') + '-' + String(today.getDate()).padStart(2, '0');
      const all = await this.api('/api/windows?past=1', { quiet: true }) || [];
      this.winPast = all.filter(w => w.end_date < iso).slice(0, 24);
    },
    async loadWindows() { this.windows = await this.api('/api/windows', { quiet: true }) || []; },
    // From the dashboard to the maintenance window that holds a day
    // (08/11/2026): Settings > Schedule, scrolled to the card, the window
    // marked for a few seconds. Viewers cannot open Settings; they get the
    // window in a toast instead.
    mwFlash: null,
    async goWindow(iso) {
      if (!this.canEdit) {
        const w = (this.windows || []).find(x => x.start_date <= iso && iso <= x.end_date);
        this.notify('Maintenance window' + (w ? ': ' + this.fmtDay(w.start_date) + (w.end_date !== w.start_date ? ' – ' + this.fmtDay(w.end_date) : '') + (w.reason ? ' · ' + w.reason : '') : '') + '. No scheduled run on ' + this.fmtDay(iso) + '.');
        return;
      }
      this.go('schedule');
      if (this.page !== 'settings') return;           // stayed: unsaved changes were not discarded
      try { await this.loadWindows(); } catch (_) {}
      const w = (this.windows || []).find(x => x.start_date <= iso && iso <= x.end_date);
      this.mwFlash = w ? w.id : null;
      this.$nextTick(() => setTimeout(() => {
        const el = document.getElementById(w ? 'mw-' + w.id : 'mw-card') || document.getElementById('mw-card');
        if (el) el.scrollIntoView({ behavior: 'smooth', block: 'center' });
      }, 60));
      setTimeout(() => { this.mwFlash = null; }, 2600);
    },
    async addWindow() {
      const f = this.winForm;
      if (!f.start || !f.end) return;
      this.windows = await this.api('/api/windows', { method: 'POST', body: JSON.stringify(f) }) || [];
      this.winForm = { start: '', end: '', reason: '' };
      this.notify('Maintenance window added. No scheduled run will start on those days.');
      await Promise.all([this.refreshPlanning(), this.loadSchedule()]);
    },
    removeWindow(w) {
      this.askConfirm('Remove this maintenance window?',
        'Scheduled runs resume on ' + this.fmtDay(w.start_date) + (w.end_date !== w.start_date ? ' – ' + this.fmtDay(w.end_date) : '') + '.',
        'Remove', false, async () => {
          this.windows = await this.api('/api/windows/' + w.id, { method: 'DELETE' }) || [];
          await Promise.all([this.refreshPlanning(), this.loadSchedule()]);
        });
    },
    winText(w) {
      if (!w) return '';
      const span = w.start_date === w.end_date ? this.fmtDay(w.start_date) : this.fmtDay(w.start_date) + ' – ' + this.fmtDay(w.end_date);
      return span + (w.reason ? ' · ' + w.reason : '');
    },

    // ---- dashboard (31/10/2026) -------------------------------------------
    // Every number here comes from summary.estate, one row per eligible
    // machine: the hero, the pace chart and the map count the same squares,
    // so they cannot disagree with each other.
    dbEstate() { return (this.summary && this.summary.estate) || null; },
    dbCounts() {
      const e = this.dbEstate(), c = { ok: 0, warn: 0, fail: 0, blocked: 0, due: 0, never: 0, total: 0 };
      if (!e) return Object.assign(c, { verified: 0, left: 0 });
      for (const m of e.Machines || []) { c[m[3]] = (c[m[3]] || 0) + 1; c.total++; }
      c.verified = c.ok + c.warn + c.fail;
      c.left = c.total - c.verified;
      return c;
    },
    // The cycle in tests, when test frequencies are in use (22/11/2026):
    // the server sends it only then, so an install where every machine is
    // Normal keeps counting machines, as before.
    dbT() { const e = this.dbEstate(); return e && e.Unit === 'test' && e.Tests ? e.Tests : null; },
    dbLeft() { const t = this.dbT(); return t ? t.Left : this.dbCounts().left; },
    dbPassedN() { const t = this.dbT(), c = this.dbCounts(); return t ? t.Done - (t.Failed || 0) : c.ok + c.warn; },
    dbFailedN() { const t = this.dbT(); return t ? (t.Failed || 0) : this.dbCounts().fail; },
    dbHeadN() { const t = this.dbT(); return t ? t.Done : this.dbCounts().verified; },
    dbHeadText() {
      const t = this.dbT();
      return t ? 'of ' + this.plural(t.Due, 'test') + ' done this cycle' : 'of ' + this.plural(this.dbCounts().total, 'machine') + ' tested this cycle';
    },
    dbHeadTip() {
      const t = this.dbT();
      if (!t) return '';
      const p = t.Parts || 1, n = t.Due - t.Often * p;
      const bits = [this.plural(n, 'Standard machine') + ' once'];
      if (t.Often) bits.push(this.plural(t.Often, 'More often machine') + (p > 1 ? ' ' + (p === 2 ? 'twice' : p + ' times') + ', once in each part of the cycle' : ' once'));
      return 'Tests due this cycle: ' + bits.join(', ') + '.';
    },
    // The cycle as a small pie beside the headline: passed, warning,
    // failed, could not verify, and what is still to come.
    dbPieStyle() {
      const c = this.dbCounts(), t = Math.max(1, c.total);
      let at = 0;
      const seg = (n, col) => { const a = at; at += n * 100 / t; return col + ' ' + a.toFixed(2) + '% ' + at.toFixed(2) + '%'; };
      const parts = [seg(c.ok, 'var(--ok)'), seg(c.warn, 'var(--warn)'), seg(c.fail, 'var(--crit)'), seg(c.blocked, 'var(--idle)')];
      parts.push('var(--surface-3) ' + at.toFixed(2) + '% 100%');
      return 'background: conic-gradient(' + parts.join(', ') + ')';
    },
    dbPieTip() {
      const c = this.dbCounts();
      const bits = [(c.ok + c.warn) + ' passed'];
      if (c.fail) bits.push(c.fail + ' failed');
      if (c.blocked) bits.push(c.blocked + ' could not be verified');
      bits.push((c.due + c.never) + ' still to verify');
      return Math.round(c.verified * 100 / Math.max(1, c.total)) + '% of the cycle tested\n' + bits.join(', ');
    },
    // One sentence of judgement, and the facts behind it.
    dbVerdict() {
      const c = Object.assign({}, this.dbCounts()), a = (this.summary && this.summary.advice) || {};
      const end = this.dbEstate() ? this.fmtDay(this.dbEstate().End) : '';
      const proj = Math.round(a.ProjectedCoveragePct || 0);
      const t = this.dbT();
      c.left = this.dbLeft();
      if (t && !c.left && !c.fail) return { tone: 'ok', label: 'Every test done', sub: 'Every machine due is verified for this cycle, which ends ' + end + '.' };
      const parts = [];
      parts.push((c.ok + c.warn) + ' passed');
      if (c.fail) parts.push(c.fail + ' failed');
      if (c.blocked) parts.push(c.blocked + ' could not be verified');
      let lead = parts.join(', ') + '.';
      if (!c.total) return { tone: 'idle', label: 'Nothing to verify', sub: 'No machine is in rotation yet: it needs a backup a Virtual Lab can boot.' };
      if (c.fail) {
        return { tone: 'crit', label: 'Attention needed',
          sub: lead + ' ' + (c.fail === 1 ? 'One machine may not restore as it is. ' : c.fail + ' machines may not restore as they are. ') + (c.left ? 'The rest of the cycle is ' + (proj >= 100 ? 'on pace.' : 'behind pace.') : '') };
      }
      if (!c.left) return { tone: 'ok', label: 'Every machine verified', sub: lead + ' The whole estate is verified for this cycle, which ends ' + end + '.' };
      if (proj >= 100) return { tone: 'ok', label: 'On track', sub: lead + ' At this pace every machine is verified by ' + end + '.' };
      return { tone: 'warn', label: 'Behind pace', sub: lead + ' At this pace ' + proj + '% are verified by ' + end + '. Raise the machines per run in Settings > Schedule & rotation.' };
    },
    // A cycle that has not begun yet: Start over after today's run starts
    // the new window tomorrow. Then "starts tomorrow" / "starts 22/11", else ''.
    dbStartsIn() {
      const e = this.dbEstate();
      if (!e) return '';
      const s = this.toDate(e.Start), now = new Date();
      const today = new Date(now.getFullYear(), now.getMonth(), now.getDate());
      const ahead = Math.round((s - today) / 86400000);
      if (ahead <= 0) return '';
      return ahead === 1 ? 'starts tomorrow' : 'starts ' + this.fmtDay(e.Start).slice(0, 5);
    },
    dbCycleText() {
      const e = this.dbEstate();
      if (!e) return '';
      const s = this.toDate(e.Start), en = this.toDate(e.End), now = new Date();
      const total = Math.round((en - s) / 86400000) + 1;
      const day = Math.min(total, Math.max(1, Math.floor((now - s) / 86400000) + 1));
      return this.fmtDay(e.Start).slice(0, 5) + ' – ' + this.fmtDay(e.End) + ' · ' + (this.dbStartsIn() || 'day ' + day + ' of ' + total);
    },
    // The card's subtitle: what a cycle is, in a sentence.
    dbCycleSentence() {
      const e = this.dbEstate();
      if (!e) return '';
      const lead = 'Every machine is verified once between ' + this.fmtDay(e.Start).slice(0, 5) + ' and ' + this.fmtDay(e.End) + '. ';
      const st = this.dbStartsIn();
      if (st) return lead + 'The cycle ' + st + '.';
      return lead + 'Today is ' + this.dbCycleText().split(' · ')[1] + '.';
    },
    // The countdown in words: "3 h 12 min", "2 days 4 h", "45 s".
    dbIn() {
      const ms = this.nextRunIn();
      if (ms === null || ms <= 0) return '';
      const t = Math.floor(ms / 1000), d = Math.floor(t / 86400), h = Math.floor((t % 86400) / 3600), m = Math.floor((t % 3600) / 60);
      if (d) return d + (d === 1 ? ' day ' : ' days ') + h + ' h';
      if (h) return h + ' h ' + m + ' min';
      if (m) return m + ' min';
      return (t % 60) + ' s';
    },
    // The same wait in parts, for the large countdown beside the clock:
    // [19 h][25 min], [2 days][4 h], [45 s].
    dbInParts() {
      const ms = this.nextRunIn();
      if (ms === null || ms <= 0) return [];
      const t = Math.floor(ms / 1000), d = Math.floor(t / 86400), h = Math.floor((t % 86400) / 3600), m = Math.floor((t % 3600) / 60);
      if (d) return [{ v: d, u: d === 1 ? 'day' : 'days' }, { v: h, u: 'h' }];
      if (h) return [{ v: h, u: 'h' }, { v: m, u: 'min' }];
      if (m) return [{ v: m, u: 'min' }];
      return [{ v: t % 60, u: 's' }];
    },
    // "Tomorrow · Mon 24 Nov" and "14:00", under the countdown.
    dbWhenLine() {
      const t = this.summary && this.summary.task, at = t && t.NextRunTime ? new Date(t.NextRunTime) : null;
      if (!at || isNaN(at)) return { day: '', time: '' };
      const d0 = new Date(at); d0.setHours(0, 0, 0, 0);
      const t0 = new Date(this.tick || Date.now()); t0.setHours(0, 0, 0, 0);
      const days = Math.round((d0 - t0) / 86400000);
      const date = at.toLocaleDateString('en-GB', { weekday: 'short', day: '2-digit', month: 'short' }).replace(',', '');
      return { day: days === 0 ? 'Today · ' + date : days === 1 ? 'Tomorrow · ' + date : date, time: this.fmtTime(at) };
    },
    // The newest finished run, as one line under the next one.
    dbLastRun() {
      const r = ((this.summary && this.summary.runs) || []).find(x => x.status !== 'planned' && x.status !== 'running');
      if (!r) return null;
      const bits = [];
      if (r.passed || r.warned) bits.push((r.passed + r.warned) + ' passed');
      if (r.failed) bits.push(r.failed + ' failed');
      if (r.not_verified) bits.push(r.not_verified + ' not verified');
      if (!bits.length) bits.push(r.skipped ? r.skipped + ' skipped' : 'nothing verified');
      const at = r.started_utc ? this.fmtDay(r.started_utc).slice(0, 5) + ' ' + this.fmtTime(r.started_utc) : this.fmtDay(r.run_date);
      return { id: r.id, text: at + ' · ' + bits.join(', '), tone: r.failed ? 'crit' : (r.passed || r.warned ? 'ok' : '') };
    },
    // While a run is going the card names ITS machines and labs, once it has
    // drawn them (23/11/2026): the plan for the next run is a preview, and a
    // run's own draw (or a Run now with another quota) can differ from it.
    // Until the draw the card shows no machines rather than the preview's.
    dbNextNames() {
      const live = this.runIsLive();
      const all = live ? (this.live.vms || []).map(v => ({ VmId: v.vm_id || v.id, Name: v.vm_name }))
                       : ((this.nextRun && this.nextRun.Assignments) || []);
      const labs = live ? new Set((this.live.vms || []).map(v => v.lab_name || '')).size : this.nextRunLabs().length;
      return { shown: all.slice(0, 10), more: Math.max(0, all.length - 10), n: all.length, labs };
    },

    // Where the cycle stands against where it needs to be: a full sweep by
    // the last day means total x day / days verified by the end of today.
    dbPace() {
      const c = this.dbCounts(), e = this.dbEstate(), a = (this.summary && this.summary.advice) || {};
      const pct = n => c.total ? Math.round(n * 1000 / c.total) / 10 : 0;
      const out = { okPct: pct(c.ok + c.warn), failPct: pct(c.fail), need: 0, needPct: 100, tone: 'ok', tag: '', head: '', text: '' };
      if (!e || !c.total) return Object.assign(out, { tone: 'idle', tag: 'Nothing to verify', head: 'Nothing to verify', text: 'No machine is in rotation yet.' });
      const s = this.toDate(e.Start), en = this.toDate(e.End);
      const days = Math.round((en - s) / 86400000) + 1;
      const end = this.fmtDay(e.End), proj = Math.round(a.ProjectedCoveragePct || 0);
      // Not begun yet (Start over after today's run): no target before its
      // first day, so nothing can be behind it (19/11/2026).
      const st = this.dbStartsIn();
      if (st) {
        const sStr = st.charAt(0).toUpperCase() + st.slice(1);
        return Object.assign(out, { need: 0, needPct: 0, tag: sStr, tone: 'idle', head: 'The new cycle ' + st,
          text: 'Its first run is on ' + this.fmtDay(e.Start) + '. Every machine is to be verified by ' + end + '.' });
      }
      const day = Math.min(days, Math.max(1, Math.floor((new Date() - s) / 86400000) + 1));
      out.need = Math.min(c.total, Math.ceil(c.total * day / days));
      out.needPct = pct(out.need);
      if (!c.left) return Object.assign(out, { tag: 'Done', head: 'Every machine is verified', text: 'Nothing more to do this cycle. The next one starts after ' + end + '.' });
      const ahead = c.verified - out.need;
      out.head = ahead > 0 ? ahead + ' ahead of today’s target' : (ahead === 0 ? 'Right on today’s target' : (-ahead) + ' behind today’s target');
      const target = 'Today’s target is ' + out.need + ' of ' + c.total + ' verified: the line that finishes every machine by ' + end + '. ';
      if (proj >= 100) return Object.assign(out, { tag: ahead >= 0 ? 'On pace' : 'Catching up', tone: ahead >= 0 ? 'ok' : 'warn',
        text: target + 'The runs planned from here reach every machine in time.' });
      return Object.assign(out, { tag: 'Behind pace', tone: 'warn',
        text: target + 'At the planned pace only ' + proj + '% are verified by then. Raise the machines per run in Settings > Schedule & rotation.' });
    },
    // A day with verifications opens its run, or History on that day when
    // it had more than one (or is older than the dashboard's recent runs).
    // A slice of the cycle bar: the machines behind it, in the machine list.
    dbGoVms(result) {
      this.vmScope = 'eligible';
      this.vmFilter = Object.assign(this.vmFilterBlank(), { result });
      this.tbl.vms.q = '';
      this.go('vms');
    },
    dbOpenDay(d) {
      if (d.cls.includes('block') && !d.n) { this.goWindow(d.k); return; }
      if (!d.n) return;
      const runs = ((this.summary && this.summary.runs) || []).filter(r => r.run_date === d.k && r.status !== 'planned');
      if (runs.length === 1) { this.openRun(runs[0].id); return; }
      const rd = ((this.summary && this.summary.runDays) || []).find(x => x.d === d.k);
      if (rd && rd.n === 1) { this.openRun(rd.first_id); return; }
      this.hist = Object.assign({}, this.hist, { q: '', outcome: '', trigger: '', status: '', from: d.k, to: d.k, page: 1 });
      this.historyView = 'runs';
      this.go('history');
    },
    // ---- This cycle as a staircase (20/11/2026) ----
    // One column per day of the cycle, as tall as the machines verified by
    // then (green, its failed part red on top); from today on, hatched, the
    // nights planned at the machines per run, until the column reaches the
    // line "every machine". Where it does is the finish day.
    dbStair() {
      // Asked for many times a render (every column reads it): worked out
      // once per summary and minute.
      const key = this.summary, min = Math.floor(Date.now() / 60000);
      if (this._dbs && this._dbs.key === key && this._dbs.min === min) return this._dbs.v;
      const v = this.dbStairCalc();
      this._dbs = { key, min, v };
      return v;
    },
    dbStairCalc() {
      const e = this.dbEstate(), c = Object.assign({}, this.dbCounts()), a = (this.summary && this.summary.advice) || {};
      // Counted in tests when test frequencies are in use: the total is the
      // tests due, the climb the tests done, and the tests of the More often
      // machines in a later part cannot be planned before that part begins.
      const t = this.dbT(), unit = t ? 'test' : 'machine';
      if (t) { c.total = t.Due; c.verified = t.Done; c.left = t.Left; }
      const out = { cols: [], total: c.total, unit, finish: null, finishK: '', short: 0, head: '', sub: '', ahead: null };
      if (!e || !c.total) return out;
      const s = this.toDate(e.Start), en = this.toDate(e.End);
      const n = Math.round((en - s) / 86400000) + 1;
      const pace = t ? (e.TestPace || []).map(p => ({ Date: p.Date, Verified: p.Done })) : (e.Pace || []);
      // The first day of each part still to come, and what each holds back.
      const later = t && t.Often ? (t.PartStarts || []).slice(t.Part || 1) : [];
      const heldAt = k => later.filter(x => k < x).length * (t ? t.Often : 0);
      const partNo = k => { const ps = (t && t.PartStarts) || []; const i = ps.indexOf(k); return i > 0 ? i + 1 : 0; };
      const today = pace.length - 1;
      const iso = d => d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0');
      const blocked = new Set((a.Nights || []).filter(x => x.Blocked).map(x => x.Date));
      const per = Math.max(0, a.EffectivePerRun || a.CurrentQuota || 0);
      const fails = t ? (e.TestFails || []).map(d => String(d).slice(0, 10)) : (e.Machines || []).filter(m => m[3] === 'fail' && m[4]).map(m => String(m[4]).slice(0, 10));
      let cum = 0, plan = 0;
      for (let i = 0; i < n; i++) {
        const d = new Date(s.getTime()); d.setDate(d.getDate() + i);
        const k = iso(d), blk = blocked.has(k);
        const col = { k, i, day: d.getDate(), mon: d.getDay() === 1, today: i === today, past: i < today, future: i > today, blk, ok: 0, fail: 0, plan: 0, add: 0, tip: '' };
        if (i <= today && pace[i]) {
          const prev = cum; cum = pace[i].Verified; plan = cum;
          col.fail = fails.filter(f => f <= k).length; col.ok = Math.max(0, cum - col.fail); col.add = cum - prev;
          const capT = c.total - heldAt(k);
          if (i === today && !a.TodayRunDone && !blk && cum < capT) { col.plan = Math.min(per, capT - cum); plan = cum + col.plan; }
        } else if (i > today) {
          col.ok = Math.max(0, cum - fails.length); col.fail = fails.length;
          const cap = c.total - heldAt(k);
          if (!blk) plan = Math.max(plan, Math.min(cap, plan + per));
          col.plan = plan - cum; col.add = blk ? 0 : Math.min(per, col.plan);
        }
        if (t && t.Often && partNo(k)) { col.half = true; col.partNo = partNo(k); }
        const top = col.ok + col.fail + col.plan;
        if (out.finish === null && top >= c.total) out.finish = col;
        const date = d.toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' }) + (col.today ? ' (today)' : '');
        const halfLine = col.half ? ['Part ' + col.partNo + ' of ' + t.Parts + ' begins: every More often machine is due again'] : [];
        if (col.future || (col.today && col.plan)) {
          col.tip = [date, blk ? 'Maintenance window: no run.' : (col.today ? 'Tonight’s run: ' : 'Planned: ') + this.plural(col.add || col.plan, unit),
                     top + ' of ' + c.total + ' by then'].concat(halfLine).join('\n');
        } else if (t) {
          col.tip = [date, col.add ? this.plural(col.add, 'test') + ' done' : (blk ? 'Maintenance window: no run' : 'No test done'),
                     cum + ' of ' + c.total + ' done' + (col.fail ? ', ' + col.fail + ' failed' : '')].concat(halfLine, col.add ? ['Click to open its run'] : []).join('\n');
        } else {
          col.tip = [date, col.add ? this.plural(col.add, 'machine') + ' newly verified' : (blk ? 'Maintenance window: no run' : 'Nothing new verified'),
                     cum + ' of ' + c.total + ' verified' + (col.fail ? ', ' + col.fail + ' of them failed' : '')].concat(col.add ? ['Click to open its run'] : []).join('\n');
        }
        col.h = { ok: col.ok * 100 / c.total, fail: col.fail * 100 / c.total, plan: col.plan * 100 / c.total };
        out.cols.push(col);
      }
      const last = out.cols[n - 1];
      const endTxt = en.toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' });
      const need = Math.min(c.total, Math.ceil(c.total * Math.min(n, today + 1) / n));
      out.ahead = c.verified - need;
      if (this.dbStartsIn()) { out.head = 'The new cycle ' + this.dbStartsIn(); out.sub = (t ? 'Every test due is to be done by ' : 'Every machine is to be verified by ') + endTxt + '.'; out.finish = null; return out; }
      if (!c.left) { out.head = t ? 'Every test due is done' : 'Every machine is verified'; out.sub = 'Nothing more to do before ' + endTxt + '.'; out.finish = out.cols[Math.max(0, today)]; out.finishK = out.finish ? out.finish.k : ''; return out; }
      if (out.finish) {
        const early = n - 1 - out.finish.i, fd = new Date(s.getTime()); fd.setDate(fd.getDate() + out.finish.i);
        out.head = 'Done by ' + fd.toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' });
        out.sub = early > 0 ? this.plural(early, 'day') + ' before the cycle ends' : 'on the cycle’s last day';
      } else {
        out.short = c.total - (last.ok + last.fail + last.plan);
        out.head = 'Ends ' + this.plural(out.short, unit) + ' short';
        out.sub = 'on ' + endTxt + ' at ' + this.plural(per, unit) + ' a night. Raise the machines per run in Settings > Schedule & rotation.';
      }
      out.finishK = out.finish ? out.finish.k : '';
      return out;
    },
    // The answer under the headline (20/11/2026): when the cycle is done,
    // or how short, and what failed. Numbers and dates only, so x-html is safe.
    dbHeroLine() {
      const st = this.dbStair(), c = this.dbCounts();
      if (!c.total) return 'No machine is in rotation yet: it needs a backup a Virtual Lab can boot.';
      let line = '<b>' + st.head + '</b>' + (st.sub ? ', ' + st.sub.charAt(0).toLowerCase() + st.sub.slice(1) : '');
      if (!/[.]$/.test(line)) line += '.';
      if (c.fail) line += ' <span class="db-hero-bad">' + (c.fail === 1 ? 'One machine failed and may not restore as it is.' : c.fail + ' machines failed and may not restore as they are.') + '</span>';
      return line;
    },
    dbStairOpen(col) {
      if (col.blk && !col.add) { this.goWindow(col.k); return; }
      if (col.future || !col.add) return;
      this.dbOpenDay({ k: col.k, n: col.add, cls: '' });
    },
    // One mark per day of the cycle: a day a run verified machines, a
    // maintenance night, today, and the days still to come.
    dbDays() {
      const e = this.dbEstate();
      if (!e) return [];
      const s = this.toDate(e.Start), en = this.toDate(e.End);
      const days = Math.round((en - s) / 86400000) + 1;
      const blocked = new Set(((this.summary && this.summary.advice && this.summary.advice.Nights) || []).filter(n => n.Blocked).map(n => n.Date));
      const pace = e.Pace || [], today = pace.length - 1;
      const out = [];
      for (let i = 0; i < days; i++) {
        const d = new Date(s.getTime()); d.setDate(d.getDate() + i);
        const iso = d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0');
        const n = i <= today ? pace[i].Verified - (i ? pace[i - 1].Verified : 0) : 0;
        let cls = i < today ? (n ? 'run' : 'past') : (i === today ? 'today' + (n ? ' run' : '') : 'future');
        if (blocked.has(iso)) cls += ' block';
        const what = blocked.has(iso) ? 'Maintenance window: no scheduled run. Click to open it.' : (i > today ? 'To come' : (n ? this.plural(n, 'machine') + ' verified' : 'Nothing verified'));
        // How many runs that day, from the per-day counts (the recent-runs
        // list holds only the last 14 and did not reach back over a cycle).
        const rd = ((this.summary && this.summary.runDays) || []).find(x => x.d === iso);
        const nRuns = rd ? rd.n : ((this.summary && this.summary.runs) || []).filter(r => r.run_date === iso && r.status !== 'planned').length;
        // One line: how many runs, how many machines they tested, how many of
        // those passed -- and, when it differs, how many of these were new to
        // the cycle (the square's colour counts those).
        let line;
        if (i > today) line = what;
        else if (!nRuns) line = blocked.has(iso) ? what : 'No run';
        else if (rd && rd.tested !== undefined) {
          const failed = rd.tested - rd.passed;
          line = this.plural(nRuns, 'run') + ' · ' + this.plural(rd.tested, 'machine') + ' tested'
               + (rd.tested ? ' · ' + rd.passed + ' passed' + (failed ? ', ' + failed + ' failed' : '') : '')
               + (rd.tested && n !== rd.tested ? ' (' + (n ? n + ' new to this cycle' : 'none new to this cycle') + ')' : '');
        } else line = what + ' in ' + this.plural(nRuns, 'run');
        const open = n ? (nRuns === 1 ? 'Click to open the run' : 'Click to see its runs') : '';
        out.push({ k: iso, n: n, cls: cls, tip: this.fmtDay(d) + (i === today ? ' (today)' : '') + '\n' + line + (open ? '\n' + open : '') });
      }
      return out;
    },

    // When each machine was last verified: this week, earlier this month,
    // or longer ago / never -- and the machines in that last group, the
    // longest waiting first.
    dbProofAll: false,
    dbProof() {
      const e = this.dbEstate();
      const bands = [{ k: 'week', label: 'Verified in the last 7 days', n: 0 }, { k: 'month', label: 'Verified 8 to 30 days ago', n: 0 },
                     { k: 'over', label: 'Longer ago, or never', n: 0 }];
      const overdue = [];
      if (!e) return { bands: bands, overdue: overdue };
      const today = new Date(); today.setHours(0, 0, 0, 0);
      for (const m of e.Machines || []) {
        const lp = m[5] || '';
        const days = lp ? Math.max(0, Math.round((today - this.toDate(lp)) / 86400000)) : null;
        if (days !== null && days <= 7) bands[0].n++;
        else if (days !== null && days <= 30) bands[1].n++;
        else {
          bands[2].n++;
          overdue.push({ id: m[0], name: m[1], days: days, age: days === null ? 'never' : days + ' days',
            tip: m[1] + '\n' + (lp ? 'Last verified ' + this.fmtDay(lp) : 'Never verified') + (m[3] === 'fail' ? '; its latest test failed' : '') + (m[6] === 's' ? '\nVerified less often: once every two cycles' : '') + (m[2] ? '\n' + m[2] : '') });
        }
      }
      overdue.sort((x, y) => (y.days === null ? 1e9 : y.days) - (x.days === null ? 1e9 : x.days) || x.name.localeCompare(y.name));
      return { bands: bands, overdue: overdue };
    },
    // How far the last passed verification of each machine went, and what
    // stopped it there (25/11/2026; Get-SbaVmDepths). Depth is the furthest
    // test that passed; a warning is not a pass.
    depthNames: { boot: 'Started', hb: 'Heartbeat', net: 'Network', app: 'Application' },
    depthKeys: ['boot', 'hb', 'net', 'app'],
    depthWhyNames: { pingoff: 'Ping test is off', norole: 'No role', poweredoff: 'Powered off in production', alloff: 'Every test off',
                     pingnot: 'Ping did not pass', appnot: 'Application test did not pass', next: 'Not pinged last time' },
    // [for one machine, for several]
    depthWhyText: {
      pingoff:    ['has its ping test off', 'have their ping test off'],
      norole:     ['has no role, so no application test runs', 'have no role, so no application test runs'],
      poweredoff: ['was powered off in production: it booted without network, so nothing was pinged', 'were powered off in production: they booted without network, so nothing was pinged'],
      alloff:     ['has heartbeat and ping off and no role, so only its start is seen', 'have heartbeat and ping off and no role, so only their start is seen'],
      pingnot:    ['did not pass the ping; it counted as a warning', 'did not pass the ping; it counted as a warning'],
      appnot:     ['has a role, but its application test did not run or did not pass', 'have a role, but their application test did not run or did not pass'],
      next:       ['was not pinged last time; its ping test is on now', 'were not pinged last time; their ping test is on now']
    },
    depthName(k) { return this.depthNames[k] || ''; },
    depthText(v) { return v && v.startsWith('w:') ? (this.depthWhyNames[v.slice(2)] || v) : this.depthName(v); },
    // Four marks, one a test: its start, heartbeat, ping, application.
    depthMarks(v) {
      const t = String((v && v.depth_tests) || '').split(',');
      return [true, t[0] === 'Success', t[1] === 'Success', t[2] === 'Success'];
    },
    depthShown(v) { return !!(v && v.depth && (v.last_result === 'Success' || v.last_result === 'Warning')); },
    depthTip(v) {
      const m = this.depthMarks(v), ok = ['start', 'heartbeat', 'ping', 'application test'].filter((x, i) => m[i]);
      const ex = String(v.depth_extra || '').split(',').filter(Boolean).map(x => ({ disk: 'disk content checked', malware: 'malware scan passed', yara: 'YARA scan passed' })[x]);
      const w = this.depthWhyText[v.depth_why];
      return 'Verified as far as ' + this.depthName(v.depth) + '\nPassed: ' + ok.join(', ') + (ex.length ? '; ' + ex.join(', ') : '') + (w ? '\nIt ' + w[0] : '');
    },
    // Names that look like one of the servers Veeam has a test for.
    looksRoled(n) { return /(^|[^a-z])(ms)?sql|(?<!web)mail|exch|(^|[-_.])(dns|web|iis)\d*([-_.]|$)/i.test(n || '') || this.looksDc(n); },
    dbDepth() {
      const e = this.dbEstate(), list = (e && e.Depths) || [];
      const name = {}; for (const m of (e && e.Machines) || []) name[m[0]] = m[1];
      const sub = { boot: 'Only its start was seen', hb: 'VMware Tools answered', net: 'It answered a ping', app: 'Its role\u2019s test passed' };
      const tiles = this.depthKeys.map((k, i) => ({ k: k, i: i, label: this.depthNames[k], sub: sub[k], n: 0 }));
      const by = {};
      for (const d of list) {
        const t = tiles.find(x => x.k === d[1]); if (t) t.n++;
        if (d[2]) (by[d[2]] = by[d[2]] || []).push(name[d[0]] || '');
      }
      const why = Object.keys(by).map(k => {
        const l = by[k], few = k === 'norole' ? l.filter(n => this.looksRoled(n)) : (l.length <= 3 ? l : []);
        return { k: k, n: l.length, text: (this.depthWhyText[k] || ['', ''])[l.length === 1 ? 0 : 1],
                 names: few.length ? (k === 'norole' ? '. Named like a server with a test: ' : ': ') + few.slice(0, 3).join(', ') + (few.length > 3 ? ' and ' + (few.length - 3) + ' more' : '') : '' };
      }).sort((a, b) => b.n - a.n);
      return { total: list.length, tiles: tiles, why: why };
    },
    dbGoDepth(v) {
      this.vmScope = 'eligible'; this.vmSearch = ''; this.tbl.vms.q = '';
      this.vmFilter = Object.assign(this.vmFilterBlank(), { depth: v });
      this.go('vms');
    },
    async openVmFromDash(id) {
      this.vmScope = 'eligible'; this.vmSearch = '';
      this.vmFilter = this.vmFilterBlank();
      await this.openVmById(id);
    },
    async openVmByName(name) {
      this.vmScope = 'all'; this.vmSearch = '';
      this.vmFilter = this.vmFilterBlank();
      this.go('vms');
      await this.$nextTick();
      for (let i = 0; i < 60 && !this.vms.length; i++) await new Promise(r => setTimeout(r, 100));
      const v = this.vms.find(x => x.name === name);
      if (v) this.openVm(v); else this.notify(name + ' is not in the machine list any more.', 'warn');
    },
    // Machines outside the map, so nothing is hidden by leaving it out.
    dbOutside() {
      const inv = (this.summary && this.summary.inventory) || {};
      const out = [];
      if (inv.Unprotected) out.push({ k: 'unprotected', text: inv.Unprotected + ' without any backup' });
      if (inv.Excluded) out.push({ k: 'excluded', text: inv.Excluded + ' not verified by choice' });
      if (inv.Stale) out.push({ k: 'stale', text: inv.Stale + ' gone from vCenter' });
      return out;
    },
    // Unread first, then the worst, four at most.
    dbOpenAlert(a) {
      this.alFilter = 'all'; this.alFocus = a.Key;
      this.go('alerts');
      this.$nextTick(() => { const el = document.getElementById('al-' + a.Key); if (el) el.scrollIntoView({ block: 'center', behavior: 'smooth' }); });
      setTimeout(() => { if (this.alFocus === a.Key) this.alFocus = ''; }, 2400);
    },
    dbAttention() {
      return this.alerts.filter(a => a.Status !== 'suppressed')
        .slice().sort((a, b) => (a.Status === 'new' ? 0 : 1) - (b.Status === 'new' ? 0 : 1) || (a.Rank || 0) - (b.Rank || 0)).slice(0, 4);
    },

    // ---- alerts (31/10/2026) ----------------------------------------------
    alFilter: 'all',
    alFocus: '',
    alertsAt: 0,
    alCat(a) {
      const k = String(a.Key || '');
      if (k.startsWith('verification.failed')) return 'failed';
      if (k.startsWith('verification.infrastructure') || k === 'run.nothingVerified' || k === 'schedule.missed') return 'blocked';
      if (k.startsWith('backup.')) return 'backup';
      return 'config';
    },
    alCatLabel(a) {
      return ({ failed: 'Failed verification', blocked: 'Could not verify', backup: 'Backup', config: 'Configuration' })[this.alCat(a)];
    },
    alFilters() {
      const live = this.alerts.filter(a => a.Status !== 'suppressed');
      const n = k => live.filter(a => this.alCat(a) === k).length;
      const out = [{ k: 'all', label: 'All', n: live.length }];
      if (this.alertsNew && this.alertsNew < live.length) out.push({ k: 'new', label: 'Unread', n: this.alertsNew });
      for (const [k, label] of [['failed', 'Failed'], ['blocked', 'Could not verify'], ['backup', 'Backups'], ['config', 'Configuration']]) {
        if (n(k)) out.push({ k: k, label: label, n: n(k) });
      }
      out.push({ k: 'suppressed', label: 'Suppressed', n: this.alertsShowSuppressed ? this.alerts.filter(a => a.Status === 'suppressed').length : null });
      return out;
    },
    alSetFilter(k) {
      this.alFilter = k;
      const want = k === 'suppressed';
      if (want !== this.alertsShowSuppressed) { this.alertsShowSuppressed = want; this.loadAlerts(); }
    },
    alertsShown() {
      const f = this.alFilter;
      if (f === 'suppressed') return this.alerts.filter(a => a.Status === 'suppressed');
      const live = this.alerts.filter(a => a.Status !== 'suppressed');
      if (f === 'all') return live;
      if (f === 'new') return live.filter(a => a.Status === 'new');
      return live.filter(a => this.alCat(a) === f);
    },
    alertsHeadline() {
      const live = this.alerts.filter(a => a.Status !== 'suppressed');
      if (!live.length) return 'Nothing needs attention';
      if (this.alertsNew) return this.alertsNew + (this.alertsNew === 1 ? ' alert to look at' : ' alerts to look at');
      return live.length + (live.length === 1 ? ' alert, read' : ' alerts, all read');
    },
    alertsSubline() {
      const at = this.alertsAt ? ' Checked at ' + this.fmtTime(new Date(this.alertsAt)) + '.' : '';
      return 'Worked out again each time: an alert you fix goes away by itself.' + at;
    },
    alClearText() {
      if (this.alFilter === 'suppressed') return 'No alert is suppressed.';
      if (this.alFilter !== 'all') return 'No alert of this kind.';
      return 'Every machine passed its last verification, every backup job is current, and the configuration is complete.';
    },
    // Dates inside the server's text, as everywhere: DD/MM/YYYY.
    alWhen(a) {
      return String(a.WhenText || '').replace(/(\d{4})-(\d{2})-(\d{2})/g, (_, y, m, d) => d + '/' + m + '/' + y);
    },

    // ---- reports (31/10/2026) ---------------------------------------------
    rpLoading: true,
    // From the first month anything was verified: the empty year before
    // the tool was installed says nothing.
    rpMonths() {
      const ms = (this.trends && this.trends.Months) || [];
      const first = ms.findIndex(m => m.Verifications > 0);
      return first < 0 ? ms.slice(-1) : ms.slice(first);
    },
    rpTone(m) {
      if (!m.Verifications || m.CoveragePct == null) return 'none';
      if (m.CoveragePct >= 95 && !m.Failed) return 'ok';
      return m.CoveragePct >= 75 ? 'warn' : 'crit';
    },
    rpMonthName(k) {
      return k ? new Date(k + '-01T12:00:00').toLocaleString('en-GB', { month: 'long', year: 'numeric' }) : '';
    },
    rvOpen: false,
    rvDl: false,
    // The next monthly e-mail's subject, as it will read: last month's
    // figures in the operator's template (or the default).
    rpSubjectPreview(tpl) {
      const d = new Date(), prev = new Date(d.getFullYear(), d.getMonth() - 1, 1);
      return this.rpSubjectFor(prev.getFullYear() + '-' + String(prev.getMonth() + 1).padStart(2, '0'), tpl);
    },
    rpSubjectFor(k, tpl) {
      const t = ((tpl === undefined ? this.reportAuto.subject : tpl) || '').trim() || this.reportAuto.defaultSubject || '';
      const m = this.trendMonth(k) || {};
      return t.replace(/\{month\}/g, this.rpMonthName(k)).replace(/\{coverage\}/g, m.CoveragePct != null ? m.CoveragePct : 0)
        .replace(/\{proven\}/g, m.MachinesProven || 0).replace(/\{eligible\}/g, (this.trends && this.trends.Universe) || 0).replace(/\{failed\}/g, m.Failed || 0);
    },
    // Back and forward through the months that have a report.
    rpCanStep(n) {
      const ms = this.rpMonths(), i = ms.findIndex(m => m.Month === this.reportMonth);
      return i >= 0 && i + n >= 0 && i + n < ms.length;
    },
    rpStep(n) {
      const ms = this.rpMonths(), i = ms.findIndex(m => m.Month === this.reportMonth);
      if (this.rpCanStep(n)) this.reportMonth = ms[i + n].Month;
    },
    rpIsCurrent() {
      const d = new Date();
      return this.reportMonth === d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0');
    },
    rpStatusText() {
      if (!this.rpIsCurrent()) return 'Complete month';
      const d = new Date(), last = new Date(d.getFullYear(), d.getMonth() + 1, 0).getDate(), left = last - d.getDate();
      return left ? 'In progress · ' + this.plural(left, 'day') + ' to go' : 'In progress · last day';
    },
    rpPreviewSrc() { return this.reportMonth ? '/api/report/compliance?embed=1&month=' + encodeURIComponent(this.reportMonth) : 'about:blank'; },
    // The report is read in place, so the frame takes the document's own
    // height and the page scrolls, not a box inside it.
    rpHeight: 1200,
    rpFit(ev) {
      this.rpLoading = false;
      try {
        const doc = ev.target.contentDocument;
        if (!doc || !doc.body) return;
        // The body's own height, not the document's: that one never shrinks
        // below the frame. Followed, so a wider or narrower window fits again.
        const fit = () => { this.rpHeight = Math.max(600, Math.ceil(doc.body.getBoundingClientRect().height)); };
        fit();
        if (this._rpObs) this._rpObs.disconnect();
        this._rpObs = new ResizeObserver(fit);
        this._rpObs.observe(doc.body);
      } catch (_) {}
    },
    rpSendTip() {
      if (!this.reportAuto.smtp) return 'E-mail is not set up\nSet it up in Settings > Notifications.';
      return 'E-mail this report\nChoose who gets it and the subject before it goes.';
    },
    // The chosen day and time, as numbers.
    rpSend() {
      const a = this.reportAuto || {}, m = /^(\d{1,2}):(\d{2})$/.exec(a.sendTime || '08:00') || [0, '8', '00'];
      return { day: Math.min(28, Math.max(1, Number(a.sendDay) || 1)), h: +m[1], mi: +m[2] };
    },
    // ---- pictures of the lab copies (24/11/2026) ----------------------------
    // run_vm.screen_file names the picture; the server hands it out by the
    // verification's id. A list of pictures opens in one viewer, with arrows.
    shotView: { open: false, items: [], i: 0 },
    shotUse: null,
    shotSrc(v) {
      const id = v.run_vm_id || v.id;
      return '/api/runvm/' + id + '/screen?f=' + encodeURIComponent(v.screen_file || '') + '&u=' + encodeURIComponent(v.screen_utc || '');
    },
    shotKindWord(v) {
      return ({ ready: v.ping !== 'Disabled' ? 'after the ping answered' : (v.heartbeat !== 'Disabled' ? 'after the heartbeat answered' : 'after it had started'), boot: 'when the heartbeat answered', fail: 'after a test failed', stuck: 'no heartbeat yet' })[v.screen_kind] || '';
    },
    shotItem(v, name) {
      // Shown large with its band (screens.label); the flag keeps the browser from showing the other one from its cache.
      return { id: v.run_vm_id || v.id, src: this.shotSrc(v) + '&l=' + (this.settings['screens.label'] === false ? 0 : 1), name: name || v.vm_name || '',
               line: [v.screen_utc ? this.fmtDate(v.screen_utc) : '', v.lab_name || '', this.shotKindWord(v)].filter(Boolean).join(' \u00b7 ') };
    },
    shotsInRun() { return !!(this.runDetail && (this.runDetail.vms || []).some(v => v.screen_file)); },
    runShots() {
      const d = this.runDetail;
      if (!d) return [];
      return this.tRows('runVms', d.vms || [], ['vm_name', 'result', 'lab_name']).filter(v => v.screen_file).map(v => this.shotItem(v));
    },
    vdShots() {
      const d = this.vmDetail;
      if (!d || !d.vm) return [];
      return (d.history || []).filter(h => h.screen_file).map(h => Object.assign(this.shotItem(h, d.vm.name), { row: h }));
    },
    vdLastShot() { const s = this.vdShots(); return s.length ? s[0].row : null; },
    openShots(items, id) {
      if (!items || !items.length) return;
      const i = Math.max(0, items.findIndex(x => x.id === id));
      this.shotView = { open: true, items, i };
    },
    shotCur() { const v = this.shotView; return v.open && v.items.length ? v.items[v.i] : null; },
    shotStep(d) {
      const v = this.shotView, n = v.items.length;
      if (n > 1) v.i = (v.i + d + n) % n;
    },
    // Pictures of passed verifications: 'last:N' or 'days:N' ('last', 'last3'
    // and 'all90' are from before 24/11/2026).
    _shotKeepWas: { last: 3, days: 30 },
    shotKeep() {
      const raw = String(this.settings['screens.keepPassed'] || 'last:1'), v = ({ last: 'last:1', last3: 'last:3', all90: 'days:90' })[raw] || raw;
      const m = /^(last|days):(\d+)$/.exec(v);
      return m ? { m: m[1], n: +m[2] } : { m: 'last', n: 1 };
    },
    shotKeepMax() { return this.shotKeep().m === 'days' ? 3650 : 100; },
    shotKeepMode(m) {
      const k = this.shotKeep(); if (k.m === m) return;
      this._shotKeepWas = Object.assign({}, this._shotKeepWas, { [k.m]: k.n });
      this.settings['screens.keepPassed'] = m + ':' + this._shotKeepWas[m];
    },
    shotKeepN(n) {
      if (String(n).trim() === '') return; n = Math.round(+n); if (!isFinite(n)) return;
      this.settings['screens.keepPassed'] = this.shotKeep().m + ':' + Math.max(1, Math.min(this.shotKeepMax(), n));
    },
    shotFailN(n) {
      if (String(n).trim() === '') return; n = Math.round(+n); if (!isFinite(n)) return;
      this.settings['screens.keepFailedDays'] = Math.max(1, Math.min(3650, n));
    },
    async loadShotUse() {
      try { this.shotUse = await this.api('/api/screens/usage', { quiet: true }); } catch (_) { this.shotUse = null; }
    },
    shotUsePct() {
      const u = this.shotUse, max = (+this.settings['screens.maxMB'] || 500) * 1048576;
      return u ? Math.min(100, Math.max(u.Bytes ? 1 : 0, Math.round(u.Bytes * 100 / max))) : 0;
    },
    // The seconds a copy runs after its ping: Veeam's application
    // initialization time, or the wait chosen here when that is longer.
    shotHold() {
      const s = this.settings || {};
      return Math.max(+s['screens.holdSec'] || 0, +s['test.appInitTimeoutSec'] || 0);
    },
    shotHoldGrow() { return 1 + Math.min(4, this.shotHold() / 30); },
    shotUseText() {
      const u = this.shotUse;
      if (!u) return '';
      if (!u.Files) return 'No pictures yet.';
      return (u.Bytes < 1048576 ? Math.max(1, Math.round(u.Bytes / 1024)) + ' KB' : (u.Bytes / 1048576).toFixed(u.Bytes < 10485760 ? 1 : 0) + ' MB') +
             ' used \u00b7 ' + this.plural(u.Files, 'picture');
    },
    // More often in History (23/11/2026): what was true when the run drew the
    // machine (run_vm.test_frequency, freq_part, freq_parts, freq_extra).
    // Rows from before it was recorded carry nothing and show nothing.
    moLine(v) {
      if (!v || v.test_frequency !== 'often') return '';
      const n = +v.freq_parts || 0, k = +v.freq_part || 0;
      if (n < 2 || k < 1) return '';
      // A machine that was drawn and not verified (skipped, not verified) was no check.
      if (v.result && !/^(Success|Warning|Failed)$/.test(v.result)) return '';
      if (+v.freq_extra) return 'extra check, the ' + this.rpOrdinal(k) + ' was already done';
      return this.rpOrdinal(k) + ' of ' + n + ' checks this cycle';
    },
    // The same in one phrase, for the run's CSV and PDF: the words of the
    // server's CSV (Export-SbaRunCsv).
    moWord(v) {
      if (!v || !v.test_frequency) return '';
      if (v.test_frequency !== 'often') return 'Standard';
      const l = this.moLine(v);
      return 'More often' + (l ? ', ' + l : '');
    },
    moTagTip(v) {
      const n = +v.freq_parts || 0;
      if (n < 2) return 'More often: this cycle was too short to split, so it was checked like Standard';
      return 'More often: checked ' + n + ' times a cycle instead of once, once in each ' + (n === 2 ? 'half' : 'part') + ' of the cycle';
    },
    moRunTip(r) {
      const n = +r.often_n || 0;
      return n + ' of the ' + (r.selected || 0) + ' machines ' + (n === 1 ? 'was' : 'were') + ' More often';
    },
    rpOrdinal(n) { const v = n % 100; return n + ((v >= 11 && v <= 13) ? 'th' : ({ 1: 'st', 2: 'nd', 3: 'rd' })[n % 10] || 'th'); },
    // "the 1st of each month at 08:00"
    rpWhenText(day, time) {
      const s = this.rpSend(), d = day || s.day, t = time || (String(s.h).padStart(2, '0') + ':' + String(s.mi).padStart(2, '0'));
      return 'the ' + this.rpOrdinal(d) + ' of each month at ' + t;
    },
    rpAutoText() {
      const a = this.reportAuto, S = this.rpSend();
      const now = new Date(), y = now.getFullYear(), mo = now.getMonth();
      const thisDue = new Date(y, mo, S.day, S.h, S.mi), nextDue = new Date(y, mo + 1, S.day, S.h, S.mi);
      const nameOf = (yy, mm) => new Date(yy, mm, 1).toLocaleString('en-GB', { month: 'long', year: 'numeric' });
      const pk = new Date(y, mo - 1, 1), prevKey = pk.getFullYear() + '-' + String(pk.getMonth() + 1).padStart(2, '0');
      const hm = d => String(d.getHours()).padStart(2, '0') + ':' + String(d.getMinutes()).padStart(2, '0');
      const sent = a.lastSent ? 'Last sent: ' + new Date(a.lastSent + '-01T12:00:00').toLocaleString('en-GB', { month: 'long', year: 'numeric' }) + '.' : '';
      if (!a.enabled) return 'Off. Turned on, each finished month goes out on ' + this.rpWhenText() + '.';
      if (now < thisDue) return nameOf(y, mo - 1) + ' goes out on ' + this.fmtDay(thisDue) + ' at ' + hm(thisDue) + '.' + (sent ? ' ' + sent : '');
      if (a.lastSent !== prevKey) return nameOf(y, mo - 1) + ' is being sent.' + (sent ? ' ' + sent : '');
      return nameOf(y, mo) + ' goes out on ' + this.fmtDay(nextDue) + ' at ' + hm(nextDue) + '.' + (sent ? ' ' + sent : '');
    },

    // Oldest on the left, so the chart reads as time does.
    dashRuns() {
      return ((this.summary && this.summary.runs) || []).filter(r => r.status !== 'planned').slice(0, 14).reverse();
    },
    dashBarPct(r) {
      const max = Math.max(1, ...this.dashRuns().map(x => x.selected || 0));
      return Math.max(6, Math.round(((r.selected || 0) / max) * 100));
    },
    dashBarTitle(r) {
      return this.fmtDay(r.run_date) + ' · ' + (r.selected || 0) + ' selected: ' + (r.passed || 0) + ' passed, ' +
             (r.warned || 0) + ' warning, ' + (r.failed || 0) + ' failed' + (r.skipped ? ', ' + r.skipped + ' skipped' : '') +
             (r.status === 'running' ? ' (running)' : '');
    },
    dashRunsLine() {
      const rs = this.dashRuns();
      if (!rs.length) return 'Nothing has run yet';
      const done = rs.reduce((a, r) => a + (r.passed || 0) + (r.warned || 0) + (r.failed || 0), 0);
      const ok = rs.reduce((a, r) => a + (r.passed || 0), 0);
      return this.plural(rs.length, 'run') + ' · ' + (done ? Math.round(ok / done * 100) : 0) + '% of tested machines passed';
    },

    bytes(n) {
      if (n === null || n === undefined || n <= 0) return '-';
      const u = ['B', 'KB', 'MB', 'GB', 'TB', 'PB'];
      let b = Number(n), i = 0;
      while (b >= 1024 && i < u.length - 1) { b /= 1024; i++; }
      return (b < 10 ? b.toFixed(1) : Math.round(b)) + ' ' + u[i];
    },

    mib(m) {
      if (!m) return '-';
      return m >= 1024 ? (m / 1024).toFixed(m % 1024 === 0 ? 0 : 1) + ' GiB' : m + ' MiB';
    },

    // Every date on screen is DD/MM/YYYY and every time 24-hour HH:mm, set
    // here rather than left to the browser's locale -- which on this server
    // gave "9/28/2026, 3:16:29 PM" beside run dates printed 2026-09-28.
    // Machine-facing values (API parameters, CSV exports, the database)
    // stay ISO; see isoDate.
    toDate(d) {
      if (d instanceof Date) return d;
      if (typeof d === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(d)) {
        // A calendar day, not an instant: parsed as local midnight, so it
        // cannot slide to the day before on a server west of UTC.
        const [y, m, dd] = d.split('-').map(Number);
        return new Date(y, m - 1, dd);
      }
      return new Date(d);
    },
    fmtDay(d) {
      if (!d) return '';
      const dt = this.toDate(d);
      if (isNaN(dt)) return String(d);
      const p = n => String(n).padStart(2, '0');
      return p(dt.getDate()) + '/' + p(dt.getMonth() + 1) + '/' + dt.getFullYear();
    },
    fmtDate(d) {
      if (!d) return '-';
      const dt = this.toDate(d);
      if (isNaN(dt)) return String(d);
      return this.fmtDay(dt) + ' ' + this.fmtTime(dt);
    },
    fmtTime(d) {
      if (!d) return '-';
      const dt = this.toDate(d);
      if (isNaN(dt)) return String(d);
      return String(dt.getHours()).padStart(2, '0') + ':' + String(dt.getMinutes()).padStart(2, '0');
    },
    // The rotation period in words: "01/09/2026 – 30/09/2026" or "September 2026".
    periodText(label) {
      const s = String(label || '');
      const m = s.match(/^rolling-(\d{4}-\d{2}-\d{2})$/);
      if (m) return 'since ' + this.fmtDay(m[1]);
      if (/^\d{4}-\d{2}$/.test(s)) {
        const [y, mo] = s.split('-').map(Number);
        return new Date(y, mo - 1, 1).toLocaleString('en-GB', { month: 'long', year: 'numeric' });
      }
      return s;
    },


    // Veeam's own enum leaks two camelCase members into the results table.
    // Success, Failed, Warning and Disabled are ordinary words and stay.
    // A history row's three tests as letters for the drawer's table.
    vhTests(h) {
      const one = (L, name, r) => ({ L: L, title: name + ': ' + this.testLabel(r),
        cls: ({ Success: 'ok', Succeeded: 'ok', Warning: 'warn', Failed: 'crit' })[r] || 'off' });
      return [one('H', 'Heartbeat', h.heartbeat), one('P', 'Ping', h.ping), one('A', 'Application test', h.test_script)];
    },
    // Passed with every test off: it started, and no more than that was shown
    // (Test-SbaBootOnlyRow; decided 24/11/2026).
    bootOnly(v) {
      if (!v || !['Success', 'Warning'].includes(v.result) || v.heartbeat !== 'Disabled' || v.ping !== 'Disabled') return false;
      return ['test_script', 'validation', 'virus_scan', 'yara_scan'].every(k => !v[k] || v[k] === 'Disabled');
    },
    bootOnlyTip: 'Every test is off, so the run only showed that it starts. It counts as verified.',
    resultWord(v) { return this.bootOnly(v) ? 'Booted only' : this.testLabel(v.result || v.state); },
    resultBadge(v) { return this.bootOnly(v) ? 'info' : this.resBadge(v.result); },
    testLabel(r) {
      if (!r) return '-';
      return ({ NotRunning: 'not run', InProgress: 'running', NotVerified: 'not verified' })[r] || r;
    },

    // ---- the next run, summarised ----------------------------------------

    // Labs run in parallel, so the run is as long as its busiest lab. The
    // total would be the wrong number and a reassuring one.
    nextRunMinutes() {
      const labs = (this.nextRun && this.nextRun.Labs) || [];
      return labs.reduce((m, l) => Math.max(m, l.EstimatedMinutes || 0), 0);
    },
    nextRunLabs() {
      return ((this.nextRun && this.nextRun.Labs) || []).filter(l => l.VmCount > 0);
    },
    nextRunMachines(labId) {
      return ((this.nextRun && this.nextRun.Assignments) || [])
        .filter(a => a.LabId === labId).map(a => a.Name).join(', ');
    },
    // "today at 14:00" reads better than a full timestamp for something due
    // within the day, which is the normal case.
    // Milliseconds until the scheduled task fires, or null when nothing is
    // scheduled. Reads this.tick so Alpine re-renders it every second.
    // The Next run card's clock (20/11/2026): the hands stand at the time
    // the schedule is set to, with that time in a window on the face; within
    // twelve hours the wait from now to it is a filled slice.
    dbClock() {
      const t = this.summary && this.summary.task, ms = this.nextRunIn();
      const on = !!(t && t.Enabled && t.NextRunTime);
      const at = on ? new Date(t.NextRunTime) : null;
      const out = { on, hour: 0, min: 0, digits: on ? this.fmtTime(t.NextRunTime) : '--:--', slice: '', h12: 0, tx: 50, ty: 50 };
      if (!on || isNaN(at)) return Object.assign(out, { on: false });
      out.hour = ((at.getHours() % 12) + at.getMinutes() / 60) * 30;
      out.min = at.getMinutes() * 6;
      // The hour it starts in, on its tile (14:40 -> 2).
      out.h12 = (Math.floor(out.hour / 30 + 1e-9) % 12) || 12;
      const rt = (out.h12 * 30 - 90) * Math.PI / 180;
      out.tx = +(50 + 36.5 * Math.cos(rt)).toFixed(2); out.ty = +(50 + 36.5 * Math.sin(rt)).toFixed(2);
      // The wait as an arc along the edge, from now to the run (23/11/2026).
      if (ms !== null && ms > 0 && ms <= 12 * 3600000) {
        const now = new Date(this.tick || Date.now()), from = ((now.getHours() % 12) + now.getMinutes() / 60 + now.getSeconds() / 3600) * 30;
        const p = a => { const rad = (a - 90) * Math.PI / 180; return (50 + 44 * Math.cos(rad)).toFixed(2) + ' ' + (50 + 44 * Math.sin(rad)).toFixed(2); };
        const sweep = Math.min(359.9, ms / 3600000 * 30);
        out.slice = 'M' + p(from) + ' A44 44 0 ' + (sweep > 180 ? 1 : 0) + ' 1 ' + p(from + sweep);
      }
      return out;
    },
    nextRunIn() {
      const t = this.summary && this.summary.task;
      if (!t || !t.NextRunTime || !t.Enabled) return null;
      const at = new Date(t.NextRunTime).getTime();
      if (isNaN(at)) return null;
      return at - (this.tick || Date.now());
    },









    nextRunWhen() {
      const t = this.summary && this.summary.task;
      if (!t || !t.NextRunTime) return 'not scheduled';
      const dt = new Date(t.NextRunTime);
      if (isNaN(dt)) return 'not scheduled';
      const hhmm = this.fmtTime(dt);
      const days = Math.round((dt.setHours(0, 0, 0, 0) - new Date().setHours(0, 0, 0, 0)) / 86400000);
      if (days === 0) return 'today at ' + hhmm;
      if (days === 1) return 'tomorrow at ' + hhmm;
      return this.fmtDay(new Date(t.NextRunTime)) + ' at ' + hhmm;
    },


    // ---- one machine's verification record, as facts rather than rows ----
    //
    // The history table answered "what happened" and nothing else. These
    // answer the questions an operator actually opens a machine to ask: is it
    // reliable, is it getting slower, and which test is the one that keeps
    // failing. All derived in the browser from the rows already fetched --
    // no extra endpoint, and nothing to keep in step with the server.

    // Rows that reached a real verdict. Skipped and NotRunning rows are
    // history but not evidence, and averaging them in would flatter or
    // punish the machine for something that never ran.
    vmVerdicts() {
      const h = (this.vmDetail && this.vmDetail.history) || [];
      return h.filter(x => ['Success', 'Warning', 'Failed'].includes(x.result));
    },

    vmStats() {
      const real = this.vmVerdicts();
      const all  = (this.vmDetail && this.vmDetail.history) || [];
      const pass = real.filter(x => x.result === 'Success').length;

      // Consecutive identical outcomes counting back from the newest. "Failed
      // 4 times running" and "failed once in twenty" need different answers
      // from a person, and a pass rate alone cannot tell them apart.
      let streak = 0, kind = null;
      for (const x of real) {
        const k = x.result === 'Success' ? 'pass' : 'fail';
        if (kind === null) { kind = k; streak = 1; }
        else if (kind === k) { streak++; }
        else break;
      }

      const durs = real.map(x => x.duration_sec).filter(d => d > 0);
      return {
        total:   real.length,
        pass:    pass,
        failed:  real.filter(x => x.result === 'Failed').length,
        rate:    real.length ? Math.round((pass / real.length) * 100) : null,
        streak:  streak,
        kind:    kind,
        avgSec:  durs.length ? Math.round(durs.reduce((a, b) => a + b, 0) / durs.length) : null,
        maxSec:  durs.length ? Math.max(...durs) : null,
        last:    real[0] || null,
        notRun:  all.length - real.length
      };
    },

    // "3 days ago" beats a timestamp for the one question this answers: is
    // this machine's evidence current, or from before the last change to it.
    vmAgo(d) {
      if (!d) return 'never';
      const dt = new Date(d);
      if (isNaN(dt)) return String(d);
      const days = Math.floor((Date.now() - dt.getTime()) / 86400000);
      if (days <= 0) return 'today';
      if (days === 1) return 'yesterday';
      if (days < 30) return days + ' days ago';
      const months = Math.round(days / 30);
      return months + (months === 1 ? ' month ago' : ' months ago');
    },

    // Oldest on the left, newest on the right, because that is the direction
    // people read a trend in. Capped so the strip stays one glance wide.
    vmTimeline(max) {
      const h = (this.vmDetail && this.vmDetail.history) || [];
      return h.slice(0, max || 40).reverse();
    },
    vmTileTone(h) {
      return ({ Success: 'ok', Warning: 'warn', Failed: 'crit', NotVerified: 'nv' })[h.result] || 'idle';
    },

    // ---- the machine's record, redesigned 07/11/2026 ---------------------
    // The verdict's one line: when, where and how long the last verdict took.
    vdHeroLine(v) {
      const st = this.vmStats(), last = st.last;
      if (!last) {
        if (!v.restorable) return 'No restore point a lab can boot';
        if (v.blocked_reason) return 'Not verified yet: ' + v.blocked_reason;
        return v.is_excluded ? 'Not verified: set to Don\'t verify' : 'Not verified yet; it is in the rotation';
      }
      // The heading above already says when; this says where and how long.
      return [last.lab_name, last.duration_sec ? this.fmtDuration(last.duration_sec) : '',
              last.restore_point_utc ? 'restore point ' + this.fmtDate(last.restore_point_utc) : '']
        .filter(Boolean).join(' · ');
    },
    // The last verdict's error, when it failed or warned.
    vdHeroErr() {
      const last = this.vmStats().last;
      if (!last || last.result === 'Success' || !last.error_message) return null;
      return { msg: last.error_message, run: last.run_id, warn: last.result === 'Warning' };
    },
    // ---- what the record proves (08/11/2026) ------------------------------
    // The drawer used to show the same runs three times (squares, duration
    // bars, table) and leave the reading to the person. These turn the record
    // into answers: how old is the newest backup we KNOW boots, how long does
    // it take to come up, and what in the history deserves a look.
    vdPasses() {
      return ((this.vmDetail && this.vmDetail.history) || []).filter(x => x.result === 'Success' || x.result === 'Warning');
    },
    vdMedian(a) {
      if (!a.length) return null;
      const s = [...a].sort((x, y) => x - y), m = s.length >> 1;
      return s.length % 2 ? s[m] : Math.round((s[m - 1] + s[m]) / 2);
    },
    // "26 hours" up to two days, then days, then months.
    vdAge(utc) {
      const h = (Date.now() - this.toDate(utc).getTime()) / 3600000;
      if (!(h >= 0)) return { n: '—', u: '' };
      if (h < 1) return { n: '<1', u: 'hour' };
      if (h < 48) return { n: String(Math.floor(h)), u: Math.floor(h) === 1 ? 'hour' : 'hours' };
      const d = Math.floor(h / 24);
      if (d < 60) return { n: String(d), u: 'days' };
      return { n: String(Math.round(d / 30)), u: 'months' };
    },
    // The machine's facts at the top of its record, one line each; the rest of
    // each is its tip.
    vdFacts(d) {
      const v = d && d.vm; if (!v) return [];
      const deps = String(v.depends_on || '').split(',').filter(Boolean).join(', '), pl = d.place, pw = this.vdPower(v), tags = this.vdTags(v), dir = this.vdFolder(v);
      return [
        { k: 'Backup job', v: v.backup_job_name || '\u2014', tip: v.backup_job_name || '' },
        { k: 'Restore points', v: v.restorable ? v.restore_points + ' \u00b7 newest ' + this.fmtDate(v.latest_rp_utc) : 'None a lab can boot', tone: v.restorable ? '' : 'warn', tip: v.restorable ? '' : (v.restorable_reason || '') },
        { k: 'Repository', v: v.repository_name || '\u2014', tip: v.repository_name || '' },
        { k: 'Next run', v: pl ? (pl.ok ? pl.lab : 'No lab can test it now') : '\u2014', tone: pl && !pl.ok ? 'crit' : '', tip: pl ? pl.why : '' },
        { k: 'Machine', v: (v.cpu_count ?? '?') + ' vCPU \u00b7 ' + (v.memory_mib ? this.mib(v.memory_mib) : '?') + ' \u00b7 ' + this.bytes(v.provisioned_bytes), tip: [pw, dir ? 'Folder ' + dir : '', tags ? 'Tags ' + tags : ''].filter(Boolean).join('\n') },
        { k: 'Tests', tests: true, tip: deps ? 'Started with ' + deps : '' }
      ];
    },
    // The three figures under the verdict.
    vdTiles() {
      const pass = this.vdPasses(), st = this.vmStats();
      const lp = pass.find(x => x.restore_point_utc);
      const tiles = [];
      if (lp) {
        const a = this.vdAge(lp.restore_point_utc), hrs = (Date.now() - this.toDate(lp.restore_point_utc).getTime()) / 3600000;
        tiles.push({ k: 'Newest verified backup', n: a.n, u: a.u + ' old', s: 'Restore point ' + this.fmtDate(lp.restore_point_utc),
                     tone: hrs > 24 * 14 ? 'crit' : hrs > 24 * 3 ? 'warn' : '',
                     tip: 'If this machine were lost now, this is the newest backup that has been booted and tested' });
      } else {
        tiles.push({ k: 'Newest verified backup', n: 'None', u: '', s: 'No restore point has passed yet', tone: 'crit' });
      }
      const durs = pass.map(x => x.duration_sec).filter(d => d > 0), md = this.vdMedian(durs);
      tiles.push({ k: 'Booted and tested in', n: md ? this.fmtDuration(md) : '—', u: '',
                   s: md ? (durs.length === 1 ? 'one timed pass' : 'typical of ' + durs.length + ' passes') : 'No timed pass yet',
                   tip: 'From the start of the lab session to the last test passing: a measured recovery time' });
      // A warning booted and answered, so it counts with the passes here.
      const real = this.vmVerdicts();
      if (real.length) {
        const ok = x => x.result !== 'Failed', p = ok(real[0]);
        let n = 0; while (n < real.length && ok(real[n]) === p) n++;
        st.streak = n;
        tiles.push({ k: 'Streak', n: String(st.streak), u: p ? (st.streak === 1 ? 'pass' : 'passes in a row') : (st.streak === 1 ? 'failure' : 'failures in a row'),
                     s: real.filter(ok).length + ' of ' + real.length + ' verdicts passed', tone: p ? '' : 'crit' });
      } else {
        tiles.push({ k: 'Verdicts', n: '0', u: '', s: 'Not verified yet' });
      }
      return tiles;
    },
    // What the history says that a person would otherwise have to work out:
    // only the lines that apply, most important first, at most five.
    vdNotes() {
      if (!this.vmDetail) return [];
      const v = this.vmDetail.vm, h = this.vmDetail.history || [], pass = this.vdPasses();
      const real = h.filter(x => ['Success', 'Warning', 'Failed'].includes(x.result));
      const out = [];
      const lp = pass.find(x => x.restore_point_utc);
      // The same error over and over is one problem, not several.
      const fails = real.filter(x => x.result === 'Failed' && x.error_message);
      if (fails.length >= 2) {
        const c = {}; fails.forEach(x => { c[x.error_message] = (c[x.error_message] || 0) + 1; });
        const [msg, n] = Object.entries(c).sort((a, b) => b[1] - a[1])[0];
        if (n >= 2) out.push({ tone: 'crit', t: 'Same error in ' + n + ' failures: ' + msg, run: fails.find(x => x.error_message === msg).run_id });
      }
      // The test that lets it down.
      const fields = [['heartbeat', 'Heartbeat'], ['ping', 'Ping'], ['test_script', 'Application test'],
                      ['validation', 'Disk integrity'], ['virus_scan', 'Malware scan'], ['yara_scan', 'YARA scan']];
      let weak = null;
      for (const [f, label] of fields) {
        const ran = h.filter(x => x[f] && x[f] !== 'Disabled' && x[f] !== 'NotRunning');
        const bad = ran.filter(x => x[f] === 'Failed');
        if (bad.length && (!weak || bad.length > weak.bad.length)) weak = { label, ran, bad, f };
      }
      if (weak) out.push({ tone: real[0] && real[0][weak.f] === 'Failed' ? 'crit' : 'warn',
                           t: weak.label + ' failed in ' + weak.bad.length + ' of ' + weak.ran.length + ' runs, last on ' + this.fmtDay(weak.bad[0].run_date),
                           run: weak.bad[0].run_id });
      // Back on its feet.
      if (real.length && real[0].result !== 'Failed') {
        const i = real.findIndex(x => x.result === 'Failed');
        if (i > 0) {
          let n = 0; for (let k = i; k < real.length && real[k].result === 'Failed'; k++) n++;
          out.push({ tone: 'ok', t: 'Passing again since ' + this.fmtDay(real[i - 1].run_date) + ', after ' + (n === 1 ? 'one failure' : n + ' failures in a row') });
        }
      }
      // Slower than it usually is: often the first sign of a storage or lab problem.
      const pd = pass.filter(x => x.duration_sec > 0);
      if (pd.length >= 3) {
        const last = pd[0].duration_sec, usual = this.vdMedian(pd.slice(1).map(x => x.duration_sec));
        if (usual && last >= usual * 1.5 && last - usual >= 60)
          out.push({ tone: 'warn', t: 'Last pass took ' + (last / usual).toFixed(1) + '× its usual time (' + this.fmtDuration(last) + ' against ' + this.fmtDuration(usual) + ')', run: pd[0].run_id });
        else if (usual && last <= usual / 1.5 && usual - last >= 60)
          out.push({ tone: 'ok', t: 'Last pass was quicker than usual (' + this.fmtDuration(last) + ' against ' + this.fmtDuration(usual) + ')' });
      }
      // A newer backup than the one verified.
      if (lp && v.latest_rp_utc && this.toDate(v.latest_rp_utc) - this.toDate(lp.restore_point_utc) > 60000)
        out.push({ tone: '', t: 'Newer backup from ' + this.fmtDate(v.latest_rp_utc) + ' not verified yet' });
      // Breadth of the proof.
      const rps = new Set(pass.map(x => x.restore_point_utc).filter(Boolean));
      if (rps.size >= 2) out.push({ tone: 'ok', t: rps.size + ' different restore points verified since ' + this.fmtDay(pass[pass.length - 1].run_date) });
      const labs = [...new Set(pass.map(x => x.lab_name).filter(Boolean))];
      if (labs.length >= 2) out.push({ tone: 'ok', t: 'Passed in ' + labs.length + ' labs: ' + labs.join(', ') });
      // How often it gets its turn.
      const days = [...new Set(real.map(x => x.run_date))];
      if (days.length >= 3) {
        const span = (this.toDate(days[0]) - this.toDate(days[days.length - 1])) / 86400000;
        const gap = Math.round(span / (days.length - 1));
        if (gap >= 1) out.push({ tone: '', t: 'Verified every ' + (gap === 1 ? 'day' : gap + ' days') + ' on average' });
      }
      if (this.vmDetail.place && !this.vmDetail.place.ok)
        out.unshift({ tone: 'crit', t: 'No lab can test it now' + (this.vmDetail.place.why ? ': ' + this.vmPlaceWhy(this.vmDetail.place) : '') });
      return out.slice(0, 5);
    },
    // Every run as a bar, oldest to newest: colour is the result, height the
    // time it took. One chart where there were two (squares and durations).
    // A run far longer than usual is cut at four times the typical time and
    // marked, so one 70-minute night does not flatten every other bar.
    vdBarsMax: 30,
    vdBars() {
      const runs = this.vmTimeline(this.vdBarsMax);
      const durs = runs.map(x => x.duration_sec).filter(d => d > 0);
      // The dashed line is the same typical time as the figure above it.
      const md = this.vdMedian(this.vdPasses().map(x => x.duration_sec).filter(d => d > 0)) || this.vdMedian(durs) || 0, top = Math.max(0, ...durs);
      const cap = md ? Math.min(top, md * 4) : top;
      const all = ((this.vmDetail && this.vmDetail.history) || []).length;
      return {
        bars: runs.map(x => {
          const d = x.duration_sec || 0;
          return { tone: this.vmTileTone(x), run: x.run_id, cut: cap && d > cap,
                   pct: d && cap ? Math.max(10, Math.min(100, Math.round(d * 100 / cap))) : 5,
                   tip: this.fmtDay(x.run_date) + ' · ' + (this.bootOnly(x) ? 'Booted only' : this.vdResult(x.result).t) + (d ? ' · ' + this.fmtDuration(d) : '') +
                        (x.lab_name ? '\n' + x.lab_name : '') + (x.error_message ? '\n' + x.error_message : '') };
        }),
        mid: md && cap ? Math.round(md * 100 / cap) : null,
        md: md,
        first: runs.length ? this.fmtDay(runs[0].run_date) : '',
        title: 'Last ' + runs.length + (all > runs.length ? ' of ' + (all >= 200 ? '200+' : all) : '') + (runs.length === 1 ? ' run' : ' runs')
      };
    },
    // A run's result as a word and a tone, in the tool's words.
    vdResult(r) {
      return ({ Success: { t: 'Passed', k: 'ok' }, Warning: { t: 'Warning', k: 'warn' }, Failed: { t: 'Failed', k: 'crit' },
                NotVerified: { t: 'Not verified', k: 'nv' }, Skipped: { t: 'Skipped', k: 'idle' } })[r] || { t: this.testLabel(r), k: 'idle' };
    },
    // The record's history, a day with several runs as one row that opens
    // into them -- as on the History page -- while it is in date order.
    vhOpen: {},
    vhItems() {
      const h = this.vmDetail ? this.vmDetail.history : [];
      const rows = this.tRows('vmHist', h, ['run_date', 'result', 'lab_name']);
      if (this.tbl.vmHist.sort !== 'run_date') return rows.map(r => ({ key: 'r' + r.run_vm_id, r }));
      const out = [];
      for (let i = 0; i < rows.length;) {
        const d = rows[i].run_date;
        let k = i; while (k < rows.length && rows[k].run_date === d) k++;
        const day = rows.slice(i, k);
        if (day.length === 1) { out.push({ key: 'r' + day[0].run_vm_id, r: day[0] }); i = k; continue; }
        const lead = day.find(x => ['Success', 'Warning', 'Failed'].includes(x.result)) || day[0];
        const labs = [...new Set(day.map(x => x.lab_name).filter(Boolean))];
        const secs = day.reduce((a, x) => a + (x.duration_sec || 0), 0);
        out.push({ key: 'd' + d, day: true, date: d, runs: day, r: lead,
                   lab: labs.length > 1 ? labs.length + ' labs' : (labs[0] || '-'),
                   dur: secs ? Math.floor(secs / 60) + 'm ' + (secs % 60) + 's' : '-' });
        if (this.vhOpen[d]) for (const x of day) out.push({ key: 'r' + x.run_vm_id, r: x, child: true });
        i = k;
      }
      return out;
    },
    vdFolder(v) {
      try { const f = JSON.parse(v.vc_folder || '[]'); return Array.isArray(f) ? f.join(' / ') : ''; } catch (_) { return ''; }
    },
    vdTags(v) {
      // f: set on a folder, cluster, host or datacenter above it (09/11/2026).
      try { const t = JSON.parse(v.vc_tags || '[]'); return Array.isArray(t) ? t.map(x => x.c + ': ' + x.t + (x.f ? ' (from ' + x.f + ')' : '')).join(', ') : ''; } catch (_) { return ''; }
    },
    vdPower(v) {
      const p = { POWERED_ON: 'Powered on', POWERED_OFF: 'Powered off', SUSPENDED: 'Suspended' }[v.power_state] || '';
      return p + (p && this.vmtNoNet(v) ? ' · tested without network' : '');
    },
    // The run dock's own size, set by dragging its upper-left corner and
    // kept for this browser (07/11/2026).
    dockSize: (() => { try { const v = JSON.parse(localStorage.getItem('sba.dockSize') || 'null'); return v && v.w ? v : { w: 0, h: 0 }; } catch (_) { return { w: 0, h: 0 }; } })(),
    // The sandbox dock keeps a size of its own (20/11/2026), the same way.
    sbDockSize: (() => { try { const v = JSON.parse(localStorage.getItem('sba.sbDockSize') || 'null'); return v && v.w ? v : { w: 0, h: 0 }; } catch (_) { return { w: 0, h: 0 }; } })(),
    // which: 'dockSize' (the run dock) or 'sbDockSize' (a sandbox dock).
    dockResizeStart(e, which) {
      const key = which === 'sbDockSize' ? 'sbDockSize' : 'dockSize', store = key === 'sbDockSize' ? 'sba.sbDockSize' : 'sba.dockSize';
      const dock = e.target.closest('.rundock'), body = dock && dock.querySelector('.rundock-body');
      if (!dock || !body) return;
      const st = { x: e.clientX, y: e.clientY, w: dock.offsetWidth, h: body.offsetHeight };
      const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v));
      dock.classList.add('is-resizing');
      const move = (ev) => {
        this[key] = { w: Math.round(clamp(st.w - (ev.clientX - st.x), 340, window.innerWidth - 40)),
                      h: Math.round(clamp(st.h - (ev.clientY - st.y), 140, window.innerHeight - 140)) };
      };
      const up = () => {
        window.removeEventListener('pointermove', move); window.removeEventListener('pointerup', up);
        dock.classList.remove('is-resizing');
        try { localStorage.setItem(store, JSON.stringify(this[key])); } catch (_) {}
      };
      window.addEventListener('pointermove', move); window.addEventListener('pointerup', up);
    },
    dockSizeReset(which) {
      const key = which === 'sbDockSize' ? 'sbDockSize' : 'dockSize';
      this[key] = { w: 0, h: 0 };
      try { localStorage.removeItem(key === 'sbDockSize' ? 'sba.sbDockSize' : 'sba.dockSize'); } catch (_) {}
    },
    // A click on a dock's head opens or folds it; a double-click gives it its
    // default size (24/11/2026). Folding waits for the second click: a dock
    // that folded on the first would be gone from under the pointer by then.
    // The grip's own double-click (back to the corner) stays its own.
    _dockClick: { timer: null, opened: 0 },
    dockHeadClick(e, d, which) {
      const c = this._dockClick;
      if (c.timer) { clearTimeout(c.timer); c.timer = null; }
      if (d.mini) { d.mini = false; c.opened = Date.now(); return; }
      if (e.detail >= 2) {
        // The second click of the double-click that just opened it.
        if (Date.now() - c.opened < 600) return;
        if (!e.target.closest('.dock-grip')) this.dockSizeReset(which);
        return;
      }
      c.timer = setTimeout(() => {
        c.timer = null;
        if (!document.querySelector('.dockstack.is-dragging')) d.mini = true;
      }, 280);
    },

    // ---- which restore point was actually verified -------------------------
    //
    // "Passed" on its own is half an answer. Passed against last night's
    // restore point and passed against one from three weeks ago are
    // materially different statements about whether this machine can be
    // recovered, and the table only ever showed the first word.
    vmVerifiedRp(v) {
      if (!v.last_rp_utc) return null;
      return this.fmtDate(v.last_rp_utc);
    },

    // The job the verified point came out of, shown only when the machine has
    // since moved to a different one. Repeating the Backup job column under
    // every row would be noise; saying so when they disagree is the only
    // time it carries information -- and that is exactly when somebody would
    // otherwise read the wrong job off the row.
    // Where the restore point in the list lives: its backup job and repository,
    // as they were for the verification shown, or as they are now for a machine
    // not verified yet.
    vmRpSource(v) {
      const job = v.last_backup_job || v.backup_job_name || '';
      const repo = v.last_repository || v.repository_name || '';
      return [job, repo].filter(Boolean).join(' · ');
    },
    // Where all of a machine's restore points are: [{job, repo, points}].
    vmRpSpread(v) {
      return (v && Array.isArray(v._spread)) ? v._spread : [];
    },
    vmRpCountTitle(v) {
      const s = this.vmRpSpread(v), n = v.restore_points || 0, nl = String.fromCharCode(10);
      const pts = k => k + (k === 1 ? ' restore point' : ' restore points');
      if (!s.length) return n ? pts(n) + ' on the repository' : 'No restore points';
      if (s.length === 1) return pts(n) + ', all in ' + (s[0].job || 'one backup') + (s[0].repo ? ' on ' + s[0].repo : '') + '.';
      const repos = new Set(s.map(x => x.repo).filter(Boolean)).size;
      return pts(n) + ' in ' + s.length + ' backups' + (repos > 1 ? ' on ' + repos + ' repositories' : '') + ':' + nl +
        s.map(x => '  ' + (x.job || '(unnamed backup)') + (x.repo ? ' · ' + x.repo : '') + ': ' + x.points).join(nl) + nl +
        'The newest point, whichever backup it is in, is the one verified.';
    },
    vmRpSourceTitle(v) {
      const job = v.last_backup_job || v.backup_job_name, repo = v.last_repository || v.repository_name;
      const nl = String.fromCharCode(10);
      const lines = [];
      if (v.last_rp_utc) lines.push('Restore point: ' + this.fmtDate(v.last_rp_utc));
      if (job) lines.push('Backup job: ' + job + (v.last_backup_job && v.backup_job_name && v.last_backup_job !== v.backup_job_name ? ' (now in ' + v.backup_job_name + ')' : ''));
      if (repo) lines.push('Repository: ' + repo);
      return lines.join(nl);
    },
    vmVerifiedJob(v) {
      const then = v.last_backup_job;
      if (!then) return null;
      return then === v.backup_job_name ? null : then;
    },

    resBadge(r) {
      return ({
        Success: 'ok', Warning: 'warn', Failed: 'crit',
        Succeeded: 'ok', Disabled: 'idle', Skipped: 'idle',
        NotRunning: 'idle', Pending: 'info', InProgress: 'info', NotVerified: 'info'
      })[r] || 'idle';
    },

    runBadge(r) {
      if (!r) return 'idle';
      if (r.status === 'running') return 'info';
      if (r.status === 'aborted') return 'warn';
      if (r.failed > 0) return 'crit';
      if (r.warned > 0) return 'warn';
      // Green is reserved for "a backup booted". A run that finished having
      // verified nothing at all earns the neutral badge, not that one.
      if (r.status === 'completed') return r.passed > 0 ? 'ok' : 'idle';
      return 'idle';
    },

    // The badge used to read "completed" in red, which is two facts fighting:
    // the run DID complete, and something in it failed. The colour already
    // carried the second, so the word now carries it too.
    runOutcome(r) {
      if (!r) return '-';
      if (r.status !== 'completed') return r.status;
      if (r.failed > 0) return this.plural(r.failed, 'failure');
      if (r.warned > 0) return this.plural(r.warned, 'warning');
      if (r.passed > 0) return 'all passed';
      return 'nothing verified';
    },

    runDurationSec(r) {
      if (!r || !r.started_utc || !r.ended_utc) return null;
      return Math.round((new Date(r.ended_utc) - new Date(r.started_utc)) / 1000);
    },

    runDuration(r) {
      const sec = this.runDurationSec(r);
      if (sec === null) return '-';
      if (sec < 60) return sec + 's';
      return Math.floor(sec / 60) + 'm ' + (sec % 60) + 's';
    },

    // Counters for the run detail, derived from the rows rather than read
    // from the run record. The run record's own counters are written once,
    // by Complete-SbaRun, so a run still in progress reports zeros -- and
    // since a lab now verifies its machines one at a time, runs are long
    // enough that an operator will routinely open a live one. "0 failed"
    // above a red Failed row reads like a broken console. The rows are
    // correct at every moment, and for a finished run they agree exactly.
    runTally(d) {
      const vms = (d && d.vms) || [];
      const n = r => vms.filter(v => v.result === r).length;
      return {
        passed:  n('Success'),
        warned:  n('Warning'),
        failed:  n('Failed'),
        skipped: vms.filter(v => !v.result || v.result === 'Skipped' || v.result === 'NotRunning' || v.result === 'NotVerified').length,
        notVerified: n('NotVerified')
      };
    },

    // 'schedule' and 'manual' are how the runner records itself. Neither word
    // means much on its own in a table column, so they are spelled out.
    // How the digest e-mail went, in words.
    digestWord(x) {
      return ({ sent: 'Sent', failed: 'Failed', suppressed: 'Not sent', skipped: 'Not sent', pending: 'Pending' })[String(x || '').toLowerCase()] || (x ? String(x) : '');
    },
    // The run list's filters as one line, for the title block of an export.
    runsFilterText() {
      const h = this.hist, b = [];
      if (h.q) b.push('matching "' + h.q + '"');
      if (h.outcome) b.push('outcome: ' + h.outcome);
      if (h.trigger) b.push('started: ' + this.triggerLabel(h.trigger).toLowerCase());
      if (h.status) b.push('status: ' + h.status);
      if (h.from || h.to) b.push((h.from ? this.fmtDay(h.from) : '…') + ' – ' + (h.to ? this.fmtDay(h.to) : 'today'));
      return b.join(' · ');
    },
    triggerLabel(t) {
      return ({ schedule: 'Scheduled', manual: 'Manual', ondemand: 'On demand' })[t] || (t || 'unknown');
    },

    // run_date is the LOCAL date the run belongs to; started_utc is when it
    // actually began. Three runs on one date used to render as three
    // identical cells, and the local clock is not cosmetic here: run 12
    // started at 21:01 UTC and belongs to the NEXT local day, so the date
    // alone reads as wrong until the time is beside it.
    runWhen(r) {
      if (!r || !r.started_utc) return r ? this.fmtDay(r.run_date) : '-';
      const dt = new Date(r.started_utc);
      if (isNaN(dt)) return this.fmtDay(r.run_date);
      return this.fmtDay(r.run_date) + '  ' + this.fmtTime(dt);
    },


    // Skipped machines are excluded: a VM that was never booted did not pass
    // and did not fail, and counting it as either would misstate the run.
    passRate(r) {
      const done = (r.passed || 0) + (r.warned || 0) + (r.failed || 0);
      return done ? (r.passed || 0) / done : null;
    },

    passRateText(r) {
      const p = this.passRate(r);
      return p === null ? '-' : Math.round(p * 100) + '%';
    },

    // Each tab fetches its own data, and only when it is actually shown: the
    // listener answers one request at a time, so loading a month of calendar
    // nobody has asked for delays the thing they did ask for.
    showHistoryView(v) {
      this.historyView = v;
      if (v === 'runs' || v === 'calendar') {
        this.runsView = v;
        try { localStorage.setItem('sba.runsView', v); } catch (_) {}
      }
      if (v === 'calendar') { this.loadCalendar(); this.loadSbHistory(); }
      else if (v === 'sandboxes') { this.loadSbHistory(); }
      else { this.loadRuns(); }
    },

    // ---- SureBackup job logs (20/11/2026; the SureBackup job's from 21/11) --
    // For a machine that failed: where Veeam keeps the logs of the SureBackup
    // job that verified it (not of the backup job that protects it) on this server (LogDirectory of KB1825, or the default), the newest files
    // about it, and a zip of them. A browser cannot open a server's folder,
    // so the path is there to copy into File Explorer.
    jlDlg: { open: false, loading: false, title: '', items: [], sel: 0, opening: '' },
    jlFailed(v) { return v && ['Failed', 'NotVerified'].includes(v.result); },
    jlCur() { return this.jlDlg.items[this.jlDlg.sel] || null; },
    // A file of the folder in words: what it is, and for which part of the job.
    jlKind(f, vm) {
      const n = String(f.Name || ''), base = n.split(/[\\/]/).pop(), l = base.toLowerCase();
      if (/\.(zip|gz|7z)$/.test(l)) return { tag: 'Archive', label: 'Older logs, archived by Veeam' };
      if (l.startsWith('job.')) return f.Later
        ? { tag: 'Job', label: 'Written by a later run of this job; this run\'s log is in the archives, if Veeam kept it' }
        : { tag: 'Job', label: 'The SureBackup job\'s own log' };
      if (l.startsWith('task.')) return { tag: 'Task', label: 'A task log about ' + (vm || 'the machine') };
      if (l.startsWith('sqlchecker')) return { tag: 'Log', label: 'The SQL checker script of the application test' };
      if (l.startsWith('agent.')) {
        if (/^agent\.mount/.test(l)) return { tag: 'Agent', label: 'Mounting the restore point' };
        if (/hotadd/.test(l)) return { tag: 'Agent', label: 'Hot-add disk access on the proxy' };
        if (/\.source\./.test(l)) return { tag: 'Agent', label: /\.vmdk\./.test(l) ? 'Reading one disk' : 'Reading the machine' };
        if (/\.target\./.test(l)) return { tag: 'Agent', label: 'Writing to the repository' };
        if (/\.index\./.test(l)) return { tag: 'Agent', label: 'Guest file indexing' };
        return { tag: 'Agent', label: 'A data mover on the proxy or repository' };
      }
      return { tag: 'Log', label: base.replace(/\.log$/i, '') };
    },
    // Under a machine's name in the dialog's side list: what was found.
    jlRailNote(it) {
      const r = it.result === 'Failed' ? 'Failed' : 'Not verified';
      if (it.error) return r + ' · could not be read';
      if (!it.info) return r + ' · looking…';
      if (!it.info.Found) return r + ' · no logs found';
      return r + ' · ' + this.plural(this.tlList(it.info.Files).length, 'log file');
    },
    jlBase(f) { return String(f.Name || '').split(/[\\/]/).pop(); },
    jlParent(i) { const p = String((i && i.Path) || ''); const k = p.lastIndexOf('\\'); return k > 0 ? p.slice(0, k + 1) : ''; },
    jlLeaf(i) { const p = String((i && i.Path) || ''); return p.slice(p.lastIndexOf('\\') + 1); },
    jlOpenTip(it) {
      const i = it && it.info;
      if (!i) return '';
      if (!this.canEdit) return 'An administrator can open it';
      if (!i.CanOpen) return 'Opens on ' + i.Server + ' only: open this console there';
      return 'Opens the folder in File Explorer on ' + i.Server;
    },
    async jlOpen(it, file) {
      const i = it && it.info;
      if (!i || !i.Found) return;
      if (!i.CanOpen || !this.canEdit) { this.sbCopy(file ? i.Path + '\\' + file.Name : i.Path); return; }
      this.jlDlg.opening = file ? file.Name : '*';
      try {
        const r = await fetch('/api/runvm/' + it.rvId + '/joblogs/open', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ file: file ? file.Name : '' }) });
        const j = await r.json().catch(() => ({}));
        if (!r.ok) { this.notify(j.error || 'File Explorer could not be opened.', 'warn'); return; }
        this.notify('Opened in File Explorer on ' + j.Server + '.');
      } catch (e) { this.notify('File Explorer could not be opened: ' + (e.message || e), 'warn'); }
      finally { setTimeout(() => { this.jlDlg.opening = ''; }, 600); }
    },
    async openJobLogs(list, title) {
      this.jlDlg = { open: true, loading: true, title: title || '', sel: 0, opening: '',
                     items: (list || []).map(v => ({ rvId: v.id, vm: v.vm_name, result: v.result, info: null, error: '' })) };
      // Written through the dialog's own (reactive) items, so each one fills in as it arrives.
      const dlg = this.jlDlg;
      await Promise.all(dlg.items.map(async it => {
        try { it.info = await this.api('/api/runvm/' + it.rvId + '/joblogs', { quiet: true }); }
        catch (e) { it.error = e.message || String(e); }
      }));
      if (this.jlDlg === dlg) this.jlDlg.loading = false;
    },
    // From a row of the run list: the failed machines of that run, or of
    // every run of a folded day.
    async openRunJobLogs(runs, title) {
      runs = Array.isArray(runs) ? runs : [runs];
      try {
        const all = await Promise.all(runs.filter(r => (r.failed || 0) > 0).map(r => this.api('/api/runs/' + r.id, { quiet: true })));
        const bad = all.flatMap(d => this.tlList(d && d.vms).filter(v => this.jlFailed(v)));
        if (!bad.length) { this.notify('No machine failed here.'); return; }
        this.openJobLogs(bad, title || ('Run of ' + this.runWhen(runs[0])));
      } catch (e) { this.notify('The run could not be read: ' + (e.message || e), 'warn'); }
    },
    jlSize(b) { return b < 1024 ? b + ' B' : b < 1048576 ? Math.round(b / 1024) + ' KB' : (b / 1048576).toFixed(1) + ' MB'; },
    // Where the folder sits, in two words and a tooltip.
    jlRoot(i) {
      if (!i) return { t: '', tip: '' };
      return i.RootSource === 'registry'
        ? { t: 'Moved log folder', tip: 'Veeam writes its logs to ' + i.Root + ', set by LogDirectory under HKLM\\SOFTWARE\\Veeam\\Veeam Backup and Replication (Veeam KB1825).' }
        : { t: 'Default log folder', tip: 'No LogDirectory is set for Veeam (KB1825), so its logs are in ' + i.Root + '.' };
    },
    jlMissText(i) {
      const roots = this.tlList(i && i.Roots).map(r => r.Path).join(' or ');
      return 'Looked for it in ' + roots + '. Veeam removes old logs by itself, and a renamed job starts a new folder.';
    },
    jlZipHref(it) { return '/api/runvm/' + it.rvId + '/joblogs.zip'; },

    // ---- History > Sandboxes (20/11/2026) ----------------------------------
    // Machines booted from backup on request and left running. Not
    // verifications: nothing here counts toward a pass rate or coverage.
    async loadSbHistory() {
      if (this.sbHist.loading) return;
      this.sbHist.loading = true;
      try {
        const r = await this.api('/api/sandboxes/history', { quiet: true });
        this.sbHist = { rows: Array.isArray(r) ? r : this.tlList(r), loaded: true, loading: false };
      } catch (_) { this.sbHist = Object.assign({}, this.sbHist, { loading: false, loaded: true }); }
    },
    // A sandbox in one word, the same words as the report.
    sbhResult(s) {
      const o = s && s.Outcome;
      if (o === 'active') return { k: 'live', t: ({ starting: 'Starting', ready: 'Running', stopping: 'Stopping' })[s.Status] || 'Running',
                                   tip: 'Running now: it holds its lab until it is stopped on the Virtual Labs page.' };
      if (o === 'ready') return { k: 'ok', t: 'Was ready', tip: 'It came up, was used, and was stopped.' };
      if (o === 'early') return { k: 'idle', t: 'Stopped while starting', tip: 'Stopped before its machines were ready.' };
      return { k: 'crit', t: 'Not started', tip: (s && s.Error) || 'It could not be started.' };
    },
    sbhDur(sec) {
      if (sec === null || sec === undefined || sec === '') return '-';
      if (sec < 60) return sec + 's';
      if (sec < 3600) return Math.round(sec / 60) + ' min';
      const hh = Math.floor(sec / 3600), mm = Math.round((sec % 3600) / 60);
      return hh + ' h' + (mm ? ' ' + mm + ' min' : '');
    },
    // The local day a sandbox was started, for the date filter and the calendar.
    sbhDay(s) { const d = new Date(s.CreatedUtc); return isNaN(d) ? '' : this.isoDate(d); },
    sbhOutcomes() {
      const all = this.sbhFiltered(true), n = k => all.filter(s => s.Outcome === k).length;
      return [{ k: '', label: 'All', n: all.length }, { k: 'active', label: 'Running', n: n('active') },
              { k: 'ready', label: 'Was ready', n: n('ready'), tone: 'ok' }, { k: 'failed', label: 'Not started', n: n('failed') + n('early'), tone: 'crit' }];
    },
    sbhPeriodLabel() {
      const h = this.sbh;
      if (h.period === 'custom') {
        const f = h.from ? this.fmtDay(h.from) : '', t = h.to ? this.fmtDay(h.to) : '';
        if (h.from && h.from === h.to) return this.sbhDayLabel(h.from);
        return f && t ? (f === t ? f : f + ' – ' + t) : f ? 'From ' + f : t ? 'Until ' + t : 'Pick dates';
      }
      return (this.histPeriods.find(p => p.k === h.period) || this.histPeriods[0]).label;
    },
    sbhSetPeriod(k) {
      const now = new Date(), h = this.sbh;
      h.period = k;
      if (k === '') { h.from = ''; h.to = ''; }
      else if (k === '7' || k === '30') { const d = new Date(now); d.setDate(d.getDate() - (+k - 1)); h.from = this.isoDate(d); h.to = ''; }
      else if (k === 'month') { h.from = this.isoDate(new Date(now.getFullYear(), now.getMonth(), 1)); h.to = ''; }
    },
    sbhDirty() { const h = this.sbh; return !!(h.q || h.outcome || h.from || h.to); },
    sbhReset() { Object.assign(this.sbh, { q: '', outcome: '', period: '', from: '', to: '' }); },
    // Search and dates; the outcome too unless asked for the counts' base,
    // and the dates unless asked for the strip's.
    sbhFiltered(noOutcome, noDay) {
      const h = this.sbh, q = (h.q || '').trim().toLowerCase();
      return (this.sbHist.rows || []).filter(s => {
        const day = this.sbhDay(s);
        if (!noDay && h.from && day < h.from) return false;
        if (!noDay && h.to && day > h.to) return false;
        if (!noOutcome && h.outcome) {
          if (h.outcome === 'failed' ? !(s.Outcome === 'failed' || s.Outcome === 'early') : s.Outcome !== h.outcome) return false;
        }
        if (q) {
          const hay = [s.LabName, s.CreatedBy, s.StopRequestedBy, s.Error, this.sbhResult(s).t, this.fmtDay(day), ...(s.Machines || [])].join('\n').toLowerCase();
          if (!hay.includes(q)) return false;
        }
        return true;
      });
    },
    // The rows the table shows, in its order: the exports use exactly these.
    sbhRows() {
      const h = this.sbh, sign = h.dir === 'asc' ? 1 : -1;
      const key = s => h.sort === 'Machines' ? (s.Machines || []).join(', ') : h.sort === 'Result' ? this.sbhResult(s).t : s[h.sort];
      return this.sbhFiltered(false).slice().sort((a, b) => {
        const av = key(a), bv = key(b);
        const an = av === null || av === undefined || av === '', bn = bv === null || bv === undefined || bv === '';
        if (an || bn) return an && bn ? 0 : (an ? 1 : -1);
        return this.tCmp(av, bv) * sign;
      });
    },
    sbhSort(key) {
      const h = this.sbh;
      if (h.sort === key) h.dir = h.dir === 'asc' ? 'desc' : 'asc';
      else { h.sort = key; h.dir = ['LabName', 'CreatedBy', 'Machines', 'Result', 'StopRequestedBy'].includes(key) ? 'asc' : 'desc'; }
    },
    sbhCls(key) { return this.sbh.sort === key ? 'sorted ' + this.sbh.dir : ''; },
    sbhCountText() {
      const n = this.sbhRows().length, all = (this.sbHist.rows || []).length;
      if (!all) return '';
      return n === all ? this.plural(all, 'sandbox', 'sandboxes') : n + ' of ' + this.plural(all, 'sandbox', 'sandboxes');
    },
    // The filters as one line, for the title block of an export.
    sbhFilterText() {
      const h = this.sbh, b = [];
      if (h.q) b.push('matching "' + h.q + '"');
      if (h.outcome) b.push('result: ' + ({ active: 'running', ready: 'was ready', failed: 'not started' })[h.outcome]);
      if (h.from || h.to) b.push((h.from ? this.fmtDay(h.from) : '…') + ' – ' + (h.to ? this.fmtDay(h.to) : 'today'));
      const col = ({ CreatedUtc: 'started', LabName: 'lab', Machines: 'machines', CreatedBy: 'started by', Result: 'result', ReadySec: 'ready after', UpSec: 'in use', StopRequestedBy: 'stopped by' })[h.sort];
      if (h.sort !== 'CreatedUtc' || h.dir !== 'desc') b.push('sorted by ' + col + (h.dir === 'asc' ? ', ascending' : ', descending'));
      return b.join(' · ');
    },
    sbhStoppedBy(s) { return s.StopRequestedBy || (s.Outcome === 'active' ? 'running' : '-'); },

    // ---- the Sandboxes tab, third design 20/11/2026 ----
    // A strip of days that is also the date filter, then the sandboxes as
    // cards by month, each with the line of its life drawn to scale.
    sbhDayLabel(iso) {
      const [y, m, d] = iso.split('-').map(Number), dt = new Date(y, m - 1, d), now = new Date();
      const today = this.isoDate(now), yest = this.isoDate(new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1));
      if (iso === today) return 'Today';
      if (iso === yest) return 'Yesterday';
      return dt.toLocaleDateString('en-GB', { weekday: 'long', day: 'numeric', month: 'long' }) + (y !== now.getFullYear() ? ' ' + y : '');
    },
    // The list: one line per sandbox under the day it was started.
    sbhDays() {
      const out = [];
      for (const s of this.sbhRows()) {
        const iso = this.sbhDay(s), g = out[out.length - 1];
        if (g && g.key === iso) { g.items.push(s); continue; }
        const l = this.sbhDayLabel(iso), rel = l === 'Today' || l === 'Yesterday';
        const [y, m, d] = iso.split('-').map(Number), dt = new Date(y, m - 1, d);
        out.push({ key: iso, label: l, items: [s],
                   sub: rel ? dt.toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' }) : '' });
      }
      return out;
    },
    // The machines of a sandbox, two names at most.
    sbhNames(s) {
      const m = s.Machines || [];
      if (!m.length) return 'No machine';
      return m.slice(0, 2).join(' · ') + (m.length > 2 ? ' +' + (m.length - 2) + ' more' : '');
    },
    // What happened, as one short line: how long it took to come up and how
    // long it was in use, or why it did not start.
    sbhFacts(s) {
      const boot = s.ReadyUtc ? s.ReadySec : s.HeldSec, use = s.UpSec;
      if (s.Outcome === 'active') {
        return { t: s.ReadyUtc ? 'In use ' + this.sbhDur(use) + ' so far · ready in ' + this.sbhDur(boot) : 'Starting for ' + this.sbhDur(boot) + ' so far' };
      }
      if (s.Outcome === 'ready') return { t: 'Ready in ' + this.sbhDur(boot) + ' · in use ' + this.sbhDur(use) };
      if (s.Outcome === 'early') return { t: 'Stopped after ' + this.sbhDur(boot) + ', before it was ready' };
      return { t: s.Error || 'It could not be started', bad: true };
    },
    // The drawer's story: asked for, up, stopped -- or where it ended.
    sbdJourney(s) {
      if (!s) return [];
      const active = ['starting', 'ready', 'stopping'].includes(s.Status), t = u => u ? this.fmtTime(new Date(u)) : '';
      const n = [{ k: 'req', t: 'Asked for', at: t(s.CreatedUtc), who: s.CreatedBy }];
      if (s.ReadyUtc) {
        n[0].next = { t: 'booting', d: this.sbhDur(this.sbdSecs(s.CreatedUtc, s.ReadyUtc)) };
        n.push({ k: 'ready', t: 'Ready', at: t(s.ReadyUtc), who: '' });
        if (s.StoppedUtc) {
          n[1].next = { t: 'in use', d: this.sbhDur(this.sbdSecs(s.ReadyUtc, s.StoppedUtc)), on: true };
          n.push({ k: 'stop', t: 'Stopped', at: t(s.StoppedUtc), who: s.StopRequestedBy || 'outside this console' });
        } else if (active) {
          n[1].next = { t: 'in use', d: this.sbhDur(this.sbdSecs(s.ReadyUtc, null)) + ' so far', on: true, live: true };
          n.push({ k: s.Status === 'stopping' ? 'stopping' : 'now', t: s.Status === 'stopping' ? 'Stopping' : 'Running now', at: '', who: '' });
        }
      } else if (active) {
        n[0].next = { t: 'booting', d: this.sbhDur(this.sbdSecs(s.CreatedUtc, null)) + ' so far', live: true };
        n.push({ k: 'now', t: s.Status === 'stopping' ? 'Stopping' : 'Starting', at: '', who: '' });
      } else {
        n[0].next = { t: s.Status === 'failed' ? 'trying to start' : 'booting', d: this.sbhDur(this.sbdSecs(s.CreatedUtc, s.StoppedUtc)), bad: s.Status === 'failed' };
        n.push({ k: s.Status === 'failed' ? 'fail' : 'stop', t: s.Status === 'failed' ? 'Not started' : 'Stopped while starting', at: t(s.StoppedUtc), who: s.Status === 'failed' ? '' : (s.StopRequestedBy || '') });
      }
      return n;
    },
    exportSbhCsv() {
      const rows = this.sbhRows();
      const out = [['Started (local time)', 'Lab', 'Machines', 'Number of machines', 'Started by', 'Result', 'Reason', 'Ready (local time)', 'Stopped (local time)',
                    'Ready after (s)', 'In use (s)', 'Lab held (s)', 'Stopped by', 'Heartbeat up', 'Ping answered', 'Access addresses']];
      for (const s of rows) {
        out.push([this.csvDate(s.CreatedUtc), s.LabName, (s.Machines || []).join(', '), s.MachineCount, s.CreatedBy, this.sbhResult(s).t,
                  s.Outcome === 'failed' ? s.Error : '', this.csvDate(s.ReadyUtc), this.csvDate(s.StoppedUtc), s.ReadySec ?? '', s.UpSec ?? '', s.HeldSec ?? '',
                  s.StopRequestedBy || '', s.HeartbeatOk, s.PingOk, s.AccessCount]);
      }
      this.downloadCsv('SureBackup-sandboxes-' + this.isoDate(new Date()), out);
    },
    sbhDoc() {
      const rows = this.sbhRows(), f = this.sbhFilterText();
      const up = rows.reduce((a, s) => a + (s.UpSec || 0), 0), bad = rows.filter(s => s.Outcome === 'failed').length;
      return {
        kind: 'Sandboxes', landscape: true, title: 'Sandboxes',
        subtitle: this.plural(rows.length, 'sandbox', 'sandboxes') + (f ? ' · ' + f : ''),
        filename: 'SureBackup-sandboxes-' + this.isoDate(new Date()),
        sections: [
          { type: 'kv', heading: 'In short', items: [['Sandboxes', String(rows.length)], ['Machines', String(rows.reduce((a, s) => a + (s.MachineCount || 0), 0))],
            ['Ready for use', String(rows.filter(s => s.ReadyUtc).length)], ['Could not be started', { v: String(bad), tone: bad ? 'crit' : null }],
            ['In use in all', this.sbhDur(up)], ['Note', 'Sandboxes are not verifications and do not count toward coverage or a pass rate.']] },
          { type: 'table', heading: 'Every sandbox', columns: ['Started', 'Lab', 'Machines', 'Started by', 'Result', 'Reason', 'Ready after', 'In use', 'Stopped by'],
            rows: rows.map(s => { const r = this.sbhResult(s);
              return [this.fmtDate(s.CreatedUtc), s.LabName, (s.Machines || []).join(', '), s.CreatedBy || '-',
                      { v: r.t, tone: r.k === 'live' ? null : r.k }, s.Outcome === 'failed' && s.Error ? s.Error : '-',
                      this.sbhDur(s.ReadySec), this.sbhDur(s.UpSec), this.sbhStoppedBy(s)]; }) }
        ]
      };
    },
    exportSbhPdf() { return this.exportDocPdf(this.sbhDoc()); },

    // One sandbox in the drawer: its machines, how they did, and every step.
    async openSbDetail(id) {
      this.sbDetail = { open: true, loading: true, s: null, error: '' };
      try {
        const s = await this.api('/api/sandboxes/' + id, { quiet: true });
        if (!this.sbDetail.open) return;
        s.Machines = this.tlList(s.Machines); s.Steps = this.tlList(s.Steps);
        for (const m of s.Machines) m.Addresses = this.tlList(m.Addresses);
        this.sbDetail = { open: true, loading: false, s, error: '' };
      } catch (e) {
        this.sbDetail = { open: true, loading: false, s: null, error: 'This sandbox could not be read: ' + (e.message || e) };
      }
    },
    closeSbDetail() { this.sbDetail = { open: false, loading: false, s: null, error: '' }; },
    // A running sandbox is worked with where it lives: its card on Virtual Labs.
    async sbdGoLive() {
      const id = this.sbDetail.s && this.sbDetail.s.Id;
      this.closeSbDetail();
      await this.go('labs');
      if (id) this.sbScrollTo(id);
    },
    sbdOutcome(s) {
      if (!s) return { k: 'idle', t: '' };
      const o = ['starting', 'ready', 'stopping'].includes(s.Status) ? 'active' : s.Status === 'failed' ? 'failed' : (s.ReadyUtc ? 'ready' : 'early');
      return this.sbhResult({ Outcome: o, Status: s.Status, Error: s.Error });
    },
    sbdSecs(a, b) { if (!a) return null; const x = new Date(a), y = b ? new Date(b) : new Date(); return isNaN(x) || isNaN(y) ? null : Math.max(0, Math.round((y - x) / 1000)); },
    sbdFacts(s) {
      if (!s) return [];
      const active = ['starting', 'ready', 'stopping'].includes(s.Status);
      const f = [['Started', this.fmtDate(s.CreatedUtc) + (s.CreatedBy ? ' by ' + s.CreatedBy : '')]];
      if (s.ReadyUtc) f.push(['Ready', this.fmtDate(s.ReadyUtc) + ' · after ' + this.sbhDur(this.sbdSecs(s.CreatedUtc, s.ReadyUtc))]);
      if (s.StoppedUtc) f.push([s.Status === 'failed' ? 'Ended' : 'Stopped', this.fmtDate(s.StoppedUtc) + (s.StopRequestedBy ? ' by ' + s.StopRequestedBy : '')]);
      if (s.ReadyUtc) f.push(['In use', this.sbhDur(this.sbdSecs(s.ReadyUtc, s.StoppedUtc || null)) + (active ? ' so far' : '')]);
      f.push(['Lab held', this.sbhDur(this.sbdSecs(s.CreatedUtc, s.StoppedUtc || null)) + (active ? ' so far' : '') + ' · no verification ran there meanwhile']);
      if (s.LabHost) f.push(['Host', s.LabHost]);
      if (s.JobName) f.push(['Veeam job', s.JobName]);
      return f;
    },
    sbdTest(v) {
      if (v === 'Success') return { k: 'ok', t: 'Passed' };
      if (v === 'Failed') return { k: 'crit', t: 'Failed' };
      if (v === 'Disabled') return { k: 'idle', t: 'Off' };
      if (!v || v === 'NotRunning' || v === 'None') return { k: 'idle', t: 'Did not run' };
      return { k: 'idle', t: v };
    },
    sbdDoc() {
      const s = this.sbDetail.s;
      if (!s) return null;
      const o = this.sbdOutcome(s), when = this.fmtDate(s.CreatedUtc);
      const sections = [
        { type: 'kv', heading: 'The sandbox', items: [['Lab', s.LabName], ['Result', { v: o.t, tone: o.k === 'live' ? null : o.k }], ...this.sbdFacts(s)] },
        { type: 'table', heading: 'Machines', columns: ['Machine', 'Restore point', 'Heartbeat', 'Ping', 'Addresses in the lab', 'Access address', 'Problem'],
          rows: s.Machines.map(m => [m.Name, m.RestorePointUtc ? this.fmtDate(m.RestorePointUtc) : '-', { v: this.sbdTest(m.Heartbeat).t, tone: this.sbdTest(m.Heartbeat).k },
                                     { v: this.sbdTest(m.Ping).t, tone: this.sbdTest(m.Ping).k }, (m.Addresses || []).map(a => a.Ip + (a.Network ? ' (' + a.Network + ')' : '')).join(', ') || '-',
                                     m.AccessIp || '-', m.Error || '-']) }
      ];
      if (s.Error) sections.push({ type: 'text', heading: 'Why it ended', text: s.Error });
      if (s.Steps.length) sections.push({ type: 'table', heading: 'What happened', columns: ['Time', 'Machine', 'Step', 'Detail', 'Status'],
        rows: s.Steps.map(st => { const w = ({ Succeeded: 'Done', Success: 'Done', Failed: 'Failed', Warning: 'Warning', Skipped: 'Skipped' })[st.Status] || st.Status || '';
          return [st.StartUtc ? this.fmtDate(st.StartUtc) : '', st.Vm || '', st.Label || '', st.Detail || '', { v: w, tone: w === 'Failed' ? 'crit' : w === 'Warning' ? 'warn' : null }]; }) });
      return { kind: 'Sandbox', landscape: true, title: 'Sandbox in ' + s.LabName, subtitle: when + ' · ' + this.plural(s.Machines.length, 'machine') + ' · ' + o.t,
               filename: 'SureBackup-sandbox-' + s.Id + '-' + this.isoDate(new Date(s.CreatedUtc)), sections };
    },
    // From the calendar: the Sandboxes tab, on that day.
    sbhForDay(iso) {
      Object.assign(this.sbh, { q: '', outcome: '', period: 'custom', from: iso, to: iso });
      this.showHistoryView('sandboxes');
    },
    calSbx(c) {
      if (!c || c.empty) return [];
      return (this.sbHist.rows || []).filter(s => this.sbhDay(s) === c.key);
    },
    calSbxTitle(c) {
      const l = this.calSbx(c);
      if (!l.length) return '';
      return this.plural(l.length, 'sandbox', 'sandboxes') + ' started: ' + l.map(s => s.LabName + ' (' + (s.Machines || []).join(', ') + ')').join('; ') + '. Click to open.';
    },

    // ---- the report ------------------------------------------------------

    // The appendix starts folded. A report whose first screen is a
    // hundred-row table is a data dump; the working should be available,
    // not unavoidable.


    // Hours are the unit the measurement is taken in, but nobody reads
    // "3178 hours". Days once it passes two, and a plain number below that.
    rpHours(h) {
      if (h === null || h === undefined) return '-';
      if (h < 1) return Math.round(h * 60) + ' min';
      if (h < 48) return (h % 1 === 0 ? h : h.toFixed(1)) + ' h';
      const days = Math.round(h / 24);
      return days + (days === 1 ? ' day' : ' days');
    },

    // ---- every other table: one sort and filter implementation -----------
    //
    // The runs table has its own because it came first and carries filters
    // nothing else needs. Everything after it shares this, so a new table
    // gets sorting by naming its columns in the markup instead of by copying
    // forty lines of comparator into the page.
    //
    // Sorting is client-side on purpose. These lists are tens to a few
    // hundred rows, already fetched, and this listener answers one request at
    // a time -- a round trip per header click would make it slower, not
    // faster.
    tbl: {
      vms:       { sort: 'name',        dir: 'asc',  q: '' },
      runVms:    { sort: 'vm_name',     dir: 'asc',  q: '' },
      vmHist:    { sort: 'run_date',    dir: 'desc', q: '' },
      labVer:    { sort: 'Start',       dir: 'desc', q: '' },
      labMach:   { sort: 'fail',        dir: 'desc', q: '' },
      labSess:   { sort: 't0',          dir: 'desc', q: '' },
      users:     { sort: 'Username',    dir: 'asc',  q: '' }
    },

    // firstDir is what a column sorts by on its FIRST click. Counts and dates
    // are almost always wanted biggest-first; names are not. Passed from the
    // markup rather than guessed from the key, so the intent is visible where
    // the column is declared.
    tSort(t, key, firstDir) {
      const st = this.tbl[t];
      if (st.sort === key) { st.dir = st.dir === 'asc' ? 'desc' : 'asc'; }
      else { st.sort = key; st.dir = firstDir || 'asc'; }
    },
    tCls(t, key) {
      const st = this.tbl[t];
      return st.sort === key ? 'sorted ' + st.dir : '';
    },

    // Blanks sort last in BOTH directions. A machine with no result is not
    // "the smallest result", and having those rows leap to the top when the
    // direction flips makes a table feel broken.
    tCmp(a, b) {
      const an = a === null || a === undefined || a === '';
      const bn = b === null || b === undefined || b === '';
      if (an || bn) return an && bn ? 0 : (an ? 1 : -1);
      if (typeof a === 'number' && typeof b === 'number') return a - b;
      // numeric: true makes 'linux-2' sort before 'linux-12', which is the
      // whole reason this estate's machine names were unreadable when sorted.
      return collator.compare(String(a), String(b));
    },

    // rows -> filtered by the table's own text box, then sorted by its
    // current column. fields is which columns the text box searches.
    tRows(t, rows, fields) {
      const st = this.tbl[t];
      const q = (st.q || '').trim().toLowerCase();
      let out = rows || [];
      if (q && fields && fields.length) {
        out = out.filter(r => fields.some(f => String(r[f] ?? '').toLowerCase().includes(q)));
      }
      const sign = st.dir === 'asc' ? 1 : -1;
      return out.slice().sort((a, b) => {
        const av = a[st.sort], bv = b[st.sort];
        const an = av === null || av === undefined || av === '';
        const bn = bv === null || bv === undefined || bv === '';
        if (an || bn) return an && bn ? 0 : (an ? 1 : -1);
        return this.tCmp(av, bv) * sign;
      });
    },


    // ---- history filtering and sorting -----------------------------------

    histDirty() {
      const h = this.hist;
      return !!(h.q || h.outcome || h.trigger || h.status || h.from || h.to);
    },

    resetHist() {
      Object.assign(this.hist, { q: '', outcome: '', trigger: '', status: '', from: '', to: '' });
      this.histPeriod = '';
    },
    // ---- History filters, redesigned 08/11/2026 ----
    // Every choice is a button with its count; no question hides in a select.
    histOutcomes() {
      const c = this.histCounts || {};
      return [{ k: '', label: 'All', n: c.all }, { k: 'failed', label: 'Failures', n: c.failed, tone: 'crit' },
              { k: 'warned', label: 'Warnings', n: c.warned, tone: 'warn' }, { k: 'unfinished', label: 'Unfinished', n: c.unfinished }];
    },
    histPeriods: [{ k: '', label: 'Any date' }, { k: '7', label: 'Last 7 days' }, { k: '30', label: 'Last 30 days' }, { k: 'month', label: 'This month' }, { k: 'custom', label: 'Pick dates…' }],
    histPeriodLabel() {
      if (this.histPeriod === 'custom') {
        const f = this.hist.from ? this.fmtDay(this.hist.from) : '', t = this.hist.to ? this.fmtDay(this.hist.to) : '';
        return f && t ? (f === t ? f : f + ' – ' + t) : f ? 'From ' + f : t ? 'Until ' + t : 'Pick dates';
      }
      return (this.histPeriods.find(p => p.k === this.histPeriod) || this.histPeriods[0]).label;
    },
    histSetPeriod(k) {
      const iso = d => d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0');
      const now = new Date();
      this.histPeriod = k;
      if (k === '') { this.hist.from = ''; this.hist.to = ''; }
      else if (k === '7' || k === '30') { const d = new Date(now); d.setDate(d.getDate() - (+k - 1)); this.hist.from = iso(d); this.hist.to = ''; }
      else if (k === 'month') { this.hist.from = iso(new Date(now.getFullYear(), now.getMonth(), 1)); this.hist.to = ''; }
    },
    // The machines a search matched in one run, and how each did in it.
    histMatches(r) {
      if (!r || !r.match_vms) return [];
      return String(r.match_vms).split(String.fromCharCode(10)).filter(Boolean).slice(0, 6).map(s => {
        const [name, res, id] = s.split('|');
        const t = this.vdResult(res || 'NotRunning');
        return { name, id, t: t.t, k: t.k };
      });
    },
    histMatchMore(r) {
      const n = r && r.match_vms ? String(r.match_vms).split(String.fromCharCode(10)).filter(Boolean).length : 0;
      return n > 6 ? '+' + (n - 6) + ' more' : '';
    },
    // From a machine's record to every run it was in, on the History page.
    histForVm(name) {
      this.vmDetail = null;
      this.resetHist();
      this.hist.q = '"' + name + '"';
      this.historyView = 'runs';
      this.go('history');
    },

    sortHist(key) {
      if (this.hist.sort === key) {
        this.hist.dir = this.hist.dir === 'asc' ? 'desc' : 'asc';
      } else {
        // Dates and counts are almost always wanted biggest-first; names are
        // not, so a fresh column starts in the direction that is usually right.
        this.hist.sort = key;
        this.hist.dir = ['cycle_label', 'status', 'trigger', 'email_status'].includes(key) ? 'asc' : 'desc';
      }
    },

    sortCls(key) {
      return this.hist.sort === key ? 'sorted ' + this.hist.dir : '';
    },

    histRows() { return this.runs; },
    // The page's runs as rows, a day with several of them folded into one
    // that opens (31/10/2026). Only in date order: sorted by anything else,
    // a day's runs are not next to each other and every run is its own row.
    histOpen: {},
    histItems() {
      const rows = this.runs || [];
      // A search shows each run on its own line, with the machines it matched.
      if (this.hist.sort !== '_started' || (this.hist.q || '').trim()) return rows.map(r => ({ key: 'r' + r.id, r: r }));
      const out = [];
      for (let i = 0; i < rows.length;) {
        const d = rows[i].run_date;
        let k = i; while (k < rows.length && rows[k].run_date === d) k++;
        const day = rows.slice(i, k);
        if (day.length === 1) { out.push({ key: 'r' + day[0].id, r: day[0] }); i = k; continue; }
        const sum = f => day.reduce((a, r) => a + (r[f] || 0), 0);
        const agg = { selected: sum('selected'), often_n: sum('often_n'), passed: sum('passed'), warned: sum('warned'), failed: sum('failed'), skipped: sum('skipped'),
                      status: day.some(r => r.status === 'running') ? 'running' : 'completed' };
        const secs = day.map(r => this.runDurationSec(r)).filter(s => s !== null);
        const tot = secs.reduce((a, s) => a + s, 0);
        const how = [], cnt = {};
        for (const r of day) cnt[r.trigger] = (cnt[r.trigger] || 0) + 1;
        for (const t of Object.keys(cnt)) how.push(cnt[t] + ' ' + this.triggerLabel(t).toLowerCase());
        out.push({ key: 'd' + d, day: true, date: d, runs: day, r: agg, how: how.join(', '),
                   dur: secs.length ? (tot < 60 ? tot + 's' : (tot < 3600 ? Math.floor(tot / 60) + 'm ' + (tot % 60) + 's' : Math.floor(tot / 3600) + 'h ' + Math.floor((tot % 3600) / 60) + 'm')) : '-' });
        if (this.histOpen[d]) for (const r of day) out.push({ key: 'r' + r.id, r: r, child: true });
        i = k;
      }
      return out;
    },

    histQuery(page, size) {
      const h = this.hist, q = new URLSearchParams();
      q.set('page', page || h.page); q.set('size', size || h.size);
      for (const k of ['q', 'outcome', 'trigger', 'status', 'from', 'to', 'sort', 'dir']) { if (h[k]) q.set(k, h[k]); }
      return '/api/runs?' + q.toString();
    },

    histPages() { return Math.max(1, Math.ceil(this.histTotal / this.hist.size)); },
    histRangeText() {
      if (!this.histTotal) return this.histAll ? 'No runs match' : '';
      const a = (this.hist.page - 1) * this.hist.size + 1, b = Math.min(this.histTotal, a + this.runs.length - 1);
      const n = x => x.toLocaleString('en-GB');
      return n(a) + '–' + n(b) + ' of ' + n(this.histTotal) + (this.histTotal !== this.histAll ? ' matching' : '') + (this.histTotal === 1 ? ' run' : ' runs');
    },
    histGo(p) {
      const n = Math.min(this.histPages(), Math.max(1, p));
      if (n !== this.hist.page) this.hist.page = n;
    },

    // Exactly the rows on screen, in the order they are on screen -- an export
    // that ignored the filters would be a different document from the one the
    // operator is looking at.
    async exportRunsCsv() {
      const all = await this.runsForExport();
      if (!all) return;
      const rows = [[
        'Date', 'Started (local time)', 'Result', 'Started by', 'Machines drawn', 'More often', 'Passed', 'Passed with warning',
        'Failed', 'Not verified or skipped', 'Pass rate', 'Duration (s)', 'E-mail digest'
      ]];
      for (const r of all) {
        rows.push([
          r.run_date, this.csvDate(r.started_utc), this.runOutcome(r), this.triggerLabel(r.trigger),
          r.selected, r.often_n || 0, r.passed, r.warned, r.failed, r.skipped,
          this.passRateText(r), this.runDurationSec(r), this.digestWord(r.email_status)
        ]);
      }
      this.downloadCsv('SureBackup-runs-' + this.isoDate(new Date()), rows);
    },
    // Every run the filters match, not the page on screen: an export that
    // quietly held 50 of 900 rows would be a different document. A failure says so.
    async runsForExport() {
      try {
        const r = await this.api(this.histQuery(1, 100000));
        if (r && r.rows) return r.rows;
      } catch (_) {}
      this.notify('The export could not be read from the server. Try again.', 'warn');
      return null;
    },

    // One CSV writer for every table that offers an export.
    // The run list as a document: the same rows the CSV holds, in a printed
    // layout of its own (not the console page sent to the printer).
    async exportPdf() {
      const all = await this.runsForExport();
      if (!all) return;
      const tone = r => r.failed > 0 ? 'crit' : (r.warned > 0 ? 'warn' : (r.passed > 0 ? 'ok' : 'idle'));
      const f = this.runsFilterText();
      await this.exportDocPdf({
        kind: 'Verification runs', landscape: true, title: 'Verification runs',
        subtitle: this.plural(all.length, 'run') + (f ? ' · ' + f : ''),
        filename: 'SureBackup-runs-' + this.isoDate(new Date()),
        sections: [{ type: 'table', columns: ['Date', 'Started', 'Result', 'Started by', 'Drawn', 'More often', 'Passed', 'Warned', 'Failed', 'Not verified', 'Pass rate', 'Duration', 'Digest'],
          rows: all.map(r => [this.fmtDay(r.run_date), r.started_utc ? this.fmtTime(new Date(r.started_utc)) : '', { v: this.runOutcome(r), tone: tone(r) },
                              this.triggerLabel(r.trigger), r.selected, r.often_n || 0, r.passed, r.warned, r.failed, r.skipped, this.passRateText(r), this.runDuration(r), this.digestWord(r.email_status)]) }]
      });
    },
    // The open run as a document (31/10/2026), for Save as PDF and E-mail:
    // built on the server like every other export, so it is the run and not
    // whatever the screen happened to show.
    async exportRunPdf() {
      const d = this.runDetail;
      if (!d || !d.run || this.exportBusy || this.runLogBusy) return;
      if (this.runLogOn) {
        const n = this.tRows('runVms', d.vms || [], ['vm_name', 'result', 'lab_name']).length;
        if (n > this.runLogPdfMax) {
          this.notify('A PDF takes the Veeam log of up to ' + this.runLogPdfMax + ' machines; ' + n + ' are listed. Search for the ones you need, or save a CSV.', 'warn');
          return;
        }
      }
      const steps = await this.runSteps(d.run.id);
      if (!steps) return;
      const logs = await this.runLogs(d);
      if (logs) await this.exportDocPdf(this.runDoc(d, steps, logs));
    },
    // "Include Veeam log" in a run's Export menu (25/11/2026): off until the
    // operator asks for it, as it is about 500 lines a machine. Read one
    // machine at a time, so the server answers others in between; the button
    // says how far it is. Null when the run was closed meanwhile.
    runLogOn: false,
    runLogBusy: '',
    runLogPdfMax: 40,
    async runLogs(d) {
      const out = {};
      if (!this.runLogOn) return out;
      const id = d.run.id, vms = this.tRows('runVms', d.vms || [], ['vm_name', 'result', 'lab_name']);
      try {
        for (let i = 0; i < vms.length; i++) {
          if (!this.runDetail || !this.runDetail.run || this.runDetail.run.id !== id) return null;
          this.runLogBusy = 'Veeam log ' + (i + 1) + ' of ' + vms.length;
          try { out[vms[i].id] = await this.api('/api/runvm/' + vms[i].id + '/veeamlog', { quiet: true }); }
          catch (e) { out[vms[i].id] = { Found: false, Why: 'The job log could not be read: ' + (e.message || e), Blocks: [] }; }
        }
      } finally { this.runLogBusy = ''; }
      return out;
    },
    // Every machine's steps in the run (24/11/2026), by run_vm id, for its
    // exports. Null when they could not be read: a file without them would
    // pass for the whole run.
    async runSteps(id) {
      try {
        const out = {};
        for (const x of this.tlList(await this.api('/api/runs/' + id + '/steps', { quiet: true }))) out[x.RunVmId] = this.tlList(x.Steps);
        return out;
      } catch (_) {}
      this.notify('The export could not be read from the server. Try again.', 'warn');
      return null;
    },
    // Why machines of a run failed or were not verified, as its window lists
    // them: those that never started, by their shared reason.
    runReasons(d) {
      const out = [], by = {};
      for (const v of (d && d.vms) || []) {
        if (!v.error_message) continue;
        const idle = !v.lab_name && (v.result === 'Skipped' || v.result === 'NotVerified');
        if (idle && by[v.error_message]) { by[v.error_message].names.push(v.vm_name); continue; }
        const e = Object.assign({}, v, { idle, names: [v.vm_name] });
        if (idle) by[v.error_message] = e;
        out.push(e);
      }
      for (const e of out) e.who = e.names.length > 6 ? e.names.slice(0, 5).join(', ') + ' and ' + (e.names.length - 5) + ' more' : e.names.join(', ');
      return out;
    },
    stepWord(s) { return ({ ok: 'Done', fail: 'Failed', warn: 'Warning', skip: 'Skipped', running: 'Running' })[s.State] || s.Status || ''; },
    runDoc(d, steps, logs) {
      const r = d.run, t = this.runTally(d);
      // The machines as the table lists them: its search and its sort.
      const vms = this.tRows('runVms', d.vms || [], ['vm_name', 'result', 'lab_name']);
      const tone = { Success: 'ok', Warning: 'warn', Failed: 'crit' };
      const word = { Success: 'Passed', Warning: 'Passed, warning', Failed: 'Failed', NotVerified: 'Not verified', Skipped: 'Skipped', NotRunning: 'Not run' };
      const tests = v => {
        const names = [['heartbeat', 'Heartbeat'], ['ping', 'Ping'], ['test_script', 'Application'], ['validation', 'Disk integrity'], ['virus_scan', 'Malware'], ['yara_scan', 'YARA']];
        const ran = names.filter(([k]) => v[k] && !/^(Disabled|NotRunning|None)$/i.test(v[k]));
        const bad = ran.filter(([k]) => /^Failed$/i.test(v[k])).map(([, n]) => n);
        return ran.length ? ran.map(([, n]) => n).join(', ') + (bad.length ? ' (failed: ' + bad.join(', ') + ')' : '') : '-';
      };
      const dur = s => !s ? '-' : (s < 60 ? s + 's' : Math.floor(s / 60) + 'm ' + (s % 60) + 's');
      const when = r.started_utc ? this.fmtDate(r.started_utc) : this.fmtDay(r.run_date);
      const failed = vms.filter(v => v.result === 'Failed' || v.result === 'NotVerified');
      const sections = [
        { type: 'kv', heading: 'The run', items: [
          ['Started', when], ['Started by', this.triggerLabel(r.trigger)], ['Status', ({ completed: 'Completed', aborted: 'Stopped', running: 'Running', failed: 'Failed' })[r.status] || r.status], ['Duration', this.runDuration(r)],
          ['Machines', String(vms.length)], ['Passed', { v: String(t.passed), tone: t.passed ? 'ok' : null }],
          ['Warnings', { v: String(t.warned), tone: t.warned ? 'warn' : null }], ['Failed', { v: String(t.failed), tone: t.failed ? 'crit' : null }],
          ['Not verified or skipped', String(t.skipped)], ['E-mail digest', this.digestWord(r.email_status) || '-']
        ] },
        { type: 'table', heading: 'Every machine', columns: ['Machine', 'Result', 'Tests', 'Lab', 'Restore point', 'Duration'],
          rows: vms.map(v => [v.vm_name + (v.test_frequency === 'often' ? ' (' + this.moWord(v) + ')' : ''), { v: this.bootOnly(v) ? 'Booted only' : (word[v.result] || v.result || '-'), tone: tone[v.result] || null }, tests(v), v.lab_name || '-',
                              v.restore_point_utc ? this.fmtDate(v.restore_point_utc) : '-', dur(v.duration_sec)]) }
      ];
      if (failed.length) sections.push({ type: 'table', heading: 'What went wrong', columns: ['Machine', 'Reason', 'What to do'],
        rows: failed.map(v => [v.vm_name, v.error_message || v.failure_cause || 'No reason was recorded.', v.failure_action || '-']) });
      if (r.notes) sections.push({ type: 'text', heading: 'Notes', text: r.notes });
      for (const v of vms) {
        const l = steps[v.id] || [];
        if (l.length) sections.push({ type: 'table', heading: 'Steps of ' + v.vm_name, columns: ['Started', 'Stage', 'Step', 'Details', 'Result', 'Took'],
          rows: l.map(s => [this.tlClock(s.StartUtc), this.tlPhaseNames[s.Phase] || s.Phase || '', s.Label, s.Detail || '',
                            { v: this.stepWord(s), tone: ({ ok: 'ok', warn: 'warn', fail: 'crit' })[s.State] || 'idle' }, s.DurationSec > 0 ? this.tlDur(s.DurationSec) : '']) });
        const g = logs && logs[v.id];
        if (g) sections.push({ type: 'log', heading: 'Veeam log of ' + v.vm_name, note: g.Found ? g.File : g.Why,
          blocks: this.tlList(g.Blocks).map(b => ({ t: b.Label, lines: this.tlList(b.Lines).map(l => [l.T || '', l.L === 'Error' ? 2 : l.L === 'Warning' ? 1 : 0, Math.min(8, l.D || 0), String(l.X || '')]), more: b.More || 0 })) });
      }
      return { kind: 'Run', landscape: true, title: 'Run of ' + when,
               subtitle: this.plural(vms.length, 'machine') + ' · ' + t.passed + ' passed, ' + t.failed + ' failed',
               filename: 'SureBackup-run-' + r.id + '-' + r.run_date, sections: sections };
    },

    // The open run's machines as a CSV: the rows and the order the table shows
    // (its search and its sort), in the columns and words of the server's own
    // per-run file. Below them, under their own header, every step of each.
    async exportRunCsv() {
      const d = this.runDetail;
      if (!d || !d.run || this.runLogBusy) return;
      const withLog = this.runLogOn;
      const steps = await this.runSteps(d.run.id);
      if (!steps) return;
      const logs = await this.runLogs(d);
      if (!logs) return;
      const r = d.run, rows = this.tRows('runVms', d.vms || [], ['vm_name', 'result', 'lab_name']);
      const word = { Success: 'Passed', Warning: 'Passed, warning', Failed: 'Failed', NotVerified: 'Not verified', NotRunning: 'Did not run', Skipped: 'Skipped' };
      const check = { Success: 'Passed', Warning: 'Passed, warning', Failed: 'Failed', Disabled: 'Off', InProgress: 'Not finished', NotRun: 'Did not run' };
      const c = v => check[v] || v || '';
      const out = [['Run date', 'Machine', 'Result', 'How often', 'Heartbeat', 'Ping', 'Application test', 'Disk integrity', 'Malware scan', 'YARA scan', 'Lab', 'Backup job', 'Restore point (local time)', 'Duration (s)', 'Reason']];
      for (const v of rows) {
        out.push([r.run_date, v.vm_name, this.bootOnly(v) ? 'Booted only' : (word[v.result] || v.result || ''), this.moWord(v), c(v.heartbeat), c(v.ping), c(v.test_script), c(v.validation), c(v.virus_scan), c(v.yara_scan),
                  v.lab_name || '', v.backup_job_name || '', this.csvDate(v.restore_point_utc), v.duration_sec ?? '', v.error_message || '']);
      }
      if (rows.some(v => (steps[v.id] || []).length)) {
        out.push([], ['Steps'], ['Machine', 'Started (local time)', 'Stage', 'Step', 'Details', 'Result', 'Duration (s)', 'Step in Veeam']);
        for (const v of rows) for (const s of steps[v.id] || []) {
          out.push([v.vm_name, s.StartUtc ? this.isoDate(new Date(s.StartUtc)) + ' ' + this.tlClock(s.StartUtc) : '', this.tlPhaseNames[s.Phase] || s.Phase || '', s.Label, s.Detail || '', this.stepWord(s), s.DurationSec ?? '', s.Source === 'veeam' ? s.Raw || '' : '']);
        }
      }
      if (withLog) {
        out.push([], ['Veeam log'], ['Machine', 'Time (local time)', 'Step in Veeam', 'Level', 'Line', 'Log file']);
        for (const v of rows) {
          const g = logs[v.id];
          if (!g) continue;
          if (!g.Found) { out.push([v.vm_name, '', '', '', g.Why || '', '']); continue; }
          for (const b of this.tlList(g.Blocks)) {
            // A line has only its time of day; a block can run past midnight.
            const s0 = new Date(b.StartUtc), t0 = this.tlClock(b.StartUtc);
            const next = new Date(s0.getFullYear(), s0.getMonth(), s0.getDate() + 1);
            for (const l of this.tlList(b.Lines)) out.push([v.vm_name, l.T ? this.isoDate(l.T < t0 ? next : s0) + ' ' + l.T : '', b.Label, l.L || '', String(l.X || ''), g.File || '']);
            if (b.More) out.push([v.vm_name, '', b.Label, '', '(' + b.More + ' more lines in the file)', g.File || '']);
          }
        }
      }
      this.downloadCsv('SureBackup-run-' + r.run_date + '-' + r.id, out);
    },

    // ---- exports: any table or record as a PDF, or by e-mail ----------------
    // The page describes the document as data (see ConvertTo-SbaExportDoc);
    // the server builds and prints it, so the PDF looks the same whoever
    // exports it and nothing on the page can inject markup into it.
    // Exclude / include: its own dialog (see askExclusion).
    exDlg: { open: false, mode: 'exclude', vms: [], reason: '', resolve: null },
    // "Take this lab out of service?" with an optional reason.
    labOff: { open: false, lab: null, reason: '', resolve: null },
    labOffReasons: ['Maintenance on its host', 'Kept for other SureBackup jobs', 'Cache datastore short of space', 'Being rebuilt in Veeam'],
    exReasons: ['Decommissioning', 'Tested separately', 'Known issue', 'Temporarily', 'Not business critical'],
    mailDlg: { open: false, doc: null, to: '', subject: '', note: '', pdf: true, csv: false, busy: false, error: '' },
    exportBusy: false,

    async exportDocPdf(doc) {
      if (this.exportBusy) return;
      this.exportBusy = true;
      try {
        const r = await fetch('/api/export/document', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ doc }) });
        if (!r.ok) {
          let msg = r.status + ' ' + r.statusText;
          try { const j = await r.json(); if (j && j.error) msg = j.error; } catch (_) {}
          throw new Error(msg);
        }
        const href = URL.createObjectURL(await r.blob());
        const a = document.createElement('a');
        a.href = href; a.download = (doc.filename || 'SureBackup-export') + '.pdf';
        document.body.appendChild(a); a.click(); a.remove();
        setTimeout(() => URL.revokeObjectURL(href), 10000);
      } catch (e) {
        this.notify('The PDF could not be created: ' + (e.message || e), 'crit');
      } finally { this.exportBusy = false; }
    },

    openMailDlg(doc) {
      let to = '';
      try { to = localStorage.getItem('sba.exportTo') || ''; } catch (_) {}
      if (!to && this.reportAuto && this.reportAuto.recipients) to = this.reportAuto.recipients.join(', ');
      const hasTable = (doc.sections || []).some(s => s.type === 'table' && s.rows && s.rows.length);
      this.mailDlg = { open: true, doc, to, subject: 'SureBackup Automation - ' + doc.title, note: '', pdf: true, csv: false, hasTable, busy: false, error: '' };
      this.$nextTick(() => this.$refs.mailTo && this.$refs.mailTo.focus());
    },
    mailRecipients() { return Array.from(new Set(String(this.mailDlg.to || '').split(/[,;\s]+/).map(s => s.trim()).filter(Boolean))); },
    async sendMailDlg() {
      const m = this.mailDlg, to = this.mailRecipients();
      const bad = to.filter(s => !this.recipValid(s));
      if (!to.length) { m.error = 'Name at least one recipient.'; return; }
      if (bad.length) { m.error = 'Not an e-mail address: ' + bad.join(', '); return; }
      if (!m.pdf && !m.csv) { m.error = 'Choose what to attach: the PDF, the CSV, or both.'; return; }
      m.busy = true; m.error = '';
      try {
        const r = await this.api('/api/export/mail', { method: 'POST', quiet: true, body: JSON.stringify({
          doc: m.doc, to: to.join(', '), subject: m.subject, note: m.note, pdf: m.pdf, csv: m.csv }) });
        try { localStorage.setItem('sba.exportTo', to.join(', ')); } catch (_) {}
        m.open = false;
        this.notify('Sent to ' + ((r && r.to) || to).join(', ') + '.');
      } catch (e) { m.error = e.message || String(e); }
      finally { m.busy = false; }
    },

    // The machine list as a document: exactly the rows the filters show.
    vmTableDoc() {
      const scope = (this.vmScopes.find(s => s.k === this.vmScope) || {}).label || this.vmScope;
      const f = this.vmFilter, bits = [];
      if (f.result) bits.push('result ' + f.result);
      if (f.verified) bits.push('verified ' + f.verified);
      if (f.job) bits.push('job ' + f.job);
      if (f.vc) bits.push('vCenter ' + f.vc);
      if (f.dc) bits.push('datacenter ' + f.dc);
      if (f.cluster) bits.push('cluster ' + f.cluster);
      if (f.host) bits.push('host ' + f.host);
      if (f.folder) bits.push('folder ' + f.folder);
      if (f.tag) bits.push('tag ' + f.tag);
      if (f.tvc) bits.push('verified in ' + this.placeShort(f.tvc));
      if (f.repo) bits.push('repository ' + f.repo);
      if (f.role) bits.push('role ' + this.roleLabel(f.role));
      if (f.depth) bits.push((f.depth.startsWith('w:') ? 'went no further: ' : 'verified as far as ') + this.depthText(f.depth));
      if (f.freq) bits.push(f.freq === 'overdue' ? 'overdue' : 'how often: ' + this.fqName(f.freq));
      if (this.tbl && this.tbl.vms && this.tbl.vms.q) bits.push('search "' + this.tbl.vms.q + '"');
      // In the order the table shows them, as the CSV does.
      const rows = this.vmOrdered();
      const tone = r => ({ Success: 'ok', Warning: 'warn', Failed: 'crit' })[r] || 'idle';
      return {
        kind: 'Machine list', landscape: true,
        title: 'Virtual machines · ' + scope,
        subtitle: this.plural(rows.length, 'machine') + (bits.length ? ' · ' + bits.join(' · ') : ''),
        filename: 'SureBackup-machines-' + this.vmScope + '-' + this.isoDate(new Date()),
        sections: [{
          type: 'table',
          // The CSV's words for the same columns (23/11/2026); the CSV adds
          // what does not fit on a page (cluster, host, folder, sizes, MoRef).
          columns: ['Machine', 'vCenter', 'Backup job', 'Restore points', 'Result', 'As far as', 'Last tested', 'Verified restore point', 'Role', 'Test frequency', 'Due'],
          rows: rows.map(v => [
            v.name, v.vcenter || '', v.backup_job_name || '', String(v.restore_points ?? ''),
            { v: this.vmVerdict(v).label, tone: v.last_result ? tone(v.last_result) : 'idle' },
            this.depthShown(v) ? this.depthName(v.depth) : '',
            v.last_verified_date ? this.fmtDay(v.last_verified_date) : '',
            this.vmVerifiedRp(v) || '', this.vmRoles(v).map(r => this.roleLabel(r)).join(', '),
            this.vmFreqCell(v), this.vmDueText(v)
          ])
        }]
      };
    },

    // One machine's record as a document: what the open panel shows.
    vmRecordDoc() {
      const d = this.vmDetail; if (!d) return null;
      const v = d.vm, st = this.vmStats();
      const tone = r => ({ Success: 'ok', Warning: 'warn', Failed: 'crit', Passed: 'ok' })[r] || 'idle';
      return {
        kind: 'Machine record',
        title: v.name,
        subtitle: [v.vcenter, v.moref, v.guest_os].filter(Boolean).join(' · '),
        filename: 'SureBackup-machine-' + v.name + '-' + this.isoDate(new Date()),
        sections: [
          { type: 'kv', heading: 'Verification', items: [
            ['Status', v.restorable ? { v: 'Can be verified', tone: 'ok' } : { v: 'Cannot be verified', tone: 'warn' }],
            ['Pass rate', st.rate === null ? '—' : st.rate + '%'],
            ['Verifications', String(st.total)],
            ['Streak', st.streak ? st.streak + (st.kind === 'fail' ? ' failures in a row' : ' passes in a row') : '—'],
            ['Last tested', st.last ? this.fmtDay(st.last.run_date) : 'never'],
            ['Average run', st.avgSec ? this.fmtDuration(st.avgSec) : '—'],
          ]},
          { type: 'kv', heading: 'Machine', items: [
            ['Backup job', v.backup_job_name || '—'],
            ['Restore points', String(v.restore_points ?? '—')],
            ['Newest restore point', v.latest_rp_utc ? this.fmtDate(v.latest_rp_utc) : '—'],
            ['vCPU', String(v.cpu_count ?? '—')],
            ['Memory', v.memory_mib ? this.mib(v.memory_mib) : '—'],
            ['Provisioned', this.bytes(v.provisioned_bytes)],
          ].concat(v.restorable ? [] : [['Why it cannot be verified', v.restorable_reason || 'unknown']]) },
          { type: 'table', heading: 'Verification history', note: d.history.length ? '' : 'This machine has never been verified by the tool.',
            columns: ['Date', 'Result', 'How often', 'Lab', 'Heartbeat', 'Ping', 'Application test', 'Duration', 'Error'],
            rows: d.history.map(h => [
              this.fmtDay(h.run_date), { v: this.bootOnly(h) ? 'Booted only' : h.result, tone: tone(h.result) }, this.moWord(h), h.lab_name || '',
              this.testLabel(h.heartbeat), this.testLabel(h.ping), this.testLabel(h.test_script),
              h.duration_sec ? this.fmtDuration(h.duration_sec) : '', h.error_message || ''
            ]) }
        ]
      };
    },


    // The machine's verifications as a CSV, in the words of its PDF.
    exportRecordCsv() {
      const d = this.vmDetail; if (!d || !d.vm) return;
      const out = [['Machine', 'Date', 'Result', 'How often', 'Lab', 'Heartbeat', 'Ping', 'Application test', 'Disk integrity', 'Malware scan', 'YARA scan', 'Restore point (local time)', 'Duration (s)', 'Error']];
      for (const h of d.history) out.push([d.vm.name, h.run_date, this.bootOnly(h) ? 'Booted only' : h.result, this.moWord(h), h.lab_name || '', this.testLabel(h.heartbeat), this.testLabel(h.ping), this.testLabel(h.test_script),
        this.testLabel(h.validation), this.testLabel(h.virus_scan), this.testLabel(h.yara_scan), this.csvDate(h.restore_point_utc), h.duration_sec ?? '', h.error_message || '']);
      this.downloadCsv('SureBackup-machine-' + d.vm.name + '-' + this.isoDate(new Date()), out);
    },
    // A server-side export (the per-run CSV is built by the API). Anchored
    // and clicked rather than navigated to, so the console is not replaced by
    // a download that the browser then cancels.
    downloadUrl(url) {
      const a = document.createElement('a');
      a.href = url;
      a.rel = 'noopener';
      document.body.appendChild(a);
      a.click();
      a.remove();
    },

    // The inventory, exactly as the table shows it: current scope, current
    // filter, current sort. Exporting the unsorted, unfiltered set would not
    // be the list the operator is looking at.
    exportVmsCsv() {
      const rows = [[
        'Machine', 'vCenter', 'Cluster', 'Host', 'Folder', 'Guest OS', 'vCPU', 'Memory (MiB)', 'Provisioned (GiB)',
        'Backup job', 'Repository', 'Restore points', 'Last tested', 'Verified restore point',
        'Backup job of that restore point', 'Result', 'Verified as far as', 'Role', 'Test frequency', 'Due', 'MoRef'
      ]];
      for (const v of this.vmOrdered()) {
        rows.push([
          v.name, v.vcenter || '', v.vc_cluster || '', v.vc_host || '', this.vmFolderPathText(v), v.guest_os, v.cpu_count, v.memory_mib,
          v.provisioned_bytes ? Math.round(v.provisioned_bytes / 1073741824 * 10) / 10 : '',
          v.backup_job_name, v.repository_name || '', v.restore_points, v.last_verified_date || '',
          this.vmVerifiedRp(v) || '', this.vmVerifiedJob(v) || '',
          this.vmVerdict(v).label, this.depthShown(v) ? this.depthName(v.depth) : '', this.vmRoles(v).map(r => this.roleLabel(r)).join(', '), this.fqName(this.fqOf(v)), this.vmDueText(v), v.moref
        ]);
      }
      this.downloadCsv('SureBackup-machines-' + this.vmScope + '-' + this.isoDate(new Date()), rows);
    },

    // The product's one CSV rule, the twin of ConvertTo-SbaCsvText on the server:
    // a "sep=," first line and a byte-order mark (Excel on a Turkish or German
    // Windows splits on ';' and reads accents wrongly without them), CRLF, quotes
    // around cells with a comma, quote, line break or edge space, and a leading
    // apostrophe on text that begins with = + - @ so a machine name or an error
    // can never run as a spreadsheet formula. Numbers are left alone.
    csvCell(v) {
      let t = (v === null || v === undefined) ? '' : String(v);
      if (t && /^[=+\-@\t\r]/.test(t) && !/^[+-]?\d+([.,]\d+)?$/.test(t)) t = "'" + t;
      return /[",\r\n]|^\s|\s$/.test(t) ? '"' + t.replace(/"/g, '""') + '"' : t;
    },
    // A file name that is safe on Windows and carries nothing but the product, the scope and the day.
    csvFileName(name) {
      const n = String(name || 'SureBackup-export').replace(/\.csv$/i, '').replace(/[\\/:*?"<>|]+/g, '').replace(/\s+/g, '-').slice(0, 120);
      return (n || 'SureBackup-export') + '.csv';
    },
    // Dates in a CSV cell: 2026-11-17 14:05, local time, which Excel reads in any locale.
    csvDate(u) {
      if (!u) return '';
      const d = new Date(u); if (isNaN(d)) return String(u);
      const z = n => String(n).padStart(2, '0');
      return d.getFullYear() + '-' + z(d.getMonth() + 1) + '-' + z(d.getDate()) + ' ' + z(d.getHours()) + ':' + z(d.getMinutes());
    },
    downloadCsv(filename, rows) {
      const csv = 'sep=,\r\n' + rows.map(r => r.map(c => this.csvCell(c)).join(',')).join('\r\n') + '\r\n';
      const blob = new Blob(['\ufeff' + csv], { type: 'text/csv;charset=utf-8' });
      const url = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = url; a.download = this.csvFileName(filename);
      document.body.appendChild(a);
      a.click();
      a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 2000);
    },

    // ---- reports ---------------------------------------------------------

    // run_date is written by the runner in LOCAL time, so the range has to be
    // built in local time too. toISOString() would shift the boundary by the
    // UTC offset and quietly drop or add a day at each end.
    isoDate(d) {
      return d.getFullYear() + '-' +
             String(d.getMonth() + 1).padStart(2, '0') + '-' +
             String(d.getDate()).padStart(2, '0');
    },





    // "1 machine(s)" is the sort of thing that makes a report look generated
    // rather than written, and this paragraph is the part most likely to be
    // pasted into an e-mail.
    plural(n, one, many) {
      return n + ' ' + (n === 1 ? one : (many || one + 's'));
    },



    fmtDuration(sec) {
      if (sec === null || sec === undefined) return '-';
      if (sec < 60) return sec + 's';
      if (sec < 3600) return Math.floor(sec / 60) + 'm ' + (sec % 60) + 's';
      // Round to whole minutes first: 7170 s used to read "1h 60m".
      const min = Math.round(sec / 60);
      return Math.floor(min / 60) + 'h ' + (min % 60) + 'm';
    },




    // Accepts a single role or the stored comma-separated list.
    roleLabel(r) {
      return String(r || '').split(',').filter(Boolean).map(x => this.roleLabels[x] || x).join(', ');
    },

    vmRoles(v) { return String((v && v.role) || '').split(',').filter(Boolean); },


    // Two machines can legitimately share a name here -- a rebuilt VM leaves
    // the old record behind. The MoRef is only worth showing in that case.
    // True once the estate spans more than one vCenter. Drives the extra
    // identifier under a machine name, which is noise on a single-site install.
    //
    // Both are worked out once per loaded list, in prepVms. They used to be
    // computed per row by scanning every machine, which is n-squared: on 500
    // machines, a quarter of a million reads for each of the two, and every
    // row's binding then depended on every other machine in the list.
    // "vc01.corp.local" -> "vc01"; an IP address is kept whole, since its
    // first octet names nothing.
    // Cluster and host a machine runs on, as last read from vCenter.
    vmPlaceTitle(v) { return (v.vc_cluster ? 'Cluster ' + v.vc_cluster + ' · ' : 'No cluster · ') + 'host ' + v.vc_host; },
    // A machine's place, as the parts of one line: vCenter > cluster (or the
    // host when it has none), and the MoRef when its name is not unique.
    vmWhere(v) {
      const out = [];
      // In Folders the vCenter is already the row's place in the tree.
      if (v.vcenter && !this.vmTree()) out.push({ k: 'vc', t: this.vcShort(v.vcenter) });
      if (v.vc_cluster) out.push({ k: 'cl', t: v.vc_cluster });
      else if (v.vc_host) out.push({ k: 'host', t: this.vcShort(v.vc_host) });
      if (this.nameIsAmbiguous(v) && v.moref) out.push({ k: 'mo', t: v.moref });
      // Where it is verified: always with two or more vCenters, else only
      // when a choice sends it somewhere other than its own labs.
      if (this.canChoosePlace()) {
        const t = this.vmTestVc(v);
        if (this.vcKeys().length > 1 || t.from) out.push({ k: 'tv' + (t.from === 'machine' ? ' tv-own' : ''), t: this.placeShort(t.vc, v), tip: 'Verified in ' + this.placeText(t.vc, v) + (t.from === 'machine' ? ' (its own choice)' : '') });
      }
      return out;
    },
    // ---- places to verify in (07/11/2026) -----------------------------------
    // A target is a vCenter key, '<vc>|dc|<name>', '<vc>|cl|<name>' or
    // 'lab|<id>' (see Test-SbaLabInTarget). One vCenter often runs both sites,
    // so a datacenter, a cluster or one lab can be chosen, not only a vCenter.
    placeLabs() { return (this.labs || []).filter(l => l.IsPresent !== false && this.labSupported(l)); },
    // Anything to choose: two or more vCenters, or two or more usable labs.
    canChoosePlace() { return this.vcKeys().length > 1 || this.placeLabs().length > 1; },
    placeTargets() {
      const out = [], byVc = new Map();
      for (const l of this.placeLabs()) {
        const vc = String(l.VCenter || '').toLowerCase();
        if (!byVc.has(vc)) byVc.set(vc, []);
        byVc.get(vc).push(l);
      }
      for (const [vc, labs] of Array.from(byVc.entries()).sort((a, b) => collator.compare(a[0], b[0]))) {
        const g = vc || 'Labs no vCenter claims', list = [];
        if (vc) {
          list.push({ k: vc, t: 'All labs in ' + this.vcShort(vc) });
          const dcs = new Map(), cls = new Map();
          for (const l of labs) {
            if (l.HostDatacenter) dcs.set(String(l.HostDatacenter).toLowerCase(), l.HostDatacenter);
            if (l.HostCluster) cls.set(String(l.HostCluster).toLowerCase(), l.HostCluster);
          }
          for (const [k, n] of Array.from(dcs.entries()).sort()) list.push({ k: vc + '|dc|' + k, t: 'Datacenter ' + n });
          for (const [k, n] of Array.from(cls.entries()).sort()) list.push({ k: vc + '|cl|' + k, t: 'Cluster ' + n });
        }
        // No single labs here (09/11/2026): the lab buttons beside the list
        // pick labs; this list is only for places that grow with new labs.
        if (list.length) out.push({ g: g, list: list });
      }
      return out;
    },
    // <option>s: the leading choices, then the targets grouped by vCenter.
    placeOptionsHtml(lead, selected) {
      const e = x => String(x).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/"/g, '&quot;');
      const opt = o => '<option value="' + e(o.k) + '"' + (selected === o.k ? ' selected' : '') + '>' + e(o.t) + '</option>';
      let h = lead.map(opt).join('');
      for (const grp of this.placeTargets()) h += '<optgroup label="' + e(grp.g) + '">' + grp.list.map(opt).join('') + '</optgroup>';
      return h;
    },
    // A target in words; placeShort for the list's one line.
    placeText(k, v) {
      k = String(k || '').toLowerCase();
      const own = v ? String(v.vcenter || '').toLowerCase() : '';
      if (!k || k === 'own' || (own && k === own)) return 'its own labs';
      if (/^lab\|\d+(,lab\|\d+)+$/.test(k)) return 'labs ' + k.split(',').map(x => { const l = (this.labs || []).find(y => 'lab|' + y.Id === x); return l ? l.Name : 'a lab that no longer exists'; }).join(', ');
      const m = /^lab\|(\d+)$/.exec(k);
      if (m) { const l = (this.labs || []).find(x => String(x.Id) === m[1]); return l ? 'lab ' + l.Name : 'a lab that no longer exists'; }
      const p = k.split('|');
      if (p.length >= 3) {
        const l = (this.labs || []).find(x => String(x.VCenter || '').toLowerCase() === p[0] &&
                                          String(p[1] === 'dc' ? x.HostDatacenter : x.HostCluster || '').toLowerCase() === p.slice(2).join('|'));
        const n = l ? (p[1] === 'dc' ? l.HostDatacenter : l.HostCluster) : p.slice(2).join('|');
        return (p[1] === 'dc' ? 'datacenter ' : 'cluster ') + n + (this.vcKeys().length > 1 ? ' (' + this.vcShort(p[0]) + ')' : '');
      }
      return 'the labs of ' + k;
    },
    // Whether a place (a vCenter, '<vc>|dc|<name>', '<vc>|cl|<name>', 'own',
    // or labs) holds a lab -- the client's Test-SbaLabInTarget (07/11/2026).
    placeHasLab(k, l, v) {
      k = String(k || '').toLowerCase();
      if (!k || !l) return false;
      if (/^lab\|/.test(k)) return k.split(',').includes('lab|' + l.Id);
      const lvc = String(l.VCenter || '').toLowerCase();
      if (k === 'own') return !!v && lvc === String(v.vcenter || '').toLowerCase();
      const p = k.split('|');
      if (lvc !== p[0]) return false;
      if (p.length < 3) return true;
      const want = p.slice(2).join('|');
      return String(p[1] === 'dc' ? l.HostDatacenter : l.HostCluster || '').toLowerCase() === want;
    },
    // "Datacenter X covers: lab A, lab B" -- the place stays a place, so a
    // lab added there later is covered too.
    placeCovers(k, v) {
      const labs = this.placeLabs().filter(l => this.placeHasLab(k, l, v)).map(l => l.Name);
      const what = this.placeText(k, v);
      const name = what.charAt(0).toUpperCase() + what.slice(1);
      return labs.length ? name + ' covers ' + labs.join(', ') + ' today; a lab added there later is covered too.' : name + ' has no usable lab today.';
    },
    // A lab's place in vCenter, in full, for a tooltip.
    labWhereTitle(l) {
      return ['vCenter ' + (l.VCenter || '?'), l.HostDatacenter ? 'datacenter ' + l.HostDatacenter : '', l.HostCluster ? 'cluster ' + l.HostCluster : 'standalone host',
              l.EsxiHost ? 'host ' + l.EsxiHost : ''].filter(Boolean).join(' › ');
    },
    placeShort(k, v) {
      const t = this.placeText(k, v);
      return t.replace(/^(labs|lab|datacenter|cluster|the labs of) /, '');
    },
    // ---- where a machine is verified (06/11/2026) -------------------------
    // Settings > Virtual labs says it per vCenter (placement.testVCenter);
    // a machine may choose for itself in its Tests window (test_vcenter:
    // null = the setting, 'own' = its own vCenter, else a vCenter).
    vcKeys() { return Array.from(new Set((this.config.vcenters || []).map(v => String(v.host || '').trim().toLowerCase()).filter(Boolean))); },
    savedTestVcMap() {
      if (tvcMemo.base !== this._settingsBase) {
        let m = {};
        try { m = (JSON.parse(this._settingsBase || '{}') || {})['placement.testVCenter'] || {}; } catch (_) {}
        tvcMemo = { base: this._settingsBase, map: (m && typeof m === 'object' && !Array.isArray(m)) ? m : {} };
      }
      return tvcMemo.map;
    },
    // Per VM folder too (07/11/2026): placement.testFolder, keyed
    // "vcenter|datacenter/folder/...", covers the folder's subfolders; the
    // deepest rule wins and the machine's own beats it.
    savedTestFolderMap() {
      if (tfMemo.base !== this._settingsBase) {
        let m = {};
        try { m = (JSON.parse(this._settingsBase || '{}') || {})['placement.testFolder'] || {}; } catch (_) {}
        tfMemo = { base: this._settingsBase, map: (m && typeof m === 'object' && !Array.isArray(m)) ? m : {} };
      }
      return tfMemo.map;
    },
    folderKey(vc, parts) {
      vc = String(vc || '').trim().toLowerCase();
      return (vc && parts && parts.length) ? (vc + '|' + parts.map(x => String(x).trim()).join('/')).toLowerCase() : '';
    },
    // The folder rule a machine (or folder) follows: { fk, path, t } or null.
    folderRuleFor(vc, parts) {
      const m = this.savedTestFolderMap();
      if (!parts) return null;
      for (let n = parts.length; n >= 1; n--) {
        const fk = this.folderKey(vc, parts.slice(0, n));
        if (fk && m[fk]) return { fk: fk, path: parts.slice(0, n).join(' / '), t: String(m[fk]).toLowerCase() };
      }
      return null;
    },
    vmTestVc(v) {
      const own = String(v.vcenter || '').toLowerCase(), o = String(v.test_vcenter || '').toLowerCase();
      if (o === 'own') return { vc: own, from: 'machine' };
      if (o) return { vc: o, from: 'machine' };
      const tr = this.tagRuleFor(v);
      if (tr) return { vc: tr.t === 'own' ? own : tr.t, from: 'tag', tag: tr.tag };
      const fr = this.folderRuleFor(own, v._folder);
      if (fr) return { vc: fr.t === 'own' ? own : fr.t, from: 'folder', folder: fr.path };
      const m = this.savedTestVcMap();
      if (own && m[own]) return { vc: String(m[own]).toLowerCase(), from: 'setting' };
      return { vc: own, from: '' };
    },
    vmTestVcTitle(v) {
      const t = this.vmTestVc(v), own = String(v.vcenter || '').toLowerCase();
      const where = t.vc === own ? 'its own labs' : this.placeText(t.vc, v);
      return 'Verified in ' + where + (t.from === 'machine' ? ' (this machine\'s own setting)' : t.from === 'tag' ? ' (set for its tag ' + t.tag + ')' : t.from === 'folder' ? ' (set for its folder ' + t.folder + ')' : t.from === 'setting' ? ' (Settings > Virtual labs)' : '');
    },
    // ---- rules for folders and tags (07/11/2026) ----------------------------
    // placement.testTag: tag key ("category:tag") -> where its machines are
    // verified. tests.groupRules: "folder:<folder key>" | "tag:<tag key>" ->
    // test settings. Per setting: the machine's own, then its tags (first by
    // name), then its folders (deepest first), then the Test Profile -- the
    // same order the server uses (Get-SbaVmGroupTests, Resolve-SbaTestVCenter).
    savedGroup() {
      if (grMemo.base !== this._settingsBase) {
        let all = {};
        try { all = JSON.parse(this._settingsBase || '{}') || {}; } catch (_) {}
        const obj = x => (x && typeof x === 'object' && !Array.isArray(x)) ? x : {};
        grMemo = { base: this._settingsBase, rules: obj(all['tests.groupRules']), tags: obj(all['placement.testTag']) };
      }
      return grMemo;
    },
    vmTagKeys(v) {
      let t = v && v._tags;
      if (!Array.isArray(t)) { try { t = JSON.parse((v && v.vc_tags) || '[]'); } catch (_) { t = []; } }
      return Array.from(new Set((t || []).filter(x => x && x.t).map(x => (String(x.c || '') + ':' + String(x.t)).toLowerCase()))).sort();
    },
    tagRuleFor(v) {
      const m = this.savedGroup().tags;
      for (const k of this.vmTagKeys(v)) if (m[k]) return { tag: k.replace(/^:/, ''), t: String(m[k]).toLowerCase() };
      return null;
    },
    // A machine's test settings from its tags and folders: { values, from }.
    vmGroupTests(v) {
      const rules = this.savedGroup().rules, values = {}, from = {};
      if (!v || !Object.keys(rules).length) return { values, from };
      const order = this.vmTagKeys(v).map(k => ({ key: 'tag:' + k, text: 'tag ' + k.replace(/^:/, '') }));
      const parts = v._folder || [];
      for (let n = parts.length; n >= 1; n--) {
        const fk = this.folderKey(v.vcenter, parts.slice(0, n));
        if (fk) order.push({ key: 'folder:' + fk, text: 'folder ' + parts.slice(0, n).join(' / ') });
      }
      for (const o of order) {
        const r = rules[o.key]; if (!r) continue;
        for (const k of Object.keys(r)) if (!(k in values)) { values[k] = r[k]; from[k] = o.text; }
      }
      return { values, from };
    },
    // The rules dialog of a folder or a tag row.
    grp: { open: false, kind: '', key: '', f: null, tvc: '', multi: false, tests: {}, busy: false, error: '' },
    grpIsOther() { return !!this.grp.tvc && this.grp.tvc !== 'own' && !/^lab\|\d+(,lab\|\d+)*$/.test(this.grp.tvc); },
    grpRuleKey() { return this.grp.kind + ':' + this.grp.key; },
    openGroup(f) {
      if (!this.canEdit) return;
      const kind = f.k === 'tag' ? 'tag' : 'folder', key = kind === 'tag' ? f.tk : f.fk;
      if (!key) return;
      const g = this.savedGroup();
      const tvc = String((kind === 'tag' ? g.tags[key] : this.savedTestFolderMap()[key]) || '').toLowerCase();
      this.grp = { open: true, kind, key, f, tvc, multi: false, other: false, tests: Object.assign({}, g.rules[kind + ':' + key] || {}), busy: false, error: '' };
      this.grpTab = 'tests';
    },
    // What a setting is when the rule leaves it: a parent folder's rule, else the profile.
    grpInh(k) {
      const prof = this.vmtProfile(), rules = this.savedGroup().rules, f = this.grp.f;
      if (this.grp.kind === 'folder' && f && f.parts) {
        for (let n = f.parts.length - 1; n >= 1; n--) {
          const r = rules['folder:' + this.folderKey(f.vc, f.parts.slice(0, n))];
          if (r && k in r) return { v: r[k], from: 'folder ' + f.parts.slice(0, n).join(' / ') };
        }
      }
      return { v: prof[k], from: 'Test Profile' };
    },
    grpTvcInherited() {
      const f = this.grp.f; if (!f) return '';
      if (this.grp.kind === 'tag') return 'its folder or vCenter';
      const own = f.vc, up = this.folderRuleFor(own, (f.parts || []).slice(0, -1));
      if (up) return this.placeText(up.t === 'own' ? '' : up.t) + ' (set for ' + up.path + ')';
      const m = this.savedTestVcMap();
      return (own && m[own]) ? this.placeText(m[own]) + ' (set for ' + this.vcShort(own) + ')' : 'its own labs';
    },
    grpTvcOptionsHtml() {
      const lead = [{ k: '', t: 'As above: ' + this.grpTvcInherited() }, { k: 'own', t: 'Its own labs' }];
      return this.placeOptionsHtml(lead, this.grp.tvc);
    },
    grpPickTvc(val) {
      this.grp.error = '';
      if (val === '__multi') { this.grp.multi = true; if (!/^lab\|/.test(this.grp.tvc)) this.grp.tvc = ''; return; }
      this.grp.multi = false; this.grp.tvc = val;
    },
    grpLabIds() { return /^lab\|/.test(this.grp.tvc) ? this.grp.tvc.split(',').map(x => x.replace(/^lab\|/, '')) : []; },
    grpLabToggle(id) {
      const ids = this.grpLabIds(), s = String(id), order = this.placeLabs().map(l => String(l.Id));
      const next = ids.includes(s) ? ids.filter(x => x !== s) : ids.concat([s]);
      this.grp.tvc = next.sort((a, b) => order.indexOf(a) - order.indexOf(b)).map(x => 'lab|' + x).join(',');
    },
    // The switches: inherit -> on -> off -> inherit.
    grpTiles() {
      const defs = this.vmtSlotDefs.filter(d => d.k).concat([{ L: 'F', k: 'test.disableWindowsFirewall', name: 'Firewall off in the lab' }]);
      return defs.map(d => {
        const set = d.k in this.grp.tests, inh = this.grpInh(d.k), on = set ? !!this.grp.tests[d.k] : !!inh.v;
        return { L: d.L, k: d.k, name: d.name, on, set, sub: set ? (on ? 'On' : 'Off') + ' · this rule' : (on ? 'On' : 'Off') + ' · ' + inh.from };
      });
    },
    grpCycle(k) {
      const t = Object.assign({}, this.grp.tests);
      if (!(k in t)) t[k] = true; else if (t[k] === true) t[k] = false; else delete t[k];
      this.grp.tests = t; this.grp.error = '';
    },
    grpNum(k, raw) {
      const t = Object.assign({}, this.grp.tests);
      if (raw === '' || raw === null) delete t[k]; else t[k] = Number(raw);
      this.grp.tests = t; this.grp.error = '';
    },
    grpText(k, raw) {
      const t = Object.assign({}, this.grp.tests);
      if (!String(raw).trim()) delete t[k]; else t[k] = String(raw).trim();
      this.grp.tests = t;
    },
    grpCount() { return Object.keys(this.grp.tests).length + (this.grp.tvc ? 1 : 0); },
    // Its tabs, as in the Tests window; the dot marks a tab where the rule
    // sets something.
    grpTab: 'tests',
    grpTabs() {
      const t = this.grp.tests, has = ks => ks.some(k => k in t);
      const n = ks => ks.filter(k => k in t).length;
      const tk = this.vmtTabKeys.tests.concat([]), bk = this.vmtTabKeys.boot;
      const fq = this.grpFq(), place = this.grp.tvc ? (this.grp.tvc === 'own' ? 'own labs' : this.placeShort(this.grp.tvc)) : 'as above';
      const tabs = [
        { k: 'tests', name: 'Tests', n: n(tk), sum: n(tk) ? this.plural(n(tk), 'setting') + ' set by this rule' : 'As above' },
        { k: 'boot', name: 'Boot', n: n(bk), sum: n(bk) ? this.plural(n(bk), 'setting') + ' set by this rule' : 'As above' },
        { k: 'where', name: 'Where & how often', n: (fq ? 1 : 0) + (this.grp.tvc ? 1 : 0), sum: !fq && !this.grp.tvc ? 'As above' : (fq ? this.fqName(fq) : 'How often as above') + ' · ' + (this.grp.tvc ? place : 'lab as above') }
      ];
      for (const x of tabs) x.tip = x.sum;
      return tabs;
    },
    // How often, for the machines of this folder or tag (22/11/2026).
    grpFq() { const k = this.grp.tests['rotation.frequency'] || ''; return k && k !== 'often' ? 'normal' : k; },
    grpSetFq(k) {
      const t = Object.assign({}, this.grp.tests);
      if (!k) delete t['rotation.frequency']; else t['rotation.frequency'] = k;
      this.grp.tests = t; this.grp.error = '';
    },
    // What applies without this rule: a parent folder's, else Standard. A tag
    // rule comes before the folders, so for a tag it is each machine's folders.
    grpFqInh() {
      if (this.grp.kind === 'tag') return { k: '', text: 'its folders, else Standard' };
      const i = this.grpInh('rotation.frequency'), k = i.v === 'often' ? 'often' : 'normal';
      return i.v ? { k, text: this.fqLabel(k) + ' · ' + i.from } : { k: 'normal', text: 'Standard' };
    },
    // Its machines: those without a choice of their own follow the rule,
    // the others keep theirs; paused ones stay paused.
    grpFqMachines() {
      const f = this.grp.f; if (!f) return { follow: [], own: 0, paused: 0, n: 0 };
      const ids = new Set(f.pick || []);
      const list = (this.vms || []).filter(v => ids.has(v.id));
      const follow = [];
      let own = 0, paused = 0;
      for (const v of list) {
        if (v.is_excluded) paused++;
        else if (this.fqIsOwn(v)) own++;
        else follow.push(v.id);
      }
      return { follow, own, paused, n: list.length };
    },
    grpFqLine() {
      const m = this.grpFqMachines(); if (!m.n) return '';
      const bits = [this.plural(m.follow.length, 'machine') + ' without a choice of ' + (m.follow.length === 1 ? 'its' : 'their') + ' own'];
      if (m.own) bits.push(m.own + ' with ' + (m.own === 1 ? 'its' : 'their') + ' own, kept');
      if (m.paused) bits.push(m.paused + ' not verified, kept so');
      return bits.join(' · ');
    },
    grpFqRuns() {
      const m = this.grpFqMachines(), k = this.grpFq() || this.grpFqInh().k || 'normal';
      return m.follow.length ? this.fqFoot(k, m.follow) : '';
    },
    async saveGroup() {
      const g = this.grp; if (!g.open || g.busy) return;
      const rules = Object.assign({}, this.savedGroup().rules), rk = this.grpRuleKey();
      if (Object.keys(g.tests).length) rules[rk] = g.tests; else delete rules[rk];
      const body = { 'tests.groupRules': rules };
      if (g.kind === 'tag') { const m = Object.assign({}, this.savedGroup().tags); if (g.tvc) m[g.key] = g.tvc; else delete m[g.key]; body['placement.testTag'] = m; }
      else { const m = Object.assign({}, this.savedTestFolderMap()); if (g.tvc) m[g.key] = g.tvc; else delete m[g.key]; body['placement.testFolder'] = m; }
      this.grp = Object.assign({}, g, { busy: true, error: '' });
      try {
        const fresh = await this.api('/api/settings', { method: 'PUT', quiet: true, body: JSON.stringify(body) });
        const synced = {};
        for (const k of Object.keys(body)) synced[k] = (fresh && fresh[k]) || body[k];
        this.settingsSynced(synced);
        this.grp = Object.assign({}, this.grp, { open: false, busy: false });
        this.notify((g.f ? g.f.name : 'Rules') + ': saved.');
        this.refreshPlanning();
      } catch (e) {
        this.grp = Object.assign({}, this.grp, { busy: false, error: (e && e.message) || 'Could not save.' });
      }
    },
    // The row's button: what its rule sets, in a few words.
    groupRowText(f) {
      const kind = f.k === 'tag' ? 'tag' : 'folder', key = kind === 'tag' ? f.tk : f.fk;
      if (!key) return '';
      const g = this.savedGroup(), tvc = kind === 'tag' ? g.tags[key] : this.savedTestFolderMap()[key];
      const r = g.rules[kind + ':' + key] || {}, n = Object.keys(r).filter(k => k !== 'rotation.frequency').length, out = [];
      if (r['rotation.frequency']) out.push(this.fqName(r['rotation.frequency']));
      if (tvc) out.push('in ' + (String(tvc) === 'own' ? 'own labs' : this.placeShort(String(tvc))));
      if (n) out.push(this.plural(n, 'test setting'));
      return out.join(' · ');
    },
    // The "Verified in" filter: the places the machines go to.
    vmTvcKeys() {
      const s = new Set();
      for (const v of (this.vms || [])) s.add(this.vmTestVc(v).vc);
      return Array.from(s).filter(Boolean).sort();
    },
    // The folder rules, for Settings > Virtual labs.
    folderRules() {
      const m = this.settings['placement.testFolder'];
      if (!m || typeof m !== 'object') return [];
      return Object.keys(m).sort().map(k => { const i = k.indexOf('|'); return { k: k, vc: k.slice(0, i), path: k.slice(i + 1).split('/').join(' / '), t: String(m[k]) }; });
    },
    // Folders and tags with their own lab choice, as one list (08/11/2026).
    choiceRules() {
      const out = this.folderRules().map(r => ({ kind: 'folder', k: r.k, vc: r.vc, label: r.path, t: r.t }));
      const m = this.settings['placement.testTag'];
      if (m && typeof m === 'object') {
        for (const k of Object.keys(m).sort()) {
          const i = k.indexOf(':'), c = k.slice(0, i), tag = k.slice(i + 1);
          out.push({ kind: 'tag', k: k, vc: '', label: (c ? c + ': ' : '') + tag, t: String(m[k]) });
        }
      }
      return out;
    },
    dropChoiceRule(r) {
      if (r.kind === 'folder') { this.dropFolderRule(r.k); return; }
      const m = Object.assign({}, this.settings['placement.testTag'] || {});
      delete m[r.k];
      this.settings['placement.testTag'] = m;
    },
    // ---- Settings > Virtual labs, "Where machines are verified" (17/11/2026) ----
    // One list, from -> tested in: a row per vCenter, then a row per folder or
    // tag rule. Each row's destination is one button that opens a small panel
    // (own labs / labs / a whole place). Saved with the page's Save bar.
    routeOpenId: '', routeAddOpen: false, routeAddQ: '', routeAddTab: 'folder',
    routeRows() {
      const multi = this.vcKeys().length > 1;
      const rows = this.vcKeys().map(k => ({ id: 'vc:' + k, kind: 'vc', k: k, vc: k, label: 'All machines', sub: 'in vCenter ' + this.vcShort(k), title: k }));
      for (const r of this.choiceRules()) {
        rows.push({ id: r.kind + ':' + r.k, kind: r.kind, k: r.k, vc: r.vc, title: r.kind === 'folder' ? r.vc : '',
                    label: r.kind === 'folder' && multi ? this.vcShort(r.vc) + ' / ' + r.label : r.label });
      }
      return rows;
    },
    // One picker for every place a lab is chosen (20/11/2026): the rows
    // here, a machine's Tests window ('vm') and a folder's or tag's rules
    // ('grp'). Those two add "as set above" (their value '') to own labs
    // ('own'), labs and a whole place; everything else is the same code.
    routeRowVm() { const v = this.vmtVm; return { id: 'vm', kind: 'vm', vc: String((v && v.vcenter) || '').toLowerCase() }; },
    routeRowGrp() { const f = this.grp && this.grp.f; return { id: 'grp', kind: 'grp', vc: String((f && f.vc) || '').toLowerCase() }; },
    routeRaw(r) { return r.kind === 'vm' ? String(this.vmtTvc || '') : String((this.grp && this.grp.tvc) || ''); },
    routeHasInherit(r) { return r.kind === 'vm' || r.kind === 'grp'; },
    routeIsInherit(r) { return this.routeHasInherit(r) && !this.routeRaw(r); },
    routeInheritText(r) {
      if (r.kind === 'vm') { const t = (this.vmtTvcOptions()[0] || {}).t || ''; return 'As set in Settings: ' + t.replace(/^[^:]*:\s*/, ''); }
      return 'As above: ' + this.grpTvcInherited();
    },
    routeBusy(r) { return r.kind === 'vm' ? !!this.vmTestsBusy : r.kind === 'grp' ? !!(this.grp && this.grp.busy) : false; },
    routeSetInherit(r) {
      if (r.kind === 'vm') { this.vmtTvc = ''; this.vmTestsError = ''; }
      else if (r.kind === 'grp') { this.grp.tvc = ''; this.grp.error = ''; }
    },
    routeVal(r) {
      if (this.routeHasInherit(r)) { const t = this.routeRaw(r); return t.toLowerCase() === 'own' ? '' : t; }
      if (r.kind === 'vc') return String(this.testVcOf(r.k) || '').toLowerCase();
      const m = this.settings[r.kind === 'folder' ? 'placement.testFolder' : 'placement.testTag'];
      const t = String((m && typeof m === 'object' && m[r.k]) || '').toLowerCase();
      return t === 'own' ? '' : t;
    },
    // The places a row can pick besides its own labs. A row's own vCenter is
    // left out: choosing all of its labs is the same as "Own labs", and two
    // buttons for one thing read as two things.
    routeTargets(r) {
      const own = String(r.vc || '').toLowerCase();
      return this.placeTargets().map(g => ({ g: g.g, list: g.list.filter(o => o.k !== own) })).filter(g => g.list.length);
    },
    // The page's opening lines, worked out from what is chosen below: where
    // the choices send machines, and what happens to all the others.
    labsPlaceLines() {
      const multi = this.vcKeys().length > 1, out = [];
      for (const r of this.routeRows()) {
        if (this.routeIsOwn(r)) continue;
        const who = r.kind === 'vc' ? (multi ? 'Machines in vCenter ' + this.vcShort(r.k) : 'All machines')
                  : r.kind === 'folder' ? 'Machines in folder ' + r.label : 'Machines tagged ' + r.label;
        out.push({ who: who, to: this.routeText(r) });
      }
      return out;
    },
    labsPlaceLead() {
      return this.labsPlaceLines().length ? 'Your choices:' : 'Where machines are verified, and how much each lab can hold.';
    },
    // After the list: what happens to every machine it does not name.
    labsPlaceRest() {
      if (!this.labsPlaceLines().length) return '';
      const vcs = this.routeRows().filter(r => r.kind === 'vc');
      if (vcs.length && vcs.every(r => !this.routeIsOwn(r))) return '';
      return 'Every other machine uses its own labs.';
    },
    routeIsOwn(r) { if (this.routeIsInherit(r)) return false; const t = this.routeVal(r); return !t || t.toLowerCase() === String(r.vc || '').toLowerCase(); },
    routeLabIds(r) { const t = this.routeVal(r); return /^lab\|/.test(t) ? t.split(',').map(x => x.replace(/^lab\|/, '')) : []; },
    routeText(r) {
      if (this.routeIsInherit(r)) return this.routeInheritText(r);
      if (this.routeIsOwn(r)) return 'Own labs';
      const t = this.routeVal(r);
      if (/^lab\|/.test(t)) return this.routeLabIds(r).map(id => { const l = (this.labs || []).find(x => String(x.Id) === id); return l ? l.Name : 'a lab that no longer exists'; }).join(', ');
      const s = this.placeText(t, { vcenter: r.vc });
      return s.charAt(0).toUpperCase() + s.slice(1);
    },
    routeSet(r, t) {
      t = String(t || '');
      if (r.kind === 'vm') { this.vmtTvc = t || 'own'; this.vmTestsError = ''; return; }
      if (r.kind === 'grp') { this.grp.tvc = t || 'own'; this.grp.error = ''; return; }
      if (r.kind === 'vc') { this.setTestVc(r.k, t); return; }
      const key = r.kind === 'folder' ? 'placement.testFolder' : 'placement.testTag';
      const m = Object.assign({}, this.settings[key] || {});
      m[r.k] = t || 'own';
      this.settings[key] = m;
    },
    routeLabToggle(r, id) {
      const ids = this.routeLabIds(r), s = String(id), order = this.placeLabs().map(l => String(l.Id));
      const next = ids.includes(s) ? ids.filter(x => x !== s) : ids.concat([s]);
      // The last lab unticked goes back to the default: own labs for a row
      // here, "as set above" for a machine or a folder.
      if (!next.length && this.routeHasInherit(r)) { this.routeSetInherit(r); return; }
      this.routeSet(r, next.sort((a, b) => order.indexOf(a) - order.indexOf(b)).map(x => 'lab|' + x).join(','));
    },
    routeToggle(r) { this.routeAddOpen = false; this.routeOpenId = this.routeOpenId === r.id ? '' : r.id; },
    routeDrop(r) { if (this.routeOpenId === r.id) this.routeOpenId = ''; this.dropChoiceRule({ kind: r.kind, k: r.k }); },
    // What a rule can be made for: the vCenter folders and the vSphere tags the
    // machines are in, without a rule yet, each with how many machines it holds
    // (a folder holds those in its subfolders too). One tab shows one kind.
    routeSources(all) {
      const multi = this.vcKeys().length > 1, have = new Set(this.choiceRules().map(r => r.kind + ':' + r.k));
      const out = new Map(), q = String(this.routeAddQ || '').trim().toLowerCase();
      const put = (id, o) => { const e = out.get(id); if (e) e.n++; else if (!have.has(id)) out.set(id, Object.assign(o, { n: 1 })); };
      for (const v of (this.vms || [])) {
        const vc = String(v.vcenter || '').toLowerCase();
        if (v._folder) for (let i = 1; i <= v._folder.length; i++) {
          const k = this.folderKey(v.vcenter, v._folder.slice(0, i));
          if (k) put('folder:' + k, { kind: 'folder', k: k, label: (multi ? this.vcShort(vc) + ' / ' : '') + v._folder.slice(0, i).join(' / ') });
        }
        for (const g of (v._tags || [])) {
          const k = (String(g.c || '') + ':' + String(g.t || '')).toLowerCase();
          put('tag:' + k, { kind: 'tag', k: k, label: (g.c ? g.c + ': ' : '') + g.t });
        }
      }
      return Array.from(out.values()).filter(s => (all || s.kind === this.routeAddTab) && (!q || s.label.toLowerCase().includes(q)))
        .sort((a, b) => (a.kind === b.kind ? 0 : a.kind === 'folder' ? -1 : 1) || collator.compare(a.label, b.label));
    },
    // Opens on the kind that has something to offer.
    routeAddToggle() {
      this.routeAddOpen = !this.routeAddOpen; this.routeOpenId = ''; this.routeAddQ = '';
      if (this.routeAddOpen) {
        this.routeAddTab = 'folder';
        if (!this.routeSources().length && this.routeSources(true).some(x => x.kind === 'tag')) this.routeAddTab = 'tag';
      }
    },
    routeAdd(s) {
      const key = s.kind === 'folder' ? 'placement.testFolder' : 'placement.testTag';
      const m = Object.assign({}, this.settings[key] || {});
      m[s.k] = 'own';
      this.settings[key] = m;
      this.routeAddOpen = false; this.routeAddQ = '';
      this.routeOpenId = s.kind + ':' + s.k;
    },
    dropFolderRule(k) {
      const m = Object.assign({}, this.settings['placement.testFolder'] || {});
      delete m[k];
      this.settings['placement.testFolder'] = m;
    },
    // The setting being edited on the Settings page.
    testVcOf(k) { const m = this.settings['placement.testVCenter']; return (m && typeof m === 'object' && m[k]) || ''; },
    setTestVc(k, t) {
      const cur = this.settings['placement.testVCenter'];
      const m = Object.assign({}, (cur && typeof cur === 'object' && !Array.isArray(cur)) ? cur : {});
      if (t && t !== k) m[k] = t; else delete m[k];
      this.settings['placement.testVCenter'] = m;
    },
    vmWhereTitle(v) {
      const nl = String.fromCharCode(10), lines = [];
      if (v.vcenter) lines.push('vCenter: ' + v.vcenter);
      lines.push('Cluster: ' + (v.vc_cluster || 'none (standalone host)'));
      if (v.vc_host) lines.push('Host: ' + v.vc_host);
      if (v._folder) lines.push('Folder: ' + v._folder.join(' / '));
      if (this.vcKeys().length > 1) lines.push(this.vmTestVcTitle(v));
      return lines.join(nl);
    },
    vcShort(vc) {
      const s = String(vc || '');
      return /^\d+\.\d+\.\d+\.\d+$/.test(s) ? s : s.split('.')[0];
    },

    nameIsAmbiguous(v) { return !!(v && v._dup); },

    // ---- session ---------------------------------------------------------

    async loadAuth() {
      try {
        const st = await this.api('/api/auth/state');
        this.bootstrap = !!st.bootstrap;
        this.authed    = !!st.authenticated;
        this.me        = st.user || null;
        if (this.me && this.me.Theme) this.applyAccent(this.me.Theme);
        this.policy    = st.policy || null;
        this.authVersion = st.version || '';
      } catch (_) {
        this.authed = false;
      }
    },

    // Everything a signed-in console needs. Split out of init() because a
    // sign-in has to run exactly the same sequence without a page reload.
    async loadApp() {
      // The wizard decision depends on exactly these three, so they are asked
      // for first and the answer is acted on the moment they land. It used to
      // be the last line of this function -- behind the summary, the labs,
      // health, alerts, the rotation and the next-run plan. The listener
      // serves one request at a time, so that was the better part of ten
      // round trips, and the operator sat in front of an empty dashboard for
      // several seconds before anything offered to explain it.
      //
      // Landing on the machine list (F5 there, a bookmark) asks for it before
      // anything else. It never used to be asked for at all on that path:
      // the page came from the address bar rather than through go(), and the
      // table sat empty until the operator clicked away and back.
      if (this.page === 'vms') this.loadVms();
      this.idleStay();
      await Promise.all([this.loadSettings(), this.loadConfig(), this.loadSetup()]);
      if (this.canEdit && this.wizNeeded() && !this.settings['setup.wizardDismissed']) this.wizOpen();

      await this.loadSummary();
      await this.loadLabs();
      this.loadSandboxes();
      await this.loadRotation();
      this.planQuota = this.rotation ? this.rotation.EvaluatedQuota : 1;
      this.loadNextRun(true);
      if (this.canEdit) this.loadUsers();
      // Last, because they only feed the two badges in the sidebar, and they
      // are the two requests that reach out to VBR, vCenter and SMTP. On a
      // listener that answers one request at a time, whatever is queued
      // behind them waits for all of that.
      this.loadHealth();
      this.loadAlerts(true);

      // A run started by the Scheduled Task, or by another browser, or before
      // this page was opened, is just as worth watching as one started here.
      // It opens minimised so it never steals a page the operator chose.
      // Same for an inventory refresh started before this page was loaded;
      // and the inventory's clock from then on.
      this.loadInvStatus();
      // Once per page, not once per sign-in: loadApp runs again on each.
      if (!this._invTimer) {
        this._invTimer = setInterval(() => {
          if (document.visibilityState === 'visible' && this.authed) this.loadInvStatus();
        }, 30000);
      }
      if (this.summary && this.summary.activeRunId) {
        this.live.open = true;
        this.live.mini = true;
        this.watchRunQuietly();
      }
      // A viewer landing on an administrator's page (a stale bookmark, a
      // shared link) is put somewhere they can actually read.
      if (!this.canEdit && this.adminPages.includes(this.page)) { this.go('dashboard'); return; }
      // The landing page's own data. The machine list was asked for first,
      // at the top of this function, and users are already loaded above.
      if (!['vms', 'users', 'dashboard'].includes(this.page)) this.loadPageData(this.page);
    },

    // The sign-in fields are left before the form goes away (22/11/2026):
    // Chrome's list of saved accounts is a window of its own, and when the
    // field it hangs from is hidden under it, Windows Chrome leaves it in the
    // top-left corner of the page as a white box. Leaving the field closes it.
    authBlur() { try { const el = document.activeElement; if (el && el.blur && el.closest && el.closest('.auth-panel')) el.blur(); } catch (_) {} },
    // The browser's own "Please fill out this field" is not used (23/11/2026):
    // it is a native window too, both as the bubble and as the hover tip of an
    // empty required field, and it is what stayed in the corner after sign-in.
    authMissing() {
      const f = this.loginForm;
      if (!String(f.username || '').trim()) return this.authFocus('au', 'Enter your user name.');
      if (!f.password) return this.authFocus('ap', 'Enter your password.');
      return false;
    },
    authFocus(id, msg) { this.authError = msg; const el = document.getElementById(id); if (el) el.focus(); return true; },
    async doLogin() {
      this.authError = '';
      if (this.authMissing()) return;
      this.authBlur();
      this.busy = true;
      try {
        const r = await this.api('/api/auth/login', {
          method: 'POST',
          body: JSON.stringify({ username: this.loginForm.username, password: this.loginForm.password })
        });
        this.me = r.user;
        this.authed = true;
        if (this.me && this.me.Theme) this.applyAccent(this.me.Theme);
        const temp = this.loginForm.password;
        this.loginForm = { username: '', password: '', confirm: '', displayName: '' };
        if (this.me && this.me.MustChange) {
          this.openPwForced();
          this.pwDlg = Object.assign({}, this.pwDlg, { current: temp });
          return;
        }
        await this.loadApp();
        this.notify('Signed in as ' + (this.me.DisplayName || this.me.Username), 'ok');
      } catch (e) {
        this.authError = e.message || 'Sign-in failed.';
      } finally {
        this.busy = false;
      }
    },

    async doBootstrap() {
      this.authError = '';
      if (this.authMissing()) return;
      this.authBlur();
      if (this.loginForm.password !== this.loginForm.confirm) {
        this.authError = 'The two passwords do not match.';
        return;
      }
      this.busy = true;
      try {
        const r = await this.api('/api/auth/bootstrap', {
          method: 'POST',
          body: JSON.stringify({
            username: this.loginForm.username,
            password: this.loginForm.password,
            displayName: this.loginForm.displayName
          })
        });
        this.me = r.user;
        this.authed = true;
        this.bootstrap = false;
        this.loginForm = { username: '', password: '', confirm: '', displayName: '' };
        await this.loadApp();
        this.notify('Administrator created. Welcome.', 'ok');
      } catch (e) {
        this.authError = e.message || 'Could not create the account.';
      } finally {
        this.busy = false;
      }
    },

    // ---- idle sign-out ---------------------------------------------------
    // Set by an administrator on the Users page. Measured here, in the
    // browser, because the console polls the server every few seconds and
    // that would count as activity for ever. A keypress, click, scroll or
    // touch is activity; a mouse that moves is too. Other tabs of the same
    // browser share the clock through localStorage, so working in one tab
    // does not sign out the one beside it.
    idleMinutes() {
      const m = Number(this.settings && this.settings['security.idleLogoutMinutes']);
      return (m >= 10 && m <= 120) ? m : 120;   // 120 is the ceiling; there is no "never"
    },

    idleStart() {
      const touch = () => {
        if (this.idleWarn) return;            // the warning asks for a click on its button
        const now = Date.now();
        if (now - this._idleLast < 1000) return;
        this._idleLast = now;
        try { localStorage.setItem('sba.lastActive', String(now)); } catch (_) {}
      };
      for (const ev of ['mousemove', 'mousedown', 'keydown', 'wheel', 'scroll', 'touchstart'])
        window.addEventListener(ev, touch, { passive: true, capture: true });
      setInterval(() => this.idleCheck(), 1000);
    },

    idleCheck() {
      const limit = this.idleMinutes() * 60000;
      if (!this.authed) { this.idleWarn = 0; return; }
      let last = this._idleLast;
      try { last = Math.max(last, Number(localStorage.getItem('sba.lastActive')) || 0); } catch (_) {}
      const left = limit - (Date.now() - last);
      if (left <= 0) { this.idleSignOut(); return; }
      this.idleWarn = left <= 60000 ? Math.ceil(left / 1000) : 0;
    },

    idleStay() {
      this.idleWarn = 0;
      this._idleLast = Date.now();
      try { localStorage.setItem('sba.lastActive', String(this._idleLast)); } catch (_) {}
    },

    async idleSignOut() {
      const mins = this.idleMinutes();
      this.idleWarn = 0;
      await this.doLogout();
      this.authError = 'You were signed out after ' + mins + ' minutes without activity.';
      this.idleStay();   // the clock starts again at the next sign-in
    },

    async doLogout() {
      try { await this.api('/api/auth/logout', { method: 'POST', body: '{}' }); } catch (_) {}
      this.authed = false;
      this.me = null;
      this.users = [];
      // The run and refresh docks sit outside the app shell, so they do not
      // hide with it; without this a live run stayed in the corner of the
      // sign-in screen, still polling. Signing back in picks the run up again.
      this.closeRunDock();
      this.refresh.open = false;
      this.sbDocks = [];
      // The next person at this browser does not inherit the inventory.
      this.dropVmCache();
      this.setVms(this.prepVms([]));
      vmShownScope = null;
      this.authError = '';
      this.page = 'dashboard';
    },

    openPassword() { this.openPwSelf(); },

    // ---- users -----------------------------------------------------------

    adminPages: ['schedule', 'tests', 'notify', 'connections', 'users', 'settings'],
    // System & Diagnostics: the health board, and (administrators) the audit log.
    sysSec: 'health',
    sysGo(id) {
      if (id === 'audit' && !this.canEdit) return;
      this.sysSec = id;
      this._hash = id === 'audit' ? 'system/audit' : 'system';
      history.replaceState(null, '', '#' + this._hash);
      if (id === 'audit') this.loadAudit();
    },

    // ---- settings --------------------------------------------------------

    // The Settings page's tabs, one per section, in order. The icons are the
    // ones these pages had in the menu (inner SVG, drawn by setIco).
    setTabs: [
      { id: 'schedule', title: 'Schedule & rotation', ico: '<rect x="3.5" y="5.5" width="17" height="15" rx="2.2"/><path d="M8 3.4v4M16 3.4v4M3.5 10.3h17"/><path d="M12 13.2v2.9l2 1.2"/>' },
      { id: 'tests', title: 'Test profile', ico: '<path d="M4.5 7.5h15M4.5 12.5h15M4.5 17.5h15"/><circle cx="9" cy="7.5" r="2.1"/><circle cx="15" cy="12.5" r="2.1"/><circle cx="8" cy="17.5" r="2.1"/>' },
      { id: 'labs', title: 'Virtual labs', ico: '<path d="M10 3.8v5.1L5 17.2A2 2 0 0 0 6.7 20.2h10.6a2 2 0 0 0 1.7-3L14 8.9V3.8"/><path d="M9 3.8h6"/><path d="M7.4 14.4h9.2"/>' },
      { id: 'connections', title: 'Connections', ico: '<path d="M10.2 13.8a3.9 3.9 0 0 0 5.6 0l2.5-2.5a3.9 3.9 0 0 0-5.6-5.6l-1.1 1.1"/><path d="M13.8 10.2a3.9 3.9 0 0 0-5.6 0l-2.5 2.5a3.9 3.9 0 0 0 5.6 5.6l1.1-1.1"/>' },
      { id: 'notify', title: 'Notifications', ico: '<rect x="3.2" y="5.5" width="17.6" height="13" rx="2.2"/><path d="M3.8 7.4l8.2 5.8 8.2-5.8"/>' },
      { id: 'security', title: 'Sign-in', ico: '<rect x="5" y="10.5" width="14" height="10" rx="2"/><path d="M8.2 10.5V7.6a3.8 3.8 0 0 1 7.6 0v2.9"/><path d="M12 14.6v2.2"/>' },
      { id: 'data', title: 'Database & logs', ico: '<ellipse cx="12" cy="6" rx="7" ry="2.6"/><path d="M5 6v12c0 1.4 3.1 2.6 7 2.6s7-1.2 7-2.6V6M5 12c0 1.4 3.1 2.6 7 2.6s7-1.2 7-2.6"/>' }
    ],
    setIco(it) {
      return '<svg viewBox="0 0 24 24" width="15" height="15" aria-hidden="true" stroke="currentColor" fill="none" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">' + it.ico + '</svg>';
    },
    // The open page's menu icon, the same way behind the top bar.
    navArt: {"dashboard": "<path d=\"M4 16.5a8 8 0 1 1 16 0\"/><path d=\"M12 16.5l3.6-4.2\"/><path d=\"M4 16.5h2M18 16.5h2M12 8.5v-2\"/>", "history": "<circle cx=\"12\" cy=\"12.5\" r=\"7.5\"/><path d=\"M12 8.3v4.4l2.9 1.8\"/>", "alerts": "<path d=\"M6.6 10.2a5.4 5.4 0 0 1 10.8 0c0 3.9 1.4 5.3 1.4 5.3H5.2s1.4-1.4 1.4-5.3Z\"/><path d=\"M10.1 18.3a2 2 0 0 0 3.8 0\"/>", "reports": "<path d=\"M4.5 19.5h15\"/><path d=\"M7 16v-4M11 16V8M15 16v-6M19 16V6\"/>", "vms": "<rect x=\"3.5\" y=\"4.5\" width=\"17\" height=\"6\" rx=\"1.6\"/><rect x=\"3.5\" y=\"13.5\" width=\"17\" height=\"6\" rx=\"1.6\"/><path d=\"M7 7.5h.01M7 16.5h.01\"/>", "labs": "<path d=\"M10 3.8v5.1L5 17.2A2 2 0 0 0 6.7 20.2h10.6a2 2 0 0 0 1.7-3L14 8.9V3.8\"/><path d=\"M9 3.8h6\"/><path d=\"M7.4 14.4h9.2\"/>", "settings": "<circle cx=\"12\" cy=\"12\" r=\"3\"/><path d=\"M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z\"/>", "users": "<circle cx=\"9.6\" cy=\"9.2\" r=\"3.3\"/><path d=\"M3.9 19.4a5.9 5.9 0 0 1 11.4 0\"/><path d=\"M16.2 6.6a3.2 3.2 0 0 1 0 5.6\"/><path d=\"M17.4 14.2a5.6 5.6 0 0 1 2.9 5.2\"/>", "system": "<rect x=\"3.5\" y=\"4.8\" width=\"17\" height=\"14.4\" rx=\"2.2\"/><path d=\"M6.8 12.3h2.6l1.5-3.1 2.1 6 1.5-2.9h2.7\"/>"},
    pageArt() {
      const p = this.navArt[this.page];
      return p ? '<svg viewBox="0 0 24 24" width="78" height="78" stroke="currentColor" fill="none" stroke-width="1.1" stroke-linecap="round" stroke-linejoin="round">' + p + '</svg>' : '';
    },
    // The open tab's icon, large and faint behind its heading (31/10/2026).
    setArt(id) {
      const t = this.setTabs.find(x => x.id === id);
      return t ? '<svg viewBox="0 0 24 24" width="66" height="66" stroke="currentColor" fill="none" stroke-width="1.15" stroke-linecap="round" stroke-linejoin="round">' + t.ico + '</svg>' : '';
    },
    setSec: 'schedule',
    _hash: '',
    // ---- unsaved changes ---------------------------------------------------
    // Nothing a setting's field does is saved by itself (27/10/2026): each
    // kind of setting is compared with what was last loaded, the tabs say
    // which hold changes, and saveAll / discardAll act on all of them.
    saveBusy: false,
    _smtpBase: '',
    _cfgBase: '',
    smtpKey(x) {
      const j = v => Array.isArray(v) ? v.join(',') : String(v || '');
      const norm = v => j(v).split(/[,;]/).map(t => t.trim()).filter(Boolean).join(',');
      return x ? JSON.stringify([x.Host || '', Number(x.Port) || 0, !!x.UseSsl, !!x.AuthRequired, x.Username || '', x.From || '', norm(x.To), norm(x.Cc)]) : '';
    },
    cfgKey(c) { return c ? JSON.stringify({ run: c.run || null, logging: c.logging || null }) : ''; },
    // The settings keys that differ from what was loaded, each with its tab.
    changedSettingKeys() {
      let base = {};
      try { base = JSON.parse(this._settingsBase || '{}'); } catch (_) {}
      return Object.keys(this.settings || {}).filter(k => JSON.stringify(this.settings[k]) !== JSON.stringify(base[k]));
    },
    settingTab(k) {
      if (/^(rotation|run)\./.test(k)) return 'schedule';
      if (/^(test|verify|screens)\./.test(k)) return 'tests';
      if (/^(placement|lab|sandbox)\./.test(k)) return 'labs';
      if (/^(notify|alert|smtp)\./.test(k)) return 'notify';
      if (/^security\./.test(k)) return 'security';
      if (/^(backup|log)/.test(k)) return 'data';
      if (/^inventory\./.test(k)) return 'connections';
      return 'schedule';
    },
    schedDirty() {
      const t = this.schedule && this.schedule.task;
      if (!t) return false;
      const user = (this.runAsDraft || '').trim() || 'SYSTEM';
      return (t.TimeOfDay || '') !== (this.runTimeDraft || '').trim() ||
             (t.RunAsUser || 'SYSTEM').toUpperCase() !== user.toUpperCase() || !!this.runAsPassword;
    },
    // Each kind of change, what it belongs to, and how it is saved. Order is
    // the order of saving.
    pendingGroups() {
      if (!this.canEdit) return [];
      const out = [];
      const keys = this.changedSettingKeys();
      if (keys.length) out.push({ id: 'settings', tabs: [...new Set(keys.map(k => this.settingTab(k)))] });
      if (this.smtp && this._smtpBase && this.smtpKey(this.smtp) !== this._smtpBase) out.push({ id: 'smtp', tabs: ['notify'] });
      if (this.config && this._cfgBase && this.cfgKey(this.config) !== this._cfgBase) {
        const b = JSON.parse(this._cfgBase), tabs = [];
        if (JSON.stringify(this.config.run || null) !== JSON.stringify(b.run)) tabs.push('schedule');
        if (JSON.stringify(this.config.logging || null) !== JSON.stringify(b.logging)) tabs.push('data');
        out.push({ id: 'config', tabs });
      }
      const bk = this.maint && this.maint.Backup;
      if (bk && (String(this.backupTimeDraft || '') !== String(bk.Time || '') || Number(this.backupKeepDraft) !== Number(bk.Keep))) out.push({ id: 'backup', tabs: ['data'] });
      if (this.schedDirty()) out.push({ id: 'schedule', tabs: ['schedule'] });
      if (this.rotation && this.quotaDraft !== this.rotation.EvaluatedQuota) out.push({ id: 'quota', tabs: ['schedule'] });
      if (this.inv && this.inv.intervalMinutes !== undefined && Number(this.invIntervalDraft) !== Number(this.inv.intervalMinutes)) out.push({ id: 'inventory', tabs: ['connections'] });
      // Last: storing a secret reloads the configuration.
      if (this.smtpPassword) out.push({ id: 'smtppw', tabs: ['notify'] });
      return out;
    },
    pendingTabs() {
      const ids = new Set(this.pendingGroups().flatMap(g => g.tabs));
      return this.setTabs.filter(t => ids.has(t.id));
    },
    tabDirty(id) { return this.pendingGroups().some(g => g.tabs.includes(id)); },
    async saveAll() {
      const groups = this.pendingGroups();
      if (!groups.length || this.saveBusy) return;
      // A Windows account other than SYSTEM needs its password with the change.
      if (groups.some(g => g.id === 'schedule')) {
        const t = this.schedule.task, user = (this.runAsDraft || '').trim();
        const system = !user || /^(NT AUTHORITY\\)?SYSTEM$/i.test(user);
        const userChanged = (t.RunAsUser || 'SYSTEM').toUpperCase() !== (user || 'SYSTEM').toUpperCase();
        if (!system && userChanged && !this.runAsPassword) { this.setGo('schedule'); this.notify('Type the password for ' + user + ' to save the schedule.', 'warn'); return; }
      }
      this.saveBusy = true; this._muteOk = true;
      let done = 0;
      try {
        for (const g of groups) {
          if (g.id === 'settings') {
            const labs = this.changedSettingKeys().some(k => /^(placement|lab)\./.test(k));
            await this.saveSettings();
            if (labs) this.loadLabs(true).catch(() => {});
          }
          if (g.id === 'smtp') await this.saveSmtp();
          if (g.id === 'config') { await this.saveConfig(); this._cfgBase = this.cfgKey(this.config); }
          if (g.id === 'backup') await this.saveBackupSettings();
          if (g.id === 'schedule') await this.saveSchedule();
          if (g.id === 'quota') await this.saveQuota();
          if (g.id === 'inventory') await this.saveInvInterval();
          if (g.id === 'smtppw') await this.saveSecret('smtp.password', this.smtpPassword);
          done++;
        }
      } catch (_) {
        // The failing saver has already said why; what it could not save stays marked.
      } finally {
        this._muteOk = false; this.saveBusy = false;
      }
      if (done === groups.length) this.notify('Changes saved.');
    },
    discardAll() {
      try { this.settings = JSON.parse(this._settingsBase || '{}'); } catch (_) {}
      if (this._smtpBase) this.loadSmtp();
      if (this._cfgBase) { const b = JSON.parse(this._cfgBase); this.config = Object.assign({}, this.config, { run: b.run, logging: b.logging }); }
      const bk = this.maint && this.maint.Backup;
      if (bk) { this.backupTimeDraft = bk.Time; this.backupKeepDraft = bk.Keep; }
      const t = this.schedule && this.schedule.task;
      if (t) { this.runTimeDraft = t.TimeOfDay || this.runTimeDraft; this.runAsDraft = t.RunAsUser || this.runAsDraft; }
      this.runAsPassword = ''; this.smtpPassword = '';
      if (this.rotation) { this.quotaDraft = this.rotation.EvaluatedQuota; this.quotaPreview = null; }
      if (this.inv && this.inv.intervalMinutes !== undefined) this.invIntervalDraft = this.inv.intervalMinutes;
    },

    // A tab, with its own address so a refresh or a bookmark comes back to it.
    setGo(id) {
      this.setSec = id;
      this._hash = 'settings/' + id;
      history.replaceState(null, '', '#' + this._hash);
    },

    // One word per account for the Status column, worst first: a disabled
    // account that is also locked is, for the operator, disabled.
    userStatus(u) {
      if (!u.IsEnabled) return { text: 'Disabled', tone: '', hint: 'Cannot sign in until enabled again.' };
      if (u.LockedUntil && new Date(u.LockedUntil).getTime() > Date.now()) {
        return { text: 'Locked', tone: 'warn', hint: 'Too many wrong passwords. Unlocks ' + this.fmtDate(u.LockedUntil) + ', or reset the password.' };
      }
      if (u.MustChange) return { text: 'Must change password', tone: 'warn', hint: 'Asked for a new password at the next sign-in.' };
      return { text: 'Active', tone: 'ok', hint: '' };
    },

    async loadUsers() {
      if (!this.canEdit) return;
      try { this.users = await this.api('/api/users'); } catch (_) { this.users = []; }
    },

    // ---- password field, shared by every dialog that sets one -------------
    pwMin() { return (this.policy && this.policy.MinLength) || 12; },

    // Length is the policy (see Test-SbaPasswordPolicy): the meter says how
    // far past the floor a password is, not whether it has a digit in it.
    pwStrength(pw) {
      const n = (pw || '').length, min = this.pwMin();
      if (!n) return { pct: 0, tone: '', text: 'At least ' + min + ' characters. A passphrase works well.' };
      if (n < min) return { pct: Math.max(8, Math.round(n / min * 45)), tone: 'crit', text: (min - n) + ' more character' + (min - n === 1 ? '' : 's') + ' needed' };
      const classes = [/[a-z]/, /[A-Z]/, /[0-9]/, /[^A-Za-z0-9]/].filter(r => r.test(pw)).length;
      const score = n + classes * 2;
      if (score < min + 6) return { pct: 60, tone: 'warn', text: 'Acceptable' };
      if (score < min + 14) return { pct: 82, tone: 'ok', text: 'Strong' };
      return { pct: 100, tone: 'ok', text: 'Very strong' };
    },

    // 18 characters from an alphabet with the look-alikes removed (0/O, 1/l/I),
    // drawn with the browser's CSPRNG. Shown in clear once generated, since
    // the point is that someone has to read it off the screen.
    pwGenerate(f) {
      const A = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789-_.!@#%';
      const r = new Uint32Array(18);
      crypto.getRandomValues(r);
      f.pw = Array.from(r, x => A[x % A.length]).join('');
      f.pw2 = ''; f.show = true; f.generated = true;
    },

    pwFieldOk(f) {
      return (f.pw || '').length >= this.pwMin() && (f.show || f.pw === f.pw2);
    },

    // True when the text reached the clipboard. Over plain http the browser
    // has no clipboard API, so the old way follows.
    async toClipboard(t) {
      try { await navigator.clipboard.writeText(t); return true; } catch (_) {}
      const ta = document.createElement('textarea'); ta.value = t; ta.style.cssText = 'position:fixed;left:-999px;top:0'; document.body.appendChild(ta);
      let ok = false;
      ta.select(); try { ok = document.execCommand('copy'); } catch (_) {} ta.remove();
      return ok;
    },
    async copyText(t) {
      if (await this.toClipboard(t)) this.notify('Copied to the clipboard.');
      else this.notify('Copy failed; select the text instead.', 'warn');
    },

    // ---- add / edit -------------------------------------------------------
    openUserAdd() {
      this.userDlg = { open: true, mode: 'add', user: null, isSelf: false, username: '', displayName: '', role: 'readonly',
                       enabled: true, pw: '', pw2: '', show: false, generated: false, mustChange: true, busy: false, error: '' };
      this.$nextTick(() => { try { this.$refs.udUser.focus(); } catch (_) {} });
    },

    openUserEdit(u) {
      this.userDlg = { open: true, mode: 'edit', user: u, isSelf: !!(this.me && u.Id === this.me.Id),
                       username: u.Username, displayName: u.DisplayName || '', role: u.Role, enabled: !!u.IsEnabled,
                       pw: '', pw2: '', show: false, generated: false, mustChange: false, busy: false, error: '' };
    },

    closeUserDlg() { if (!this.userDlg.busy) this.userDlg = Object.assign({}, this.userDlg, { open: false }); },

    userDlgValid() {
      const d = this.userDlg;
      if (d.mode === 'add') return !!d.username && this.pwFieldOk(d);
      const u = d.user || {};
      return d.displayName !== (u.DisplayName || '') || d.role !== u.Role || d.enabled !== !!u.IsEnabled;
    },

    async saveUserDlg() {
      const d = this.userDlg;
      if (!this.userDlgValid() || d.busy) return;
      // Taking away someone's administrator access or their sign-in is asked
      // twice; everything else in this dialog is harmless to get wrong.
      if (d.mode === 'edit') {
        const u = d.user;
        if (u.Role === 'admin' && d.role !== 'admin' && !d._roleOk) {
          return this.askConfirm('Remove administrator access?',
            (u.DisplayName || u.Username) + ' will be able to see everything and change nothing.',
            'Make read only', true, async () => { d._roleOk = true; await this.saveUserDlg(); });
        }
        if (u.IsEnabled && !d.enabled && !d._offOk) {
          return this.askConfirm('Disable sign-in?',
            (u.DisplayName || u.Username) + ' is signed out everywhere and cannot sign in until you enable the account again.',
            'Disable', true, async () => { d._offOk = true; await this.saveUserDlg(); });
        }
      }
      this.userDlg = Object.assign({}, d, { busy: true, error: '' });
      try {
        if (d.mode === 'add') {
          await this.api('/api/users', { method: 'POST', body: JSON.stringify({
            username: d.username, displayName: d.displayName, password: d.pw, role: d.role, mustChange: !!d.mustChange }) });
          this.notify((d.displayName || d.username) + ' can now sign in.');
        } else {
          const u = d.user, body = {};
          if (d.displayName !== (u.DisplayName || '')) body.displayName = d.displayName;
          if (d.role !== u.Role) body.role = d.role;
          if (d.enabled !== !!u.IsEnabled) body.isEnabled = d.enabled;
          await this.api('/api/users/' + u.Id, { method: 'POST', body: JSON.stringify(body) });
          if (this.me && u.Id === this.me.Id && 'displayName' in body) this.me = Object.assign({}, this.me, { DisplayName: d.displayName });
          this.notify('Saved.');
        }
        this.userDlg = Object.assign({}, this.userDlg, { open: false, busy: false });
        await this.loadUsers();
      } catch (e) {
        this.userDlg = Object.assign({}, this.userDlg, { busy: false, error: e.message || 'Could not save.' });
      }
    },

    // ---- passwords ----------------------------------------------------------
    openPwReset(u) {
      // Your own row goes through "change", which proves the current password.
      if (this.me && u && u.Id === this.me.Id) { this.userDlg.open = false; return this.openPwSelf(); }
      this.userDlg = Object.assign({}, this.userDlg, { open: false });
      this.pwDlg = { open: true, mode: 'reset', user: u, current: '', showCur: false, pw: '', pw2: '', show: false,
                     generated: false, busy: false, error: '', done: false };
      this.$nextTick(() => { try { this.$refs.pwNew.focus(); } catch (_) {} });
    },
    openPwSelf() {
      this.pwDlg = { open: true, mode: 'self', user: this.me, current: '', showCur: false, pw: '', pw2: '', show: false,
                     generated: false, busy: false, error: '', done: false };
      this.$nextTick(() => { try { this.$refs.pwCur.focus(); } catch (_) {} });
    },
    // After an administrator's reset: nothing else in the console works
    // until this is done (the server refuses it too), so it cannot be closed.
    openPwForced() {
      if (this.pwDlg.open && this.pwDlg.mode === 'forced') return;
      this.pwDlg = { open: true, mode: 'forced', user: this.me, current: '', showCur: false, pw: '', pw2: '', show: false,
                     generated: false, busy: false, error: '', done: false };
      this.$nextTick(() => { try { this.$refs.pwCur.focus(); } catch (_) {} });
    },
    closePwDlg() { if (!this.pwDlg.busy) this.pwDlg = Object.assign({}, this.pwDlg, { open: false, pw: '', pw2: '', current: '' }); },

    pwDlgTitle() {
      const d = this.pwDlg;
      if (d.done) return 'Password set';
      if (d.mode === 'reset') return 'Reset password for ' + ((d.user && (d.user.DisplayName || d.user.Username)) || '');
      if (d.mode === 'forced') return 'Choose your own password';
      return 'Change your password';
    },
    pwDlgSub() {
      const d = this.pwDlg;
      if (d.mode === 'reset') return 'Their open sessions end. They will choose their own password at next sign-in.';
      if (d.mode === 'forced') return 'An administrator set a temporary password for you. Choose your own to continue.';
      return 'Every other browser signed in with this account is signed out.';
    },
    pwDlgValid() {
      const d = this.pwDlg;
      if (!this.pwFieldOk(d)) return false;
      return d.mode === 'reset' || !!d.current;
    },

    async savePwDlg() {
      const d = this.pwDlg;
      if (!this.pwDlgValid() || d.busy) return;
      this.pwDlg = Object.assign({}, d, { busy: true, error: '' });
      try {
        if (d.mode === 'reset') {
          await this.api('/api/users/' + d.user.Id + '/password', { method: 'POST', body: JSON.stringify({ password: d.pw }) });
          await this.loadUsers();
          // A generated password has to reach someone, so it is shown once
          // more with a copy button. A typed one, the administrator already knows.
          if (d.generated) { this.pwDlg = Object.assign({}, this.pwDlg, { busy: false, done: true }); }
          else { this.pwDlg = Object.assign({}, this.pwDlg, { busy: false, open: false }); this.notify('Password reset for ' + d.user.Username + '.'); }
          return;
        }
        const r = await this.api('/api/auth/password', { method: 'POST',
          body: JSON.stringify({ currentPassword: d.current, newPassword: d.pw }) });
        if (r && r.user) this.me = r.user;
        const forced = d.mode === 'forced';
        this.pwDlg = Object.assign({}, this.pwDlg, { busy: false, open: false, pw: '', pw2: '', current: '' });
        this.notify('Password changed.' + (forced ? '' : ' Other sessions were signed out.'));
        if (forced) await this.loadApp();
      } catch (e) {
        this.pwDlg = Object.assign({}, this.pwDlg, { busy: false, error: e.message || 'Could not change the password.' });
      }
    },

    // ---- confirmations ------------------------------------------------------
    askConfirm(title, body, confirmText, danger, run) {
      this.confirmDlg = { open: true, title: title, body: body, confirmText: confirmText, danger: !!danger, busy: false, run: run, input: null, resolve: null };
    },
    // The console's own dialog in place of the browser's confirm() and
    // prompt(), which looked like a different program and could not say
    // anything at length. Resolves { value } on confirm, null on cancel;
    // opts.input adds a text field (a reason, say).
    ask(opts) {
      if (this.confirmDlg.open && this.confirmDlg.resolve) this.confirmDlg.resolve(null);
      return new Promise(resolve => {
        this.confirmDlg = { open: true, title: opts.title, body: opts.body || '', confirmText: opts.confirmText || 'Confirm',
          danger: !!opts.danger, busy: false, run: null, resolve,
          input: opts.input ? { label: opts.input.label || '', placeholder: opts.input.placeholder || '', value: opts.input.value || '' } : null };
        if (opts.input) this.$nextTick(() => this.$refs.confirmInput && this.$refs.confirmInput.focus());
      });
    },
    cancelConfirm() {
      const c = this.confirmDlg;
      if (c.resolve) c.resolve(null);
      this.confirmDlg = Object.assign({}, c, { open: false, resolve: null });
    },
    async runConfirm() {
      const c = this.confirmDlg;
      if (c.resolve) { c.resolve({ value: c.input ? String(c.input.value || '').trim() : '' }); this.confirmDlg = Object.assign({}, c, { open: false, resolve: null }); return; }
      if (!c.run) { c.open = false; return; }
      this.confirmDlg = Object.assign({}, c, { busy: true });
      try { await c.run(); } finally { this.confirmDlg = Object.assign({}, this.confirmDlg, { open: false, busy: false }); }
    },

    askUserEnabled(u, enabled) {
      const go = async () => {
        try {
          await this.api('/api/users/' + u.Id, { method: 'POST', body: JSON.stringify({ isEnabled: enabled }) });
          this.notify((u.DisplayName || u.Username) + (enabled ? ' can sign in again.' : ' can no longer sign in.'));
        } finally { await this.loadUsers(); }
      };
      if (enabled) return go();
      this.askConfirm('Disable sign-in for ' + (u.DisplayName || u.Username) + '?',
        'They are signed out everywhere and cannot sign in until you enable the account again. Nothing else changes.',
        'Disable', true, go);
    },

    askUserDelete(u) {
      this.askConfirm('Delete ' + (u.DisplayName || u.Username) + '?',
        'The account is removed and its sessions end at once. This cannot be undone; to keep the account but stop it signing in, disable it instead.',
        'Delete user', true, async () => {
          try {
            await this.api('/api/users/' + u.Id, { method: 'DELETE' });
            this.userDlg = Object.assign({}, this.userDlg, { open: false });
            this.notify('User deleted.');
          } finally { await this.loadUsers(); }
        });
    },

    initials(u) {
      if (!u) return '';
      const src = (u.DisplayName || u.Username || '').trim();
      if (!src) return '';
      const parts = src.split(/[\s._-]+/).filter(Boolean);
      if (parts.length >= 2) return (parts[0][0] + parts[1][0]).toUpperCase();
      return src.slice(0, 2).toUpperCase();
    },


    // ---- loaders -----------------------------------------------------
    async loadSummary(quiet) { this.summary = await this.api('/api/summary', quiet ? { quiet: true } : undefined); },

    async loadSetup(quiet) { this.setup = await this.api('/api/setup', quiet ? { quiet: true } : undefined); },

    // The one step that can actually be done right now. The dashboard shows
    // this alone rather than the whole chain: the wizard walks the connection
    // steps, and repeating all five on the page behind it was five rows of
    // which four were either finished or unreachable -- a list that looked
    // like work when it was mostly not.
    nextSetupStep() {
      return (this.setup?.steps || []).find(s => s.state === 'todo') || null;
    },

    // ---- first-run connection wizard ------------------------------------

    setupStep(key) { return (this.setup?.steps || []).find(s => s.key === key); },

    // Only for the two steps the wizard actually covers. The inventory and the
    // schedule are not asked for here: one is a long streaming job with a
    // display of its own, the other needs the pool that job produces.
    wizNeeded() {
      const vbr = this.setupStep('vbr'), vc = this.setupStep('vcenter');
      return !!(vbr && vc && (vbr.state !== 'done' || vc.state !== 'done'));
    },

    wizOpen() {
      this.wiz.step = 1;
      this.wiz.error = '';
      this.wiz.vbrResult = null;
      this.wiz.vcResults = null;
      this.wiz.discovered = false;
      this.wiz.manualOpen = false;
      this.wiz.manual = { host: '', username: '', password: '' };
      this.wiz.vbrUser = (this.config?.vbr?.username) || '';
      this.wiz.vbrPw = '';
      this.wiz.vcs = (this.config?.vcenters || []).map(v => ({ host: v.host, username: v.username, pw: '' }));
      this.wiz.vcOut = (this.config?.vcentersLeftOut || []).map(h => ({ host: h, username: '', pw: '' }));
      this.wiz.smtpTo = ''; this.wiz.smtpPw = ''; this.wiz.smtpImported = false; this.wiz.smtpTested = false;
      // Already past the first step -- do not make somebody re-enter a working
      // VBR account just to reach the next page. E-mail is asked for once,
      // right after VBR (asked for 05/10/2026: a customer's first run found
      // SMTP unset and its digest was lost); a console that has it goes on
      // to the vCenters.
      this.wiz.open = true;
      if (this.setupStep('vbr')?.state === 'done') {
        this.wiz.step = 2;
        this.wizEnterSmtp().then(() => { if (this.smtp && this.smtp.Host && !this.wiz.smtpImported) { this.wiz.step = 3; this.wizDiscover(true); } });
      }
    },

    // Step 2. VBR usually has its own mail server set (Options > E-mail
    // Settings), so it is read from there and the operator only confirms it
    // and says who receives the digest.
    async wizEnterSmtp() {
      this.wiz.busy = true;
      try {
        await this.loadSmtp();
        if (!this.smtp.Host) {
          try {
            await this.api('/api/smtp/import-vbr', { method: 'POST', body: '{}', quiet: true });
            await this.loadSmtp();
            this.wiz.smtpImported = !!this.smtp.Host;
          } catch (_) { /* VBR has none: the operator types it */ }
        }
        this.wiz.smtpTo = (this.smtp.To || []).join(', ');
      } finally { this.wiz.busy = false; }
    },
    async wizSaveSmtp(testOnly) {
      this.wiz.error = '';
      const sm = this.smtp || {};
      const to = String(this.wiz.smtpTo || '').split(/[,;\s]+/).filter(Boolean);
      if (!String(sm.Host || '').trim()) { this.wiz.error = 'Enter the mail server, or skip this step.'; return; }
      if (!to.length) { this.wiz.error = 'Enter at least one address to send the results to.'; return; }
      const bad = to.filter(a => !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(a));
      if (bad.length) { this.wiz.error = 'Not an e-mail address: ' + bad.join(', '); return; }
      this.wiz.busy = true;
      try {
        await this.api('/api/smtp', { method: 'PUT', quiet: true, body: JSON.stringify({
          host: String(sm.Host).trim(), port: +sm.Port || 25, useSsl: !!sm.UseSsl, authRequired: !!sm.AuthRequired,
          username: sm.Username || '', from: sm.From || '', to: to.join(','),
          cc: Array.isArray(sm.Cc) ? sm.Cc.join(',') : (sm.Cc || '') }) });
        if (sm.AuthRequired && this.wiz.smtpPw) {
          await this.api('/api/config/secret', { method: 'POST', quiet: true, body: JSON.stringify({ name: 'smtp.password', value: this.wiz.smtpPw }) });
          this.wiz.smtpPw = '';
        }
        // A digest nobody switched on is never sent, which is exactly how the
        // customer's first result went unseen.
        try {
          const st = await this.api('/api/settings', { method: 'PUT', quiet: true, body: JSON.stringify({ 'notify.enabled': true }) });
          if (st) { this.settings = st; this._settingsBase = JSON.stringify(st); }
        } catch (_) {}
        await this.loadSmtp();
        if (testOnly) {
          await this.api('/api/smtp/test', { method: 'POST', body: '{}', quiet: true });
          this.wiz.smtpTested = true;
          return;
        }
        this.wiz.step = 3;
        await this.wizDiscover(true);
      } catch (e) {
        this.wiz.error = e.message || String(e);
      } finally { this.wiz.busy = false; }
    },
    async wizSkipSmtp() { this.wiz.error = ''; this.wiz.step = 3; await this.wizDiscover(true); },

    async wizRemember() {
      try {
        const s = await this.api('/api/settings', {
          method: 'PUT', body: JSON.stringify({ 'setup.wizardDismissed': true }), quiet: true
        });
        if (s) { this.settings = s; this._settingsBase = JSON.stringify(s); }
      } catch (_) { /* a lost preference must not break the wizard */ }
    },

    async wizSkip() {
      this.wiz.open = false;
      await this.wizRemember();
      await this.loadSetup(true);
      this.notify('No problem — finish it whenever you like from Connections in the left-hand menu.');
    },

    async wizFinish(startDiscovery) {
      this.wiz.open = false;
      await this.wizRemember();
      await this.loadSetup(true);
      if (startDiscovery) { await this.refreshInventory(); }
      else { this.notify('Connections saved. Discover the environment from the dashboard when you are ready.'); }
    },

    // Step 1. Saves the account, stores the password, then proves it works.
    // A failure holds the wizard here on purpose: vCenter discovery asks VBR,
    // so moving on with a broken VBR connection only fails again, further from
    // the cause.
    async wizSaveVbr() {
      this.wiz.busy = true; this.wiz.error = ''; this.wiz.vbrResult = null;
      try {
        if (!this.wiz.vbrUser.trim()) { this.wiz.error = 'Enter the account VBR should be reached with.'; return; }
        if (!this.wiz.vbrPw && !this.config?.secrets?.vbr) { this.wiz.error = 'Enter the password for that account.'; return; }

        this.config.vbr = Object.assign({}, this.config.vbr, { username: this.wiz.vbrUser.trim() });
        await this.api('/api/config', {
          method: 'PUT', quiet: true,
          body: JSON.stringify({ vbr: this.config.vbr })
        });
        if (this.wiz.vbrPw) {
          await this.api('/api/config/secret', {
            method: 'POST', quiet: true,
            body: JSON.stringify({ name: 'vbr.password', value: this.wiz.vbrPw })
          });
          this.wiz.vbrPw = '';
        }
        const r = await this.api('/api/connections/test', {
          method: 'POST', quiet: true, body: JSON.stringify({ target: 'vbr' })
        });
        this.wiz.vbrResult = r;
        await this.loadConfig();
        await this.loadSetup(true);
        if (!r || !r.Reachable) {
          this.wiz.error = (r && r.Error) || 'VBR did not answer.';
          return;
        }
        this.wiz.step = 2;
        this.wiz.busy = false;
        await this.wizEnterSmtp();
      } catch (e) {
        this.wiz.error = e.message || String(e);
      } finally { this.wiz.busy = false; }
    },

    // Step 3. VBR already knows which vCenters it protects, so the list is
    // asked for rather than typed. Left to the operator: the passwords, and
    // which ones to leave out (wizLeaveOut, 24/11/2026).
    async wizDiscover(quiet) {
      this.wiz.busy = true;
      if (!quiet) this.wiz.error = '';
      try {
        const list = await this.api('/api/config/discover-vcenter', { quiet: true }) || [];
        const found = list.filter(x => x.IsVCenter);
        if (!this.config.vcenters) this.config.vcenters = [];
        let added = 0;
        found.forEach(vc => {
          const h = (vc.Name || '').trim().toLowerCase();
          if (!h) return;
          const out = this.wiz.vcOut.find(x => x.host === h);
          if (out) { if (!out.username) out.username = vc.Username || ''; return; }
          if (this.config.vcenters.some(x => (x.host || '').trim().toLowerCase() === h)) return;
          this.config.vcenters.push({ host: h, username: vc.Username || '', skipCertCheck: true });
          added++;
        });
        if (added) { await this.saveConfig(); await this.loadConfig(); }
        this.wiz.vcs = (this.config.vcenters || []).map(v => {
          const old = this.wiz.vcs.find(x => x.host === v.host);
          return { host: v.host, username: (old && old.username) || v.username, pw: old ? old.pw : '' };
        });
        this.wiz.discovered = true;
        // Nothing registered in VBR is a real situation, not an error: open the
        // manual form rather than leaving a dead end.
        if (!this.wiz.vcs.length && !this.wiz.vcOut.length) this.wiz.manualOpen = true;
      } catch (e) {
        this.wiz.error = e.message || String(e);
      } finally { this.wiz.busy = false; }
    },

    // A vCenter taken off the list, or put back. What was typed into its card
    // stays with it, and the list is saved at once, so "Skip for now" keeps
    // the choice and "Ask VBR again" does not bring it back.
    async wizLeaveOut(vc) {
      const at = this.wiz.vcs.indexOf(vc);
      if (this.wiz.busy || at < 0) return;
      await this.wizSetVcs(this.wiz.vcs.filter(x => x !== vc), this.wiz.vcOut.concat([vc]));
    },
    async wizPutBack(vc) {
      if (this.wiz.busy) return;
      await this.wizSetVcs(this.wiz.vcs.concat([vc]), this.wiz.vcOut.filter(x => x !== vc));
    },
    async wizSetVcs(vcs, out) {
      this.wiz.busy = true; this.wiz.error = ''; this.wiz.vcResults = null;
      try {
        await this.api('/api/config', { method: 'PUT', quiet: true, body: JSON.stringify({
          vcenters: vcs.map(v => ({ host: v.host, username: v.username, skipCertCheck: true })),
          vcentersLeftOut: out.map(v => v.host) }) });
        this.wiz.vcs = vcs; this.wiz.vcOut = out;
        await this.loadConfig();
        await this.loadSetup(true);
      } catch (e) {
        this.wiz.error = e.message || String(e);
      } finally { this.wiz.busy = false; }
    },

    async wizAddManual() {
      const m = this.wiz.manual;
      if (!m.host.trim() || !m.username.trim()) { this.wiz.error = 'A vCenter needs a host and a username.'; return; }
      const mh = m.host.trim().toLowerCase();
      if (this.wiz.vcs.some(x => (x.host || '').toLowerCase() === mh)) { this.wiz.error = mh + ' is already in the list.'; return; }
      this.wiz.busy = true; this.wiz.error = '';
      try {
        if (!this.config.vcenters) this.config.vcenters = [];
        this.config.vcenters.push({ host: mh, username: m.username.trim(), skipCertCheck: true });
        await this.saveConfig();
        await this.loadConfig();
        this.wiz.vcs.push({ host: mh, username: m.username.trim(), pw: m.password });
        this.wiz.vcOut = this.wiz.vcOut.filter(x => x.host !== mh);
        this.wiz.manual = { host: '', username: '', password: '' };
        this.wiz.manualOpen = false;
      } catch (e) {
        this.wiz.error = e.message || String(e);
      } finally { this.wiz.busy = false; }
    },

    vcStored(host) {
      const list = this.config?.secrets?.vcenters || [];
      const hit = list.find(x => (x.host || '').toLowerCase() === (host || '').toLowerCase());
      return !!(hit && hit.password);
    },

    async wizSaveVcenters() {
      this.wiz.busy = true; this.wiz.error = ''; this.wiz.vcResults = null;
      try {
        if (!this.wiz.vcs.length) { this.wiz.error = 'Keep or add at least one vCenter, or skip for now.'; return; }

        // Usernames can be corrected in the list, so the list is what gets
        // written -- quietly, because a wizard step is one action to the
        // operator and should not emit three toasts.
        await this.api('/api/config', {
          method: 'PUT', quiet: true,
          body: JSON.stringify({
            vcenters: this.wiz.vcs.map(v => ({ host: v.host, username: v.username, skipCertCheck: true }))
          })
        });

        for (const vc of this.wiz.vcs) {
          if (!vc.pw) continue;
          await this.api('/api/config/secret', {
            method: 'POST', quiet: true,
            body: JSON.stringify({ name: 'vcenter.' + vc.host.toLowerCase() + '.password', value: vc.pw })
          });
          vc.pw = '';
        }
        await this.loadConfig();
        await this.loadSetup(true);

        const step = this.setupStep('vcenter');
        if (step && step.state !== 'done') { this.wiz.error = step.detail; return; }

        this.wiz.vcResults = await this.api('/api/connections/test', {
          method: 'POST', quiet: true, body: JSON.stringify({ target: 'vcenter' })
        });
        const bad = (this.wiz.vcResults || []).filter(r => !r.Reachable);
        if (bad.length) {
          this.wiz.error = bad.map(b => b.Host + ': ' + (b.Error || 'did not answer')).join('  ·  ');
          return;
        }
        this.wiz.step = 4;
      } catch (e) {
        this.wiz.error = e.message || String(e);
      } finally { this.wiz.busy = false; }
    },

    // The panel is a route to the work, not a description of it: one button
    // per step, landing on the page where that step is actually done. Blocked
    // steps have no button at all -- an operator who cannot yet do something
    // should not be given a way to try.
    async setupAction(step) {
      if (this.setupBusy || step.state === 'blocked') return;
      this.setupBusy = step.key;
      try {
        if (step.action === 'discoverVc') {
          // The page first, then the discovery. It fills in the hosts, and
          // every one of them still needs a password typed in on that page --
          // so the operator has to be looking at it when the list appears.
          this.go('connections');
          await this.discoverVc();
        } else if (step.action === 'refreshInventory') {
          await this.refreshInventory();
        } else {
          this.go(step.page);
        }
      } finally {
        this.setupBusy = '';
        await this.loadSetup(true);
      }
    },
    // fresh re-runs the probes; otherwise the server answers from a
    // five-minute cache, which is what every page load wants.
    healthBusy: false,
    healthShowAll: false,
    healthProblems() {
      const rank = { fail: 0, warn: 1 };
      return ((this.health && this.health.Checks) || []).filter(c => c.Severity !== 'ok')
        .sort((a, b) => (rank[a.Severity] ?? 2) - (rank[b.Severity] ?? 2));
    },
    healthPassing() { return ((this.health && this.health.Checks) || []).filter(c => c.Severity === 'ok'); },
    sysPassShare() { const all = ((this.health && this.health.Checks) || []).length; return all ? this.healthPassing().length / all : 0; },
    // The checks grouped by what they depend on. A check this list does not
    // know lands in "Other", so a probe added on the server still shows.
    sysGroups() {
      const G = [
        { k: 'veeam',   label: 'Veeam Backup & Replication', names: ['VBR REST API', 'VBR REST data access', 'Virtual labs', 'Machines in rotation', 'Eligible VMs'] },
        { k: 'runtime', label: 'Runtime & security',   names: ['PowerShell 7', 'Veeam PowerShell module', 'Veeam cmdlets', 'Credential store permissions'] },
        { k: 'ops',     label: 'Connections & schedule', names: ['vCenter REST API', 'SMTP', 'Scheduled task'] }
      ];
      const checks = (this.health && this.health.Checks) || [];
      const rank = { fail: 0, warn: 1, ok: 2 };
      const used = new Set();
      const out = G.map(g => {
        const cs = checks.filter(c => g.names.some(n => c.Name === n || c.Name.startsWith(n)));
        cs.forEach(c => used.add(c));
        return { k: g.k, label: g.label, checks: cs };
      });
      const rest = checks.filter(c => !used.has(c));
      if (rest.length) out.push({ k: 'other', label: 'Other', checks: rest });
      return out.filter(g => g.checks.length).map(g => Object.assign(g, {
        worst: g.checks.reduce((w, c) => (rank[c.Severity] ?? 2) < (rank[w] ?? 2) ? c.Severity : w, 'ok')
      }));
    },
    sysIcon(name) {
      const P = (d) => '<svg viewBox="0 0 24 24" width="17" height="17" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">' + d + '</svg>';
      const n = String(name || '');
      if (/^PowerShell/.test(n))        return P('<rect x="3" y="4.5" width="18" height="15" rx="2.5"/><path d="M7 10l3 2.5L7 15M12.5 15.5H17"/>');
      if (/Veeam PowerShell|Veeam cmdlets/.test(n)) return P('<path d="M12 3.5l8 4.5v8l-8 4.5-8-4.5v-8z"/><path d="M4 8l8 4.5L20 8M12 12.5V21"/>');
      if (/data access/.test(n))        return P('<ellipse cx="12" cy="6.5" rx="6.5" ry="2.5"/><path d="M5.5 6.5v11c0 1.4 2.9 2.5 6.5 2.5s6.5-1.1 6.5-2.5v-11M5.5 12c0 1.4 2.9 2.5 6.5 2.5s6.5-1.1 6.5-2.5"/>');
      if (/VBR REST/.test(n))           return P('<rect x="3.5" y="4" width="17" height="6.5" rx="1.6"/><rect x="3.5" y="13.5" width="17" height="6.5" rx="1.6"/><path d="M7 7.3h.01M7 16.8h.01"/>');
      if (/vCenter/.test(n))            return P('<rect x="3.5" y="3.5" width="7" height="7" rx="1.5"/><rect x="13.5" y="3.5" width="7" height="7" rx="1.5"/><rect x="3.5" y="13.5" width="7" height="7" rx="1.5"/><rect x="13.5" y="13.5" width="7" height="7" rx="1.5"/>');
      if (/Virtual labs/.test(n))       return P('<path d="M9.5 3.5v6L4.8 18a2 2 0 0 0 1.8 2.9h10.8a2 2 0 0 0 1.8-2.9L14.5 9.5v-6M8 3.5h8"/>');
      if (/SMTP/.test(n))               return P('<rect x="3" y="5.5" width="18" height="13" rx="2.5"/><path d="M4 7.5l8 6 8-6"/>');
      if (/Credential/.test(n))         return P('<rect x="5" y="10.5" width="14" height="10" rx="2"/><path d="M8.5 10.5V8a3.5 3.5 0 0 1 7 0v2.5"/>');
      if (/Scheduled/.test(n))          return P('<rect x="3.5" y="5" width="17" height="15" rx="2.5"/><path d="M3.5 9.5h17M8 3v4M16 3v4M12 13v3l2 1.5"/>');
      if (/Eligible|in rotation/.test(n))           return P('<path d="M12 3.5l7 3v5c0 4.3-3 7.9-7 9-4-1.1-7-4.7-7-9v-5z"/><path d="M9 12l2.2 2.2L15.5 10"/>');
      return P('<circle cx="12" cy="12" r="8"/><path d="M12 8v4.5M12 16h.01"/>');
    },
    async recheckHealth() {
      this.healthBusy = true;
      try { await this.loadHealth(true); } finally { this.healthBusy = false; }
    },
    healthTone() {
      const h = this.health;
      if (!h) return 'idle';
      return h.Failed > 0 ? 'crit' : (h.Warned > 0 ? 'warn' : 'ok');
    },
    healthTitle() {
      const h = this.health;
      if (!h) return 'Checking everything a run depends on…';
      if (h.Failed > 0) return this.plural(h.Failed, 'problem') + ' ' + (h.Failed === 1 ? 'needs' : 'need') + ' attention';
      if (h.Warned > 0) return 'Working, with ' + this.plural(h.Warned, 'warning');
      return 'Everything a run depends on is working';
    },
    fmtUptime(sec) {
      if (!sec) return '-';
      const m = Math.round(sec / 60);
      if (m < 60) return m + ' min';
      const h = Math.floor(m / 60);
      if (h < 48) return h + ' h ' + (m % 60) + ' min';
      return this.plural(Math.floor(h / 24), 'day');
    },

    async loadHealth(fresh) { this.health = await this.api('/api/health' + (fresh ? '?fresh=1' : '')); },
    async loadNextRun(quiet) {
      this.nextRun = await this.api('/api/plan?quota=' + (this.planQuota || 0),
                                    quiet ? { quiet: true } : undefined);
    },

    async loadAlerts(quiet) {
      const q = this.alertsShowSuppressed ? '?suppressed=1' : '';
      this.alertsBusy = true;
      try {
        this.alerts = await this.api('/api/alerts' + q, quiet ? { quiet: true } : undefined) || [];
        this.alertsAt = Date.now();
      } finally {
        this.alertsBusy = false;
      }
    },

    // Recording a decision returns the recomputed list, so the badge, the
    // rows and any alert that has since been fixed all settle in one round
    // trip instead of needing a reload.
    alSupOpen: '',
    async setAlertState(a, status, days) {
      if (!this.canEdit) return;
      this.alertsBusy = true;
      try {
        const q = this.alertsShowSuppressed ? '?suppressed=1' : '';
        const r = await this.api('/api/alerts' + q, {
          method: 'POST',
          body: JSON.stringify({ key: a.Key, status: status, fingerprint: a.Fingerprint || '', days: days || 0 })
        });
        if (r) this.alerts = r;
      } finally {
        this.alertsBusy = false;
      }
    },
    async loadLabs(quiet) {
      const labs = await this.api('/api/labs', quiet ? { quiet: true } : undefined) || [];
      // Lists stay lists even when the server sent a single item bare.
      const list = x => Array.isArray(x) ? x : (x ? [x] : []);
      for (const l of labs) {
        l.Networks = list(l.Networks);
        if (l.Activity) l.Activity.Recent = list(l.Activity.Recent);
        l.IneligibleReasons = list(l.IneligibleReasons); l.Warnings = list(l.Warnings);
        if (l.Sandbox) l.Sandbox.Machines = list(l.Sandbox.Machines);
        l._base = this.labKey(l);
        // An edit not saved yet survives the refresh a live run triggers.
        const was = (this.labs || []).find(x => x.Id === l.Id);
        if (was && this.labDirty(was)) for (const k of this.labFields) l[k] = was[k];
      }
      this.labs = labs;
      this.labsKnown = true;
    },
    async loadRuns() {
      const my = (this._histReq = (this._histReq || 0) + 1);
      this.histLoading = true;
      try {
        const r = await this.api(this.histQuery());
        if (my !== this._histReq || !r) return;
        this.runs = r.rows || []; this.histTotal = r.total || 0; this.histAll = r.all || 0; this.histCounts = r.counts || {};
        // A filter that shrank the result below the current page.
        if (this.hist.page > 1 && !this.runs.length && this.histTotal) this.histGo(this.histPages());
      } finally { if (my === this._histReq) this.histLoading = false; }
    },
    async loadMaint() {
      this.maint = await this.api('/api/maintenance/info');
      const b = this.maint && this.maint.Backup;
      this.backupKeepDraft = (b && b.Keep) || 7;
      this.backupTimeDraft = (b && b.Time) || '02:00';
    },
    // The daily database copy: when, and how many are kept.
    async saveBackupSettings() {
      const n = Math.max(1, Math.min(90, Math.round(Number(this.backupKeepDraft) || 7)));
      const m = /^\s*([01]?\d|2[0-3])[:.]?([0-5]\d)\s*$/.exec(this.backupTimeDraft || '');
      if (!m) { this.notify('Enter the time as HH:MM, 24-hour, such as 02:00.', 'warn'); this.backupTimeDraft = (this.maint && this.maint.Backup && this.maint.Backup.Time) || '02:00'; return; }
      const t = m[1].padStart(2, '0') + ':' + m[2];
      this.backupKeepDraft = n; this.backupTimeDraft = t;
      await this.api('/api/settings', { method: 'PUT', body: JSON.stringify({ 'backup.keep': n, 'backup.time': t }) });
      await this.loadMaint();
      this.notify('A database copy is taken every day at ' + t + '; the last ' + n + (n === 1 ? ' is' : ' are') + ' kept.');
    },
    async backupNow() {
      this.backupBusy = true;
      try {
        const r = await this.api('/api/maintenance/backup', { method: 'POST', body: '{}' });
        await this.loadMaint();
        if (r) this.notify('Database backed up (' + this.bytes(r.Bytes) + ').');
      } finally { this.backupBusy = false; }
    },

    async loadRotation() {
      this.rotation = await this.api('/api/rotation');
      if (this.rotation) this.quotaDraft = this.rotation.EvaluatedQuota;
    },

    // Everything the dashboard's coverage and Next run cards are drawn from.
    // Any change on Schedule & Rotation -- quota, time, pause, cycle, a
    // maintenance window -- moves one of them, so every save there calls
    // this rather than each remembering its own subset.
    async refreshPlanning() {
      const typed = this.quotaPreview ? this.quotaDraft : null;
      await Promise.all([this.loadSummary(true), this.loadRotation()]);
      if (typed) this.quotaDraft = typed;
      // What-if numbers drawn from the typed quota, and the open calendar, were
      // worked out from the old plan: a maintenance window added or removed,
      // a cycle change, any save here moves them too.
      if (this.quotaPreview) { try { await this.previewQuota(); } catch (_) { this.quotaPreview = null; } }
      if (this.planCal && this.planCal.open) { try { await this.planCalLoad(); } catch (_) {} }
      this.planQuota = this.rotation ? this.rotation.EvaluatedQuota : this.planQuota;
      await this.loadNextRun(true);
      // The quota-too-low alert is worked out from the same numbers, so the
      // bell follows a quota or cycle change at once instead of on the next
      // reload -- it appears when the plan falls short and goes when it is fixed.
      await this.loadAlerts(true);
    },


    // Stale-while-revalidate. The last answer for this scope and search is
    // painted at once -- a tab switch, a return to the page, or F5 (via
    // sessionStorage) -- and the fresh answer replaces it when it lands. On a
    // listener that serves one request at a time, "at once" and "when the
    // server gets to it" can be tens of seconds apart; the operator should
    // not be looking at an empty table for any of them.
    async loadVms() {
      const scope = this.vmScope, q = this.vmSearch || '';
      const key = scope + '|' + q;
      const hit = vmCache.get(key);
      if (hit) {
        this.setVms(hit);
      } else if (vmShownScope !== scope) {
        // Another population's machines under this tab's name would be
        // wrong, not merely old. A new SEARCH keeps the list on screen: it
        // has already been narrowed on the keystroke.
        this.setVms(this.prepVms([]));
      }
      if (vmShownScope !== scope) this.vmPg = 1;
      vmShownScope = scope;

      const my = ++vmReq;
      this.vmLoading = true;
      try {
        const raw = await this.api('/api/vms?scope=' + encodeURIComponent(scope) +
                                   '&q=' + encodeURIComponent(q) +
                                   '&limit=' + this.vmLimit) || [];
        if (my !== vmReq) return;
        const p = this.prepVms(raw);
        vmCache.set(key, p);
        this.setVms(p);
        if (!q) this.saveVmSession(scope, raw);
      } finally {
        if (my === vmReq) this.vmLoading = false;
      }
    },

    // Everything a row needs that depends on the rest of the list, or that a
    // filter asks of every row on every keystroke, worked out once here --
    // not in the template, where it ran per row per render.
    prepVms(raw) {
      const names = new Map(), vcs = new Set(), jobs = new Set();
      for (const r of raw) {
        names.set(r.name, (names.get(r.name) || 0) + 1);
        if (r.vcenter) vcs.add(r.vcenter);
        if (r.backup_job_name) jobs.add(r.backup_job_name);
      }
      const rows = raw.map(r => Object.freeze(Object.assign({}, r, {
        _dup:    !!r.name && names.get(r.name) > 1,
        // Where all its restore points are, parsed once (rows are frozen).
        _spread: (() => { try { const s = r.rp_spread ? JSON.parse(r.rp_spread) : []; return Array.isArray(s) ? s : []; } catch (_) { return []; } })(),
        _result: this.vmResultOf(r),
        _bucket: this.vmVerifiedBucket(r),
        // Its VM folder in vCenter, datacenter first (null: not read yet).
        _folder: (() => { try { const f = r.vc_folder ? JSON.parse(r.vc_folder) : null; return Array.isArray(f) && f.length ? f.map(String) : null; } catch (_) { return null; } })(),
        // Its vSphere tags, [{ c, t }] (null: not read yet, []: none).
        _tags: (() => { try { const g = r.vc_tags ? JSON.parse(r.vc_tags) : null; return Array.isArray(g) ? g.filter(x => x && x.t).map(x => ({ c: String(x.c || ''), t: String(x.t), f: x.f ? String(x.f) : '' })) : null; } catch (_) { return null; } })(),
        // The fields the search box covers, lower-cased once.
        _hay:    [r.name, r.moref, r.vcenter, r.backup_job_name, r.repository_name, r.last_backup_job, r.last_repository, r.last_result, r.vc_folder, r.vc_tags]
                   .map(x => String(x ?? '').toLowerCase()).join('\n')
      })));
      return {
        rows:    Object.freeze(rows),
        multiVc: vcs.size > 1,
        vcs:     Array.from(vcs).sort((a, b) => collator.compare(a, b)),
        jobs:    Array.from(jobs).sort((a, b) => collator.compare(a, b))
      };
    },

    setVms(p) {
      this.vmMultiVc = p.multiVc;
      // The two lists feed <select>s: a new array with the same content would
      // redraw their options, which closes an open list and can blank the
      // chosen value. They change only when the content does.
      const same = (x, y) => x.length === y.length && x.every((v, i) => v === y[i]);
      if (!same(this.vmJobList, p.jobs)) this.vmJobList = p.jobs;
      if (!same(this.vmVcList, p.vcs || [])) this.vmVcList = p.vcs || [];
      this.vms = p.rows;
    },

    // One machine changed by this console (a role, an exclusion). The row is
    // replaced rather than edited, both on screen and in every cached list,
    // so a tab switch cannot bring the old value back.
    replaceVm(id, patch) {
      const swap = x => x.id === id ? Object.freeze(Object.assign({}, x, patch)) : x;
      this.vms = Object.freeze(this.vms.map(swap));
      for (const [k, p] of vmCache) vmCache.set(k, Object.assign({}, p, { rows: Object.freeze(p.rows.map(swap)) }));
    },

    // After anything that can move machines between populations: an
    // inventory refresh, an exclusion. Every other tab's list is now
    // suspect; the one on screen stays until its replacement arrives.
    dropVmCache() {
      vmCache.clear();
      try { sessionStorage.removeItem('sba.vms'); } catch (_) {}
    },

    // sessionStorage rather than localStorage: it survives F5, which is the
    // case that matters, and is gone when the tab closes, so an inventory
    // does not sit in a browser profile indefinitely. Only the scope's
    // unsearched list is kept, and nothing over ~4 MB.
    saveVmSession(scope, raw) {
      try {
        const s = JSON.stringify({ scope: scope, rows: raw });
        if (s.length < 4e6) sessionStorage.setItem('sba.vms', s);
        else sessionStorage.removeItem('sba.vms');
      } catch (_) {}
    },

    restoreVmSession() {
      try {
        const s = JSON.parse(sessionStorage.getItem('sba.vms') || 'null');
        if (s && typeof s.scope === 'string' && Array.isArray(s.rows) &&
            this.vmScopes.some(t => t.k === s.scope)) {
          vmCache.set(s.scope + '|', this.prepVms(s.rows));
          this.vmScope = s.scope;
        }
      } catch (_) {}
    },

    // True when the server gave us everything it was allowed to and there may
    // be more behind it. Said out loud rather than left as a short list.
    vmsTruncated() { return this.vms.length >= this.vmLimit; },

    // ---- one search box, two jobs ----------------------------------------
    //
    // There used to be two inputs side by side -- "Search the inventory",
    // which went to the server, and "Narrow this list", which did not -- and
    // nothing on screen said which one to type in. One box now does both: the
    // list narrows on the keystroke, and a moment later the server is asked
    // the same question, which is what finds a machine on an estate too large
    // to have been sent in full.
    vmSearchInput(v) {
      this.tbl.vms.q = v;
      clearTimeout(this._vmSearchTimer);
      this._vmSearchTimer = setTimeout(() => {
        if ((this.vmSearch || '') === (v || '')) return;
        this.vmSearch = v;
        this.loadVms();
      }, 350);
    },
    _vmSearchTimer: null,

    // ---- the filters themselves ------------------------------------------
    vmResultOf(v) {
      if (!v.verify_count) return 'never';
      return ({ Success: 'passed', Warning: 'warning', Failed: 'failed' })[v.last_result] || 'other';
    },

    vmVerifiedBucket(v) {
      if (!v.last_verified_date) return 'never';
      const days = (Date.now() - new Date(v.last_verified_date + 'T12:00:00').getTime()) / 86400000;
      if (days < 1)  return 'today';
      if (days <= 7) return 'week';
      if (days <= 30) return 'month';
      return 'older';
    },

    // Every job present in the loaded set, so the dropdown offers what is
    // actually there rather than a list of jobs from somebody else's estate.
    vmJobs() { return this.vmJobList; },
    vmVcs() { return this.vmVcList; },

    // The result filter as a segmented control with live counts, because the
    // useful half of the answer is the number: "Failed 4" tells you there are
    // four before you click anything, which a dropdown reading "Any result"
    // never does. Counts ignore the result filter itself (so the row does not
    // collapse to one option) but respect everything else on the bar.
    vmResultTabs() {
      const v = this.vmView();
      const n = (k) => v.counts[k] || 0;
      return [
        { k: '',        label: 'All',     n: v.baseCount },
        // Same words as the Result column, so the filter and the rows agree.
        { k: 'passed',  label: 'Verified',       n: n('passed'),  tone: 'ok' },
        { k: 'warning', label: 'Warning',        n: n('warning'), tone: 'warn' },
        { k: 'failed',  label: 'Failed',         n: n('failed'),  tone: 'crit' },
        { k: 'never',   label: 'Never verified', n: n('never'),   tone: 'idle' }
      ];
    },

    // The detail filters live in a panel behind the Filters button; the button
    // says how many of them are narrowing the list, so a closed panel never hides one.
    vmFiltersOpen: (() => { try { return localStorage.getItem('sba.vmFiltersOpen') === '1'; } catch (_) { return false; } })(),
    vmToggleFilters() {
      this.vmFiltersOpen = !this.vmFiltersOpen;
      try { localStorage.setItem('sba.vmFiltersOpen', this.vmFiltersOpen ? '1' : '0'); } catch (_) {}
    },
    vmExtraN() { const f = this.vmFilter; return [f.verified, f.job, f.vc, f.dc, f.cluster, f.host, f.folder, f.tag, f.tvc, f.repo, f.role].filter(Boolean).length; },
    // The panel's columns: every pill on one row if each can be 215 px wide,
    // otherwise as few rows as that allows, split evenly (5 pills: 3 + 2).
    vfW: 0,
    vfDepthShown() { return this.vmShowRotationCols() && !!(this.vmFilter.depth || this.vms.some(v => v.depth)); },
    vfFreqShown() { return this.vmShowRotationCols() && !!(this.vmFilter.freq || this.vms.some(v => (v.test_frequency && v.test_frequency !== 'normal') || v.overdue)); },
    // The reasons found on the machines loaded, for the filter.
    vfDepthWhys() { return Object.keys(this.depthWhyNames).filter(k => this.vmFilter.depth === 'w:' + k || this.vms.some(v => v.depth_why === k)); },
    vfCount() {
      return 2 + (this.vmVcs().length > 1) + (this.canChoosePlace() && this.vmTvcKeys().length > 1) +
             (this.vmRepos().length > 1) + (this.vmRolesPresent().length ? 1 : 0) + (this.vfDepthShown() ? 1 : 0) + (this.vfFreqShown() ? 1 : 0) +
             ['dc', 'cluster', 'host', 'folder', 'tag'].filter(k => this.vmPlaceShown(k)).length;
    },
    vfGridStyle() {
      const n = this.vfCount(), w = this.vfW || 1100, gap = 8;
      let cols = 1;
      for (let rows = 1; rows <= n; rows++) { const c = Math.ceil(n / rows); if ((w - (c - 1) * gap) / c >= 215) { cols = c; break; } }
      return 'grid-template-columns: repeat(' + cols + ', minmax(0, 1fr))';
    },
    // A pill's tip: what it filters by, and the whole value when one is chosen
    // (a long job name is cut short in the pill).
    vfTip(k, desc) { return this.vmFilter[k] ? desc + '\n' + (k === 'folder' ? this.vmFilter[k] : this.vfText(k)) : desc; },
    // What a filter pill shows: the chosen option in words, or its "any".
    vfText(k) {
      const v = this.vmFilter[k];
      if (k === 'verified') return ({ '': 'Any time', today: 'Today', week: 'Last 7 days', month: 'Last 30 days', older: 'Over 30 days ago', never: 'Never' })[v || ''] || v;
      if (k === 'tvc') return v ? this.placeShort(v) : 'Anywhere';
      if (k === 'role') return v ? this.roleLabel(v) : 'Any';
      if (k === 'freq') return v === 'overdue' ? 'Overdue' : (v ? this.fqName(v) : 'Any');
      if (k === 'depth') return v ? this.depthText(v) : 'Any';
      if (k === 'folder') return v ? v.split(' / ').pop() : 'Any';
      return v || 'Any';
    },
    vmFilterBlank() { return { result: '', verified: '', job: '', vc: '', dc: '', cluster: '', host: '', folder: '', tag: '', tvc: '', repo: '', role: '', freq: '', depth: '' }; },
    // The roles found on the machines loaded (domain controller, SQL Server ...).
    vmRolesPresent() {
      const vms = this.vms;
      if (vmOptMemo.vms !== vms) vmOptMemo = { vms, f: {} };
      if (!vmOptMemo.f.__roles) {
        const set = new Set();
        for (const v of vms) for (const r of this.vmRoles(v)) set.add(r);
        vmOptMemo.f.__roles = Array.from(set).sort((x, y) => this.roleLabel(x).localeCompare(this.roleLabel(y)));
      }
      return vmOptMemo.f.__roles;
    },
    vmOptionsOf(field) {
      const vms = this.vms;
      if (vmOptMemo.vms !== vms) vmOptMemo = { vms, f: {} };
      if (!vmOptMemo.f[field]) {
        const set = new Set();
        for (const v of vms) { const x = v[field]; if (x) set.add(String(x)); }
        vmOptMemo.f[field] = Array.from(set).sort((a, b) => a.localeCompare(b, undefined, { numeric: true, sensitivity: 'base' }));
      }
      return vmOptMemo.f[field];
    },
    vmRepos() { return this.vmOptionsOf('repository_name'); },
    vmHosts() { return this.vmPlaceOpts('host'); },
    // Where a machine sits in vCenter, for the filters: datacenter (the first
    // part of its folder path), cluster, host, folder and tags.
    vmDc(v) { return (v._folder && v._folder[0]) || ''; },
    vmFolderKey(v) { return v._folder && v._folder.length > 1 ? v._folder.join(' / ') : ''; },
    vmInFolder(v, f) { const p = this.vmFolderKey(v); return p === f || p.startsWith(f + ' / '); },
    vmTagKeys(v) { return (v._tags || []).map(t => (t.c ? t.c + ': ' : '') + t.t); },
    vmPlaceVals(v, kind) {
      if (kind === 'dc') return [this.vmDc(v)];
      if (kind === 'cluster') return [v.vc_cluster || ''];
      if (kind === 'host') return [v.vc_host || ''];
      if (kind === 'tag') return this.vmTagKeys(v);
      // A folder and every folder above it, so picking a parent takes in all below.
      const f = v._folder || [], out = [];
      for (let i = 2; i <= f.length; i++) out.push(f.slice(0, i).join(' / '));
      return out;
    },
    // The choices of one of these filters, among the machines the wider
    // choices leave: vCenter > datacenter > cluster > host, and folder and
    // tag within the vCenter and datacenter.
    vmPlaceOpts(kind) {
      const vms = this.vms, f = this.vmFilter;
      const useDc = kind === 'cluster' || kind === 'host' || kind === 'folder' || kind === 'tag';
      const useCl = kind === 'host';
      const key = '__place|' + kind + '|' + f.vc + '|' + (useDc ? f.dc : '') + '|' + (useCl ? f.cluster : '');
      if (vmOptMemo.vms !== vms) vmOptMemo = { vms, f: {} };
      if (!vmOptMemo.f[key]) {
        const set = new Set();
        for (const v of vms) {
          if (f.vc && (v.vcenter || '') !== f.vc) continue;
          if (useDc && f.dc && this.vmDc(v) !== f.dc) continue;
          if (useCl && f.cluster && (v.vc_cluster || '') !== f.cluster) continue;
          for (const x of this.vmPlaceVals(v, kind)) if (x) set.add(x);
        }
        vmOptMemo.f[key] = Array.from(set).sort((a, b) => a.localeCompare(b, undefined, { numeric: true, sensitivity: 'base' }));
      }
      return vmOptMemo.f[key];
    },
    // Shown when it has a choice to make, or holds one.
    // A single cluster, folder or tag still narrows the list (machines on a
    // standalone host, outside the folder, without the tag), so one is enough.
    vmPlaceShown(kind) { const n = this.vmPlaceOpts(kind).length; return n > 1 || (n === 1 && kind !== 'dc' && kind !== 'host') || !!this.vmFilter[kind]; },
    vmPrunePlace() {
      const f = this.vmFilter;
      for (const k of ['dc', 'cluster', 'host', 'folder', 'tag']) if (f[k] && !this.vmPlaceOpts(k).includes(f[k])) f[k] = '';
    },
    vmFilterActive() {
      const f = this.vmFilter;
      return !!(f.result || f.verified || f.job || f.vc || f.dc || f.cluster || f.host || f.folder || f.tag || f.tvc || f.repo || f.role || f.freq || f.depth || this.tbl.vms.q);
    },

    clearVmFilters() {
      this.vmFilter = this.vmFilterBlank();
      this.tbl.vms.q = '';
      if (this.vmSearch) { this.vmSearch = ''; this.loadVms(); }
    },

    // The list the table renders: scope from the server, then these filters,
    // then the shared search-and-sort layer. One function so the table, the
    // count, the export and "select all visible" can never disagree about
    // what "shown" means.
    vmRows() { return this.vmView().rows; },

    // The rows actually in the DOM: one page of vmRows().
    vmShown() {
      const size = this.vmPgSize, p = this.vmPgNow();
      return this.vmRows().slice((p - 1) * size, p * size);
    },
    vmPages() { return Math.max(1, Math.ceil(this.vmRows().length / this.vmPgSize)); },

    // ---- List, Folders or Tags (06-07/11/2026) -------------------------------
    // Folders and Tags are both trees; List is the paged list.
    vmTree() { return this.vmLayout === 'folders' || this.vmLayout === 'tags'; },
    // What the table body draws: one page of the list, or the tree with its
    // closed branches left out (no pages: a folder or tag is the unit).
    vmBody() {
      if (!this.vmTree()) return this.vmShown();
      const t = this.vmTreeOf(), out = [];
      let skip = -1;
      for (const it of t.flat) {
        const d = it._f ? it.depth : t.depth.get(it.id);
        if (skip >= 0 && d > skip) continue;
        skip = -1;
        out.push(it);
        if (it._f && !this.vmFolderIsOpen(it)) skip = it.depth;
      }
      return out;
    },
    setVmLayout(k) {
      if (this.vmLayout === k) return;
      this.vmLayout = k;
    },
    // The rows as the table orders them, for the drawer's up and down.
    vmOrdered() { return this.vmTree() ? this.vmTreeOf().uniq : this.vmRows(); },
    // The tree of vmRows(): vCenter (only when there are several), the
    // datacenter, then each folder; subfolders first, then the machines in
    // the list's own sort. Built once per list, filter and sort.
    // Tags (07/11/2026): category, then tag. A machine with several tags is
    // under each of them; the extra rows are thin copies (Object.create) with
    // their own key, so the row template and every id lookup still work.
    vmTreeOf() {
      const rows = this.vmRows(), multi = this.vmMultiVc, lay = this.vmLayout;
      if (vmTreeMemo.rows === rows && vmTreeMemo.multi === multi && vmTreeMemo.lay === lay) return vmTreeMemo.out;
      const root = { kids: new Map(), vms: [] };
      const paths = v => {
        const head = multi ? [{ k: 'vc', t: v.vcenter ? this.vcShort(v.vcenter) : 'vCenter not known', title: v.vcenter || '' }] : [];
        if (lay === 'tags') {
          if (!v._tags || !v._tags.length) return [head.concat([{ k: 'none', t: v._tags ? 'No tag' : 'Tags not read yet' }])];
          return v._tags.map(g => head.concat([{ k: 'cat', t: g.c || 'No category' }, { k: 'tag', t: g.t, tk: (String(g.c || '') + ':' + String(g.t || '')).toLowerCase() }]));
        }
        const parts = head.slice();
        if (v._folder) v._folder.forEach((t, i) => parts.push({ k: i === 0 ? 'dc' : 'f', t: t, fp: v._folder.slice(0, i + 1) }));
        else parts.push({ k: 'none', t: 'Folder not known' });
        return [parts];
      };
      for (const v of rows) {
       paths(v).forEach((parts, pi) => {
        const item = pi === 0 ? v : Object.freeze(Object.assign(Object.create(v), { _rk: 'g' + pi + ':' + v.id }));
        let node = root, key = (lay === 'tags' ? 't' : 'f');
        for (const p of parts) {
          key += '\u0001' + p.k + ':' + p.t;
          let c = node.kids.get(key);
          if (!c) {
            c = { key: key, k: p.k, name: p.t, title: p.title || '', kids: new Map(), vms: [],
                  vc: String(v.vcenter || '').toLowerCase(), parts: p.fp || null, fk: p.fp ? this.folderKey(v.vcenter, p.fp) : '', tk: p.tk || '' };
            node.kids.set(key, c);
          }
          node = c;
        }
        node.vms.push(item);
       });
      }
      const flat = [], order = [], depth = new Map(), anc = new Map(), folders = [];
      const walk = (node, d, path) => {
        const kids = Array.from(node.kids.values())
          .sort((a, b) => ((a.k === 'none') - (b.k === 'none')) || collator.compare(a.name, b.name));
        for (const c of kids) {
          const f = { _f: true, key: c.key, k: c.k, name: c.name, title: c.title, depth: d,
                      n: 0, failed: 0, pick: [], vc: c.vc, parts: c.parts, fk: c.fk, tk: c.tk };
          const p = path.concat(c.key);
          flat.push(f); folders.push(f);
          const from = order.length;
          walk(c, d + 1, p);
          for (const v of c.vms) { flat.push(v); order.push(v); depth.set(v.id, d + 1); if (!anc.has(v.id)) anc.set(v.id, p); }
          // Each machine once, though it may be under two of the folder's tags.
          const seen = new Set();
          for (let i = from; i < order.length; i++) {
            const v = order[i];
            if (seen.has(v.id)) continue;
            seen.add(v.id);
            f.n++;
            if (v._result === 'failed') f.failed++;
            if (this.vmCanVerify(v)) f.pick.push(v.id);
          }
        }
      };
      walk(root, 0, []);
      const ids = new Set(), uniq = order.filter(v => !ids.has(v.id) && ids.add(v.id));
      const out = { flat: flat, order: order, uniq: uniq, depth: depth, anc: anc, folders: folders };
      vmTreeMemo = { rows: rows, multi: multi, lay: lay, out: out };
      return out;
    },
    // Open unless the operator closed it. A long list starts with only the
    // top (vCenter, datacenter) open; a search or filter opens everything,
    // so what it found is on screen.
    vmFolderIsOpen(f) {
      const o = this.vmFolderOpen[f.key];
      if (o !== undefined) return o;
      if (this.vmFilterActive()) return true;
      return this.vmRows().length <= 100 || f.depth < (this.vmMultiVc ? 2 : 1);
    },
    // From Settings > Virtual labs to a folder with its own rule (08/11/2026):
    // Virtual Machines in Folders view, the folder and its parents opened,
    // scrolled to and marked for a moment.
    vmFolderFlash: '',
    vmFolderToggle(f) {
      this.vmFolderOpen = Object.assign({}, this.vmFolderOpen, { [f.key]: !this.vmFolderIsOpen(f) });
    },
    // One button for both: Expand all while any folder is closed.
    vmFoldersAnyShut() { return this.vmTreeOf().folders.some(f => !this.vmFolderIsOpen(f)); },
    vmFoldersOpenN() { return this.vmTreeOf().folders.filter(f => this.vmFolderIsOpen(f)).length; },
    // Closed as far as "Close all" goes: only the vCenters, datacenters and categories stay open.
    vmFoldersAllShut() { return !this.vmTreeOf().folders.some(f => this.vmFolderIsOpen(f) && !(f.k === 'vc' || f.k === 'dc' || f.k === 'cat')); },
    vmFoldersAll(open) {
      const next = {};
      // Collapse keeps vCenters and datacenters open: their folders are the list.
      for (const f of this.vmTreeOf().folders) next[f.key] = open || f.k === 'vc' || f.k === 'dc' || f.k === 'cat';
      this.vmFolderOpen = next;
    },
    vmFolderPicked(f) { return f.pick.length > 0 && f.pick.every(id => this.vmPick[id]); },
    vmFolderPick(f) {
      const next = Object.assign({}, this.vmPick), all = this.vmFolderPicked(f);
      for (const id of f.pick) { if (all) delete next[id]; else next[id] = true; }
      this.vmPick = next;
    },
    vmFolderPickTitle(f) {
      if (!f.pick.length) return 'Nothing in this folder has a restore point to boot';
      return (this.vmFolderPicked(f) ? 'Clear the ' : 'Select the ') + this.plural(f.pick.length, 'machine') +
             ' in this folder that can be verified';
    },
    // The machine's name lines up with the folder icon of a subfolder
    // beside it (chevron 13 + gap 7 past the indent).
    vmIndent(v) {
      if (!this.vmTree()) return '';
      const d = this.vmTreeOf().depth.get(v.id) || 1;
      return 'padding-left:' + (8 + d * 18 + 20) + 'px';
    },
    vmFolderPathText(v) { return v._folder ? v._folder.join(' / ') : ''; },
    // The page shown: the one asked for, or the last there is when a filter
    // has left fewer (read, never written, during a render).
    vmPgNow() { return Math.min(Math.max(1, this.vmPg), this.vmPages()); },
    vmGo(p) {
      const n = Math.min(this.vmPages(), Math.max(1, p));
      if (n === this.vmPgNow()) return;
      this.vmPg = n;
      this.$nextTick(() => { const t = this.$refs.vmWrap; if (t && t.getBoundingClientRect().top < 0) t.scrollIntoView({ block: 'start' }); });
    },
    setVmPgSize(n) {
      // Stay on the page that holds the first row now on screen.
      const first = (this.vmPgNow() - 1) * this.vmPgSize;
      this.vmPgSize = n;
      this.vmPg = Math.floor(first / n) + 1;
      try { localStorage.setItem('sba.vmPageSize', String(n)); } catch (_) {}
    },
    vmRangeText() {
      const t = this.vmRows().length; if (!t) return '';
      const a = (this.vmPgNow() - 1) * this.vmPgSize + 1, b = Math.min(t, a + this.vmPgSize - 1);
      return a + '–' + b + ' of ' + t;
    },

    // The table, the count, the result tabs, select-all and the export all
    // ask for this within one render -- it used to be computed, sort
    // included, four or five times over. Every reactive input is READ on
    // every call (that is what keeps the bindings subscribed), and only the
    // work is skipped when none of them has changed. The sort is its own
    // stage, so typing in the search box filters an already sorted list.
    vmView() {
      const f = this.vmFilter, st = this.tbl.vms, vms = this.vms;
      const q = (st.q || '').trim().toLowerCase();
      const sortKey = st.sort + '|' + st.dir;
      const key = [f.result, f.verified, f.job, f.vc, f.dc, f.cluster, f.host, f.folder, f.tag, f.tvc, f.repo, f.role, f.freq, f.depth, f.tvc ? this._settingsBase : '', q, sortKey].join('\u0001');
      if (vmMemo.vms === vms && vmMemo.key === key) return vmMemo.out;

      let sorted = vmMemo.sorted;
      if (vmMemo.vms !== vms || vmMemo.sortKey !== sortKey) {
        const sign = st.dir === 'asc' ? 1 : -1, col = st.sort;
        sorted = vms.slice().sort((a, b) => {
          const av = a[col], bv = b[col];
          const an = av === null || av === undefined || av === '';
          const bn = bv === null || bv === undefined || bv === '';
          if (an || bn) return an && bn ? 0 : (an ? 1 : -1);
          return this.tCmp(av, bv) * sign;
        });
      }

      const base = [], counts = {};
      for (const v of sorted) {
        if (f.verified && v._bucket !== f.verified) continue;
        if (f.job && (v.backup_job_name || '') !== f.job) continue;
        if (f.vc && (v.vcenter || '') !== f.vc) continue;
        if (f.dc && this.vmDc(v) !== f.dc) continue;
        if (f.cluster && (v.vc_cluster || '') !== f.cluster) continue;
        if (f.folder && !this.vmInFolder(v, f.folder)) continue;
        if (f.tag && !this.vmTagKeys(v).includes(f.tag)) continue;
        if (f.tvc && this.vmTestVc(v).vc !== f.tvc) continue;
        if (f.repo && (v.repository_name || '') !== f.repo) continue;
        if (f.host && (v.vc_host || '') !== f.host) continue;
        if (f.role && !this.vmRoles(v).includes(f.role)) continue;
        if (f.freq && (f.freq === 'overdue' ? !(v.overdue && !v.is_excluded) : this.fqOf(v) !== f.freq)) continue;
        if (f.depth && (f.depth.startsWith('w:') ? v.depth_why !== f.depth.slice(2) : v.depth !== f.depth)) continue;
        if (q && !v._hay.includes(q)) continue;
        base.push(v);
        counts[v._result] = (counts[v._result] || 0) + 1;
      }
      const rows = f.result ? base.filter(v => v._result === f.result) : base;
      const out = { rows: rows, counts: counts, baseCount: base.length };
      vmMemo = { vms: vms, key: key, sortKey: sortKey, sorted: sorted, out: out };
      return out;
    },


    // How long a machine has been missing from vCenter. Reads from
    // last_seen_utc, which since 2026-09-12 is only stamped while the machine
    // is actually there -- before that it was rewritten on every refresh and
    // every stale machine claimed to have been seen minutes ago.
    vmGoneFor(v) {
      if (!v || !v.last_seen_utc) return '';
      const days = Math.floor((Date.now() - new Date(v.last_seen_utc).getTime()) / 86400000);
      if (days < 1) return 'gone since today';
      if (days === 1) return 'gone for a day';
      if (days < 60) return 'gone for ' + days + ' days';
      const months = Math.round(days / 30);
      return 'gone for about ' + months + ' months';
    },

    vmCountText() {
      const shown = this.vmRows().length, total = this.vms.length;
      const noun = total === 1 ? 'machine' : 'machines';
      if (shown === total) return total + ' ' + noun;
      return shown + ' of ' + total + ' ' + noun;
    },

    async loadSettings() {
      this.settings = await this.api('/api/settings') || {};
      this._settingsBase = JSON.stringify(this.settings);
      this.loadShotUse();
    },

    async loadConfig() {
      const c = await this.api('/api/config');
      if (c) {
        this.config = c;
        this._cfgBase = this.cfgKey(c);
        if (c.run && c.run.time) this.runTimeDraft = c.run.time;
      }
    },

    async loadSmtp() {
      const s = await this.api('/api/smtp');
      if (s) {
        // The API returns arrays; the inputs bind to comma-joined strings and
        // write back a string, so both shapes have to be tolerated.
        s.To = Array.isArray(s.To) ? s.To : (s.To ? [s.To] : []);
        s.Cc = Array.isArray(s.Cc) ? s.Cc : (s.Cc ? [s.Cc] : []);
        this.smtp = s;
        this._smtpBase = this.smtpKey(s);
      }
    },

    async loadSchedule() {
      this.schedule = await this.api('/api/schedule');
      if (this.schedule) {
        // The registered task is the truth -- it is what fires. config.json's
        // run.time can disagree with it (a task changed in the Windows
        // console, or registered by another copy), and the form showed the
        // file's value beside a task firing at a different hour.
        const t = this.schedule.task;
        if (t && t.TimeOfDay) this.runTimeDraft = t.TimeOfDay;
        else if (this.schedule.runTime) this.runTimeDraft = this.schedule.runTime;
        if (this.schedule.task && this.schedule.task.RunAsUser) this.runAsDraft = this.schedule.task.RunAsUser;
      }
    },

    async loadCalendar() {
      const m = this.calMonth;
      const l = await this.api('/api/calendar?month=' + m) || [];
      if (m !== this.calMonth) return;          // another month was asked for meanwhile
      this.calRuns = l;
      this.calPickDefault();
      this.loadWindows().catch(() => {});
    },

    // ---- actions -----------------------------------------------------
    // A refresh reads three remote systems and can take minutes on a large
    // estate. It runs in a worker on the server, so the POST returns at once
    // and progress is polled; the rest of the console, F5 included, keeps
    // working meanwhile. It used to be one long streamed response on the
    // only thread the listener had, and nothing else could be answered
    // until it closed.
    // The refresh buttons ask first (31/10/2026): a refresh reads every
    // system again for minutes, so a stray click should not start one.
    async askRefresh() {
      if (this.busy) return;
      const last = this.inv && this.inv.lastRefreshUtc ? this.fmtDate(this.inv.lastRefreshUtc) : '';
      const ok = await this.ask({ title: 'Refresh the inventory now?',
        body: 'Reads Veeam, the VBR REST API and every vCenter again. It can take a few minutes; nothing in Veeam is changed and nothing is booted.' +
              (last ? ' Last read ' + last + '.' : ''),
        confirmText: 'Refresh now' });
      if (ok) await this.refreshInventory();
    },
    async refreshInventory() {
      if (this.busy) return;
      try {
        const r = await fetch('/api/inventory/refresh', {
          method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}'
        });
        if (r.status === 401) {
          this.authed = false; this.me = null;
          this.authError = 'Your session has ended. Sign in again.';
          return;
        }
        // 409 is somebody else's refresh -- another tab, another operator --
        // and the useful thing is to watch it rather than to complain.
        if (!r.ok && r.status !== 409) {
          let msg = r.status + ' ' + r.statusText;
          try { const j = await r.json(); if (j && j.error) msg = j.error; } catch (_) {}
          this.notify(msg, 'crit');
          return;
        }
      } catch (e) {
        this.notify(e.message || String(e), 'crit');
        return;
      }
      await this.followRefresh(false);
    },

    // Follows the server's refresh to its end. Also how a page loaded while
    // one is running picks it up again: the event list is replayed from the
    // start, so the dock shows every step, not just those after the reload.
    async followRefresh(mini) {
      if (this._following) return;
      this._following = true;
      this.busy = true;
      const inv0 = (this.summary && this.summary.inventory) || null;
      this.refresh = { open: true, mini: !!mini, steps: [], done: false, error: '', elapsed: 0, summary: null, cid: '',
                       before: inv0 ? { eligible: inv0.Eligible, present: inv0.Present, labs: (this.summary.labs || []).filter(l => l.IsPresent).length } : null };

      // The clock is the server's, re-based on every poll, so a re-attached
      // dock shows the refresh's real age rather than time since the reload.
      let serverMs = 0, at = Date.now();
      this._refreshTimer = setInterval(() => {
        this.refresh.elapsed = Math.round((serverMs + Date.now() - at) / 1000);
      }, 250);

      const sleep = ms => new Promise(r => setTimeout(r, ms));
      let since = 0, misses = 0;
      try {
        for (;;) {
          let s;
          try {
            s = await this.api('/api/inventory/refresh/status?since=' + since, { quiet: true });
            misses = 0;
          } catch (e) {
            if (!this.authed) return;
            // A poll can fail and the refresh carry on regardless; only a
            // server that stays silent is reported.
            if (++misses >= 5) throw new Error('Lost contact with the server while the refresh was running.');
            await sleep(1500);
            continue;
          }
          serverMs = s.elapsedMs || 0; at = Date.now();
          for (const e of (s.events || [])) this.onRefreshEvent(e);
          since = s.next;
          if (s.state !== 'running') break;
          await sleep(700);
        }
      } catch (e) {
        this.refresh.error = e.message || String(e);
        // A failure is never left folded away in the corner.
        this.refresh.mini = false;
        this.notify(this.refresh.error, 'crit');
      } finally {
        clearInterval(this._refreshTimer);
        this.refresh.done = true;
        this.busy = false;
        this._following = false;
        if (!this.refresh.error && this.authed) await this.afterRefresh();
      }
    },
    _following: false,

    // On load and every 30 seconds after: the inventory's clock, and whether
    // a refresh is running. Brief -- no progress events -- so it costs next
    // to nothing.
    //
    // A refresh somebody STARTED (this operator in another tab, a colleague)
    // is followed in the dock. The hourly one is not: nobody asked for it,
    // and a panel sliding open every hour would be exactly the interruption
    // the timer exists to avoid. When it lands, the lists quietly reload.
    async loadInvStatus(noReload) {
      let s = null;
      try { s = await this.api('/api/inventory/refresh/status?brief=1', { quiet: true }); } catch (_) { return; }
      if (!s) return;
      const before = this.inv.lastRefreshUtc;
      const draftWasCurrent = this.invIntervalDraft === this.inv.intervalMinutes;
      this.inv = {
        state: s.state, trigger: s.trigger, lastRefreshUtc: s.lastRefreshUtc,
        nextAutoUtc: s.nextAutoUtc, intervalMinutes: s.intervalMinutes, autoOwner: s.autoOwner
      };
      if (draftWasCurrent) this.invIntervalDraft = s.intervalMinutes;

      if (s.state === 'running' && s.trigger === 'manual' && !this._following) this.followRefresh(true);
      if (!noReload && before && s.lastRefreshUtc && s.lastRefreshUtc !== before && !this._following) {
        this.dropVmCache();
        if (this.page === 'vms') this.loadVms();
        if (this.page === 'labs') this.loadLabs();
        this.loadSummary(true);
      }
    },

    invNextText() {
      const i = this.inv;
      if (!i.intervalMinutes) return 'off';
      if (i.state === 'running') return 'running now';
      if (!i.nextAutoUtc) return 'not scheduled';
      const ms = new Date(i.nextAutoUtc).getTime() - Date.now();
      if (ms <= 60000) return 'within a minute';
      return 'in ' + Math.round(ms / 60000) + ' min';
    },

    async saveInvInterval() {
      const n = Math.max(0, Math.min(1440, Math.round(Number(this.invIntervalDraft) || 0)));
      await this.api('/api/settings', { method: 'PUT', body: JSON.stringify({ 'inventory.autoRefreshMinutes': n }) });
      this.invIntervalDraft = n;
      await this.loadInvStatus();
      this.notify(n ? ('The inventory will refresh itself every ' + (n === 1 ? 'minute' : n + ' minutes') + '.') : 'Automatic inventory refresh is off.');
    },

    // "12 min ago" for anything within a day, the date after that.
    fmtAgo(d) {
      if (!d) return 'never';
      const t = new Date(d).getTime();
      if (isNaN(t)) return String(d);
      const m = Math.round((Date.now() - t) / 60000);
      if (m < 1) return 'just now';
      if (m < 60) return m + ' min ago';
      const h = Math.floor(m / 60);
      if (h < 24) return h + ' h ' + (m % 60) + ' min ago';
      const days = Math.floor(h / 24);
      if (days === 1) return 'yesterday';
      if (days < 30) return days + ' days ago';
      return this.fmtDay(d);
    },

    onRefreshEvent(e) {
      if (e.type === 'plan') {
        this.refresh.cid = e.correlationId || '';
        this.refresh.steps = (e.steps || []).map(s => ({
          key: s.key, label: s.label, hint: s.hint,
          state: 'pending', detail: '', what: '', done: 0, total: 0, ms: null
        }));
        return;
      }
      if (e.type === 'done') {
        this.refresh.summary = { labs: e.labs, vms: e.vms, elapsedMs: e.elapsedMs };
        // Anything still marked running finished with the response.
        this.refresh.steps.forEach(s => { if (s.state === 'running') s.state = 'done'; });
        return;
      }
      if (e.type === 'error') {
        this.refresh.error = e.message || 'Refresh failed.';
        this.refresh.mini = false;
        return;
      }

      const step = this.refresh.steps.find(s => s.key === e.key);
      if (!step) return;
      if (e.type === 'step') {
        step.state = e.state;
        if (e.detail) step.detail = e.detail;
        if (e.total) step.total = e.total;
        if (typeof e.elapsedMs === 'number') step.ms = e.elapsedMs;
      } else if (e.type === 'tick') {
        step.state = 'running';
        step.done = e.done; step.total = e.total;
        step.detail = e.done + ' of ' + e.total + (e.detail ? '  ·  ' + e.detail : '');
        step.what = e.detail || '';
      }
    },

    async afterRefresh() {
      // The table being looked at goes FIRST, and the order is the whole
      // point. The listener answers one request at a time, so these do not
      // overlap however they are written -- they queue. Measured 2026-09-24:
      // /api/summary 515 ms, /api/setup 506 ms, /api/labs 5, /api/rotation 13,
      // and /api/vms just 74. Loading the machines last meant the operator
      // watched a finished discovery sit on a stale table for about a second
      // while three panels they were not looking at went first.
      //
      // The VM query was never the slow part. (Both 500 ms endpoints were one
      // CIM call to the Task Scheduler, which is now cached -- see
      // Get-SbaScheduledTask -- so the tail behind this is far shorter too.)
      // Every cached list predates the refresh. The one on screen stays up
      // until its replacement lands; the others are simply forgotten.
      this.dropVmCache();
      // true: this function reloads the lists itself, just below.
      this.loadInvStatus(true);
      if (this.page === 'vms') await this.loadVms();
      await this.loadSummary();
      await this.loadLabs();
      await this.loadRotation();
      // Whichever button started this, a successful refresh is what completes
      // the third step of the checklist.
      this.loadSetup(true);
      if (this.refresh.summary) {
        this.notify('Inventory refreshed: ' + this.plural(this.refresh.summary.vms.Summary.Eligible, 'machine') + ' in rotation' +
                    ', ' + this.plural(this.refresh.summary.labs.Labs, 'lab') + '.');
      }
    },

    // 'warn' used to read "skipped", which was wrong in the way that matters:
    // the leftover-backup-data step reports warn when it FINDS something, so a
    // real finding -- 13 machines still sitting in two backups, measured
    // 2026-09-14 -- was labelled as though the check had not run. A step that
    // found something must not look like a step that was passed over.
    // How long a finished step took, from the server's own stopwatch.
    fmtStepMs(ms) {
      if (ms < 1000) return ms + ' ms';
      if (ms < 60000) return (ms / 1000).toFixed(1) + ' s';
      const s = Math.round(ms / 1000);
      return Math.floor(s / 60) + 'm ' + (s % 60) + 's';
    },

    // The refresh window: the step at work (or the next one), where it
    // stopped, and each step's bar on one shared time axis.
    rfCur() {
      const st = this.refresh.steps;
      let i = st.findIndex(s => s.state === 'running');
      if (i < 0) i = st.findIndex(s => s.state === 'pending');
      return i < 0 ? null : { i, s: st[i] };
    },
    rfStopAt() {
      const st = this.refresh.steps, i = st.findIndex(s => s.state === 'error');
      return i >= 0 ? 'Stopped at step ' + (i + 1) + ' of ' + st.length + ' · ' + st[i].label : 'Stopped';
    },
    rfSource(k) {
      return ({ veeam: 'Veeam', labs: 'Veeam', vbr: 'VBR', vcenter: 'vCenter', rp: 'Database', persist: 'Database', jobs: 'Veeam', stale: 'Veeam' })[k] || '';
    },
    // The step at work has no server time yet: it is given whatever of the
    // clock the finished steps have not used, so its bar grows live.
    rfRunMs() {
      const used = this.refresh.steps.reduce((a, s) => a + (s.state !== 'running' && s.ms ? s.ms : 0), 0);
      return Math.max(0, this.refresh.elapsed * 1000 - used);
    },
    rfMs(s) { return s.state === 'running' ? this.rfRunMs() : (s.ms || 0); },
    rfWf(i) {
      const st = this.refresh.steps;
      const all = st.reduce((a, s) => a + this.rfMs(s), 0);
      const span = Math.max(1, this.refresh.done ? all : Math.max(all, this.refresh.elapsed * 1000));
      const off = st.slice(0, i).reduce((a, s) => a + this.rfMs(s), 0);
      const w = this.rfMs(st[i]) * 100 / span;
      return { left: (off * 100 / span).toFixed(2) + '%', width: 'max(3px, ' + w.toFixed(2) + '%)' };
    },
    rfTime(s) {
      if (s.state === 'pending') return '';
      if (s.state === 'error') return 'failed';
      if (s.state === 'running') return this.fmtStepMs(Math.floor(this.rfRunMs() / 100) * 100);
      return s.ms !== null ? this.fmtStepMs(s.ms) : 'done';
    },
    // The estate in three numbers, each against what the console showed
    // before the refresh.
    rfSum() {
      const s = this.refresh.summary, b = this.refresh.before;
      if (!s) return [];
      const d = (now, was) => {
        if (b === null || was === undefined || was === null) return { delta: '', cls: '' };
        const v = now - was;
        return v ? { delta: (v > 0 ? '+' : '−') + Math.abs(v), cls: v > 0 ? 'is-up' : 'is-down' } : { delta: 'no change', cls: '' };
      };
      const el = (s.vms && s.vms.Summary && s.vms.Summary.Eligible) || 0, pr = (s.vms && s.vms.Summary && s.vms.Summary.Present) || 0, lb = (s.labs && s.labs.Labs) || 0;
      return [
        Object.assign({ k: 'e', n: el, label: 'in rotation' }, d(el, b && b.eligible)),
        Object.assign({ k: 'p', n: pr, label: 'machines in vCenter' }, d(pr, b && b.present)),
        Object.assign({ k: 'l', n: lb, label: lb === 1 ? 'virtual lab' : 'virtual labs' }, d(lb, b && b.labs))
      ];
    },

    // ---- minimised refresh dock -------------------------------------
    // The pip is the whole status signal once the panel is folded away, so it
    // carries the outcome by colour and only pulses while work is happening.
    refreshPipClass() {
      if (this.refresh.error) return 'crit';
      if (this.refresh.done)  return 'ok';
      return 'live';
    },

    // One line that has to say where the refresh got to. The step's own detail
    // is preferred over its label because it carries the counter ("12 of 48").
    refreshMiniSub() {
      if (this.refresh.error) return this.refresh.error;
      const steps = this.refresh.steps;
      if (this.refresh.done) {
        const s = this.refresh.summary;
        return s ? this.plural(s.vms?.Summary?.Eligible || 0, 'machine') + ' in rotation' : 'finished';
      }
      if (!steps.length) return 'connecting';
      const i = steps.findIndex(s => s.state === 'running');
      if (i < 0) return 'step 1 of ' + steps.length + '  ·  starting';
      return 'step ' + (i + 1) + ' of ' + steps.length + '  ·  ' +
             (steps[i].detail || steps[i].label);
    },

    // ---- step timeline (05/10/2026) -----------------------------------------
    // One machine's story, step by step: this tool's own steps (host room,
    // the machine's networks, the lab rewrite, the job) and Veeam's, worded
    // on the server (ConvertTo-SbaStepView). Drawn by the run dock while a
    // machine is in the lab, by the run page afterwards and by a sandbox.
    // Built as markup because three places draw it and a running step ticks
    // every second.
    tlPhases: [
      { k: 'prepare', label: 'Prepare' },
      { k: 'boot',    label: 'Boot' },
      { k: 'test',    label: 'Test' },
      { k: 'cleanup', label: 'Clean up' }
    ],
    tlPhaseNames: { prepare: 'Preparing', lab: 'Virtual lab', boot: 'Booting the copy', test: 'Testing', cleanup: 'Cleaning up' },
    tlList(x) { return Array.isArray(x) ? x : (x ? [x] : []); },
    tlEsc(s) { return String(s == null ? '' : s).replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]); },
    // The lab's proxy appliance starting belongs with booting on the bar.
    tlStage(p) { return p === 'lab' ? 'boot' : (p || 'prepare'); },
    tlNow(steps) {
      const list = this.tlList(steps);
      for (let i = list.length - 1; i >= 0; i--) if (list[i].State === 'running') return list[i];
      return null;
    },
    tlSecs(iso) {
      if (!iso) return 0;
      const t = new Date(iso).getTime();
      return isNaN(t) ? 0 : Math.max(0, ((this.tick || Date.now()) - t) / 1000);
    },
    // "9 min 22 s" from a step's own line ("last time on this lab it took ..."),
    // so a long rewrite can show how far along it probably is.
    tlExpected(step) {
      const m = /it took (?:(\d+) h )?(?:(\d+) min)?\s*(?:(\d+) s)?/.exec((step && step.Detail) || '');
      if (!m || !(m[1] || m[2] || m[3])) return 0;
      return (+(m[1] || 0)) * 3600 + (+(m[2] || 0)) * 60 + (+(m[3] || 0));
    },
    tlDur(sec) {
      const s = Math.max(0, Math.round(sec || 0));
      if (s < 60) return s + ' s';
      if (s < 3600) return Math.floor(s / 60) + ' min ' + String(s % 60).padStart(2, '0') + ' s';
      return Math.floor(s / 3600) + ' h ' + String(Math.floor((s % 3600) / 60)).padStart(2, '0') + ' min';
    },
    tlClock(iso) {
      if (!iso) return '';
      const d = new Date(iso);
      if (isNaN(d)) return '';
      const p = n => String(n).padStart(2, '0');
      return p(d.getHours()) + ':' + p(d.getMinutes()) + ':' + p(d.getSeconds());
    },
    // Where the machine is: the stage of its running step, or of its last one.
    // done: the machine has its verdict, so every stage it reached is over.
    tlStepperHtml(steps, done, failed) {
      const list = this.tlList(steps);
      const order = this.tlPhases.map(p => p.k);
      const now = this.tlNow(list);
      const reached = new Set(list.map(s => this.tlStage(s.Phase)));
      // The stage where it went wrong: the first failed step before clean-up
      // (Veeam repeats the reason there); a failed verdict with no failed
      // step marks the last stage reached.
      let failAt = -1;
      for (const s of list) { const k = this.tlStage(s.Phase); if (s.State === 'fail' && k !== 'cleanup') { failAt = order.indexOf(k); break; } }
      if (failAt < 0 && failed) { for (let i = order.length - 1; i >= 0; i--) if (reached.has(order[i]) && order[i] !== 'cleanup') { failAt = i; break; } }
      const cur = now ? order.indexOf(this.tlStage(now.Phase)) : -1;
      return '<div class="tl-stepper">' + this.tlPhases.map((p, i) => {
        let st;
        if (i === failAt) st = 'fail';
        else if (!done && i === cur) st = 'cur';
        else if (reached.has(p.k) || (!done && i < cur)) st = 'done';
        else if (done || failAt >= 0 && i > failAt) st = 'skip';
        else st = 'todo';
        return '<div class="tl-stage is-' + st + '"><i></i><span>' + p.label + '</span></div>';
      }).join('') + '</div>';
    },
    tlIcon(state) {
      if (state === 'ok')   return '<svg viewBox="0 0 12 12" width="10" height="10" aria-hidden="true"><path d="M2.2 6.3l2.4 2.4 5.2-5.4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="square"/></svg>';
      if (state === 'fail') return '<svg viewBox="0 0 12 12" width="10" height="10" aria-hidden="true"><path d="M3 3l6 6M9 3l-6 6" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="square"/></svg>';
      if (state === 'warn') return '<svg viewBox="0 0 12 12" width="10" height="10" aria-hidden="true"><path d="M6 1.8v5.4" stroke="currentColor" stroke-width="2"/><rect x="5" y="8.6" width="2" height="2" fill="currentColor"/></svg>';
      if (state === 'skip') return '<svg viewBox="0 0 12 12" width="10" height="10" aria-hidden="true"><path d="M3 6h6" stroke="currentColor" stroke-width="2"/></svg>';
      // The step in progress: an hourglass that turns over (see .tl-glass).
      if (state === 'running') return '<svg class="tl-glass" viewBox="0 0 12 12" width="11" height="11" aria-hidden="true"><path d="M2.5 1.5h7M2.5 10.5h7M3.2 1.5c0 2.6 2.8 3 2.8 4.5S3.2 7.9 3.2 10.5M8.8 1.5c0 2.6-2.8 3-2.8 4.5s2.8 1.9 2.8 4.5" fill="none" stroke="currentColor" stroke-width="1.3" stroke-linecap="square"/><path d="M4.4 9.6h3.2L6 7.6z" fill="currentColor"/></svg>';
      return '';
    },
    // opts: { raw: show Veeam's own wording too, vm: show which machine (sandbox) }
    tlHtml(steps, opts) {
      const o = opts || {};
      const list = this.tlList(steps);
      if (!list.length) return '<div class="tl-empty">No steps yet.</div>';
      const esc = s => this.tlEsc(s);
      let html = '<ol class="tl">', ph = '';
      for (const s of list) {
        if (s.Phase !== ph) {
          ph = s.Phase;
          html += '<li class="tl-phase"><span>' + esc(this.tlPhaseNames[ph] || ph) + '</span></li>';
        }
        const run = s.State === 'running';
        const dur = run ? this.tlDur(this.tlSecs(s.StartUtc)) : (s.DurationSec > 0 ? this.tlDur(s.DurationSec) : '');
        const exp = run ? this.tlExpected(s) : 0;
        const pct = exp ? Math.min(96, Math.round(this.tlSecs(s.StartUtc) / exp * 100)) : 0;
        const who = o.vm && s.Vm ? '<span class="tl-vm">' + esc(s.Vm) + '</span>' : '';
        let raw = o.raw && s.Source === 'veeam' && s.Raw && s.Raw !== s.Label ? '<div class="tl-raw">Veeam: ' + esc(s.Raw) + '</div>' : '';
        const vb = o.raw ? this.tlVlogBlock(o.vlog, s) : null;
        if (vb) raw += this.tlVlogHtml(vb, s.State === 'fail', this.tlList(o.vlog.Blocks).indexOf(vb));
        // The list is redrawn every second while a step runs, which would
        // restart the hourglass's turn each time and so freeze it. The phase
        // comes from the clock, so the turn carries on across redraws.
        const ph0 = run ? ' style="--ph:-' + (Date.now() % 2400) + 'ms"' : '';
        html += '<li class="tl-step is-' + esc(s.State) + (s.Source === 'sba' ? ' is-ours' : '') + '"' + ph0 + '>' +
          '<span class="tl-node">' + this.tlIcon(s.State) + '</span>' +
          '<div class="tl-main"><div class="tl-label">' + who + esc(s.Label) + '</div>' +
          (s.Detail ? '<div class="tl-detail">' + esc(s.Detail) + '</div>' : '') + raw +
          (exp ? '<div class="tl-est"><i style="width:' + pct + '%"></i></div>' : '') +
          '</div>' +
          '<div class="tl-meta"><span class="tl-time">' + esc(this.tlClock(s.StartUtc)) + '</span>' +
          (dur ? '<span class="tl-dur' + (run ? ' live' : '') + '">' + esc(dur) + '</span>' : '') + '</div></li>';
      }
      return html + '</ol>';
    },
    // The dock's "now" panel for a machine in the lab: where it is, the step
    // it is on, a clock, and -- for a lab rewrite -- how far along it
    // probably is against the last one on that lab.
    tlNowHtml(v, steps) {
      const esc = s => this.tlEsc(s);
      const list = this.tlList(steps);
      const now = this.tlNow(list);
      const last = list.length ? list[list.length - 1] : null;
      const s = now || last;
      const exp = now ? this.tlExpected(now) : 0;
      const el = now ? this.tlSecs(now.StartUtc) : 0;
      const pct = exp ? Math.min(100, Math.round(el / exp * 100)) : 0;
      return '<div class="tl-now">' +
        '<div class="tl-now-top"><span class="tl-now-vm">' + esc(v.vm_name) + '</span><span class="tl-now-lab">' + esc(v.lab_name || '') + '</span></div>' +
        this.tlStepperHtml(list, false, false) +
        '<div class="tl-now-row"><div class="tl-now-text">' +
          '<div class="tl-now-label">' + esc(s ? s.Label : 'Waiting for Veeam') + '</div>' +
          (s && s.Detail ? '<div class="tl-now-detail">' + esc(s.Detail) + '</div>' : '') +
        '</div>' +
        (now ? '<div class="tl-now-clock">' + this.fmtElapsed(el) + '</div>' : '') + '</div>' +
        (exp ? '<div class="tl-now-est"><div class="tl-now-bar"><i style="width:' + pct + '%"></i></div><span>' +
               (el > exp ? 'Longer than last time (' + this.tlDur(exp) + ')' : 'Last time ' + this.tlDur(exp)) + '</span></div>' : '') +
        '</div>';
    },
    // Keeps a streaming timeline on its newest step, unless the reader has
    // scrolled up to read an earlier one.
    tlFollow(el) {
      if (!el) return;
      if (!el._tlBound) {
        el._tlBound = true; el._tlPinned = true;
        el.addEventListener('scroll', () => { el._tlPinned = (el.scrollHeight - el.scrollTop - el.clientHeight) < 24; });
      }
      if (el._tlPinned) el.scrollTop = el.scrollHeight;
    },
    liveSteps(v) { return this.tlList(((this.live && this.live.steps) || {})[String(v.id)]); },
    liveHasSteps(v) { return this.liveSteps(v).length > 0; },
    // A machine in the lab now: handed over, no verdict yet.
    liveIsCurrent(v) {
      return !!v && !this.liveIsDone(v) && v.state && v.state !== 'Planned';
    },
    async liveToggleVm(v) {
      const k = String(v.id);
      if (this.liveOpen[k]) { this.liveOpen = Object.assign({}, this.liveOpen, { [k]: false }); return; }
      this.liveOpen = Object.assign({}, this.liveOpen, { [k]: true });
      if (!this.liveHasSteps(v)) {
        const st = await this.api('/api/runvm/' + v.id + '/log', { quiet: true });
        this.live.steps = Object.assign({}, this.live.steps || {}, { [k]: this.tlList(st) });
      }
    },

    fmtElapsed(sec) {
      const s = Math.max(0, Math.round(sec || 0));
      return Math.floor(s / 60) + ':' + String(s % 60).padStart(2, '0');
    },

    // The button opens the plan rather than a yes/no box. An operator about to
    // boot somebody's production backups should see WHICH machines, in WHICH
    // lab, for HOW long -- a browser confirm() cannot show any of that, and
    // "This boots real VMs. Continue?" is a question nobody can answer well.
    openRunAsk() {
      // One run at a time: while one is live the button's job is to show it.
      if (this.runIsLive()) { this.watchRun(); return; }
      this.runAsk = { open: true, busy: false, alreadyRan: null };
      // Refresh the preview so the list is this minute's, not this morning's.
      this.loadNextRun(true);
    },

    closeRunAsk() { this.runAsk.open = false; },

    async startRun(force) {
      this.runAsk.busy = true;
      try {
        this.live.onDemand = false;
        const r = await fetch('/api/run', {
          method: 'POST', headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ quota: this.planQuota || 0, force: !!force })
        });

        // 409 is the "today is already done" answer, and it arrives before
        // anything is spawned. It used to be a second confirm() on top of the
        // first; now it turns into a line inside the dialog that is already
        // open, with the button relabelled.
        if (r.status === 409) {
          const j = await r.json();
          if (j.inProgress) {
            this.runAsk.open = false;
            this.notify('A run is already in progress.', 'warn');
            this.watchRun();
            return;
          }
          this.runAsk.alreadyRan = j.run || {};
          return;
        }
        if (!r.ok) {
          if (r.status === 401) {
            this.authed = false; this.me = null;
            this.authError = 'Your session has ended. Sign in again.';
            return;
          }
          let msg = r.status + ' ' + r.statusText;
          try { const j = await r.json(); if (j && j.error) msg = j.error; } catch (_) {}
          throw new Error(msg);
        }

        const p = await r.json();
        this.runAsk.open = false;
        this.notify('Run started.');
        this.live.spawn = p;
        this.watchRun();
      } catch (e) {
        this.notify('The run could not be started: ' + e.message, 'crit');
      } finally {
        this.runAsk.busy = false;
      }
    },

    async runNow(force) {
      if (!force && !await this.ask({ title: 'Start a run now?', confirmText: 'Start', body: 'This boots real machines in your Virtual Labs now.' })) return;
      this.busy = true;
      try {
        this.live.onDemand = false;
        const r = await fetch('/api/run', {
          method: 'POST', headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ quota: this.planQuota || 0, force: !!force })
        });

        // 409 is the "today is already done" answer. It arrives in a second,
        // before anything is spawned -- the runner used to reach the same
        // conclusion only after a full inventory refresh, so the operator
        // waited a minute to be told nothing happened.
        if (r.status === 409) {
          const j = await r.json();
          const run = j.run || {};
          if (j.inProgress) {
            this.notify('A run is already in progress.', 'warn');
            this.watchRun();
            return;
          }
          const when = run.started_utc ? this.fmtDate(run.started_utc) : 'earlier today';
          const ok = await this.ask({ title: 'A run for today has already finished', confirmText: 'Run again',
            body: 'It started at ' + when + ' — ' + run.selected + ' selected, ' + run.passed + ' passed, ' +
                  run.failed + ' failed, ' + run.skipped + ' skipped.\n\n' +
                  'Running again verifies MORE machines today and takes them out of this cycle’s pool early.' });
          if (!ok) return;
          this.busy = false;
          return await this.runNow(true);
        }

        if (!r.ok) {
          if (r.status === 401) {
            this.authed = false; this.me = null;
            this.authError = 'Your session has ended. Sign in again.';
            return;
          }
          let msg = r.status + ' ' + r.statusText;
          try { const j = await r.json(); if (j && j.error) msg = j.error; } catch (_) {}
          throw new Error(msg);
        }

        const p = await r.json();
        // The process id used to be in this message. It told the operator
        // nothing they could act on; what they need to know is that it is
        // running somewhere else and this window is free.
        this.notify('The run has started. It keeps going if you close this page.');
        this.watchRun();
      } catch (e) {
        this.notify(e.message || String(e), 'crit');
      } finally { this.busy = false; }
    },

    // ---- live run ---------------------------------------------------------

    // A run is live if this browser is watching one, or if the server said
    // so the last time the summary was read -- a run started by the
    // Scheduled Task, or from somebody else's browser, counts just as much.
    runIsLive() {
      if (this.live.run && this.live.run.status === 'running') return true;
      if (this.live.alive) return true;                       // runner up, run row not written yet
      return !!(this.summary && (this.summary.activeRunId || this.summary.runStarting));
    },
    // "Starting" until the run has its row: the runner refreshes the
    // inventory first, which takes a minute or more.
    // Before the run has its row: what the runner is doing. Verify now reads
    // only the machines picked; a rotation run refreshes the inventory first.
    liveStartingText() {
      return this.live.onDemand
        ? 'Reading the newest restore points of the machines you picked, then handing them to Veeam. This takes a few seconds.'
        : 'The run brings the inventory up to date first (when it is recent, only the newest restore points are read again), then draws its machines from the pool. Nothing is booted until that finishes.';
    },
    // ---- the steps before the run has a row (rewritten 22/11/2026) --------
    // What the runner really does before it opens the run, in its order
    // (Invoke-SbaOrchestratorRun), read from this runner's own log lines
    // (/api/run/active, by its correlation id):
    //   1. the checks (maintenance window, a run going, today done),
    //   2. the inventory: only the newest restore points when the background
    //      refresh is recent, else a full read whose steps are shown as they
    //      finish, in the order they run (Veeam, labs first, then machines),
    //      or, for Verify now, the restore points of the machines picked,
    //   3. the draw (not for Verify now), 4. the placement.
    // Then the run row exists and the dock shows the machines. A runner that
    // stops before that says why (a maintenance window, today done, a run
    // going) or, with no word from it, that it stopped.
    liveStartEv(kind) { return (this.live.startSteps || []).filter(e => e.Kind === kind); },
    liveStartOne(kind) { const l = this.liveStartEv(kind); return l.length ? l[l.length - 1] : null; },
    liveStartCtx(e, k) { return e && e.Ctx && e.Ctx[k] !== undefined && e.Ctx[k] !== null ? e.Ctx[k] : null; },
    liveStartOnDemand() {
      const c = this.liveStartOne('checks');
      return c ? !!this.liveStartCtx(c, 'onDemand') : !!this.live.onDemand;
    },
    // The full read's steps, in the order Update-SbaLabInventory and
    // Update-SbaVmInventory run them.
    liveInvSteps: [
      { k: 'veeam',   t: 'Connect to Veeam',              w: 'Loads the Veeam PowerShell module and connects to the backup server. The first time in a new process this can take a minute.' },
      { k: 'labs',    t: 'Read the Virtual Labs',          w: 'Each lab with its host, datastore, networks and what it can hold.' },
      { k: 'vbr',     t: 'List the protected machines',    w: 'Every machine a backup job protects, with its restore points.' },
      { k: 'vcenter', t: 'Read vCenter',                   w: 'Machines, hosts, folders and tags, to match each machine to a host and a lab.' },
      { k: 'rp',      t: 'Check the restore points',       w: 'Which machines can be booted from their newest restore point.' },
      { k: 'persist', t: 'Save the machines',              w: 'Writes the inventory; machines no longer seen are marked as gone.' },
      { k: 'jobs',    t: 'Match machines to backup jobs',  w: 'Which job protects each machine.' },
      { k: 'stale',   t: 'Look for leftover machines',     w: 'Machines a backup still holds after they left their job.' }
    ],
    liveStartView() {
      const L = this.live, now = this.tick || Date.now();
      const at = e => e ? Date.parse(e.At) : null;
      const dur = ms => ms === null || ms === undefined ? '' : ms < 950 ? '<1 s' : this.fmtElapsed(ms / 1000);
      const od = this.liveStartOnDemand();
      const runner = this.liveStartOne('runner'), checks = this.liveStartOne('checks'), path = this.liveStartOne('path');
      const quick = this.liveStartOne('quick'), odrp = this.liveStartOne('odrp'), inv = this.liveStartOne('inv'), invfail = this.liveStartOne('invfail');
      const draw = this.liveStartOne('draw'), place = this.liveStartOne('place');
      const skip = this.liveStartOne('skip-mw') || this.liveStartOne('skip-ran') || this.liveStartOne('skip-live');
      const t0 = L.spawnedUtc ? Date.parse(L.spawnedUtc) : (runner ? at(runner) : null);
      const pathKind = od ? 'od' : path ? this.liveStartCtx(path, 'path') : (quick ? 'quick' : (this.liveStartEv('step').length || inv ? 'full' : ''));

      // The inventory stage, in the way the runner chose.
      let inventory;
      if (od) {
        inventory = { k: 'inv', title: 'Read the machines you picked', ev: odrp || (invfail || inv ? (inv || invfail) : null),
          what: 'Reads the newest restore point of each machine you picked, so the one booted is the latest backup. The rest of the inventory is not read again.',
          detail: odrp ? 'Newest restore points read' : '' };
      } else if (pathKind === 'quick') {
        const n = this.liveStartCtx(path, 'machines'), age = this.liveStartCtx(path, 'inventoryAgeMinutes');
        inventory = { k: 'inv', title: 'Read the newest restore points', ev: quick || invfail,
          what: 'The background refresh read the machines and labs ' + (age !== null ? Math.max(1, Math.round(age)) + ' min ago' : 'a short while ago') + ', within the refresh interval, so they are not read again. Only each machine\'s newest restore point is, so last night\'s backup is the one verified.',
          detail: quick ? (quick.Detail || '') : (n !== null ? this.plural(n, 'machine') : '') };
      } else if (pathKind === 'full') {
        const why = this.liveStartCtx(path, 'reason');
        const steps = this.liveStartEv('step');
        const subs = this.liveInvSteps.map(d => {
          const e = steps.filter(x => x.Step === d.k && x.State !== 'running').pop();
          return { k: d.k, title: d.t, what: d.w, ev: e, detail: e ? e.Detail : '', ms: e ? this.liveStartCtx(e, 'durationMs') : null, warn: !!(e && e.State === 'warn') };
        });
        inventory = { k: 'inv', title: 'Read the whole inventory', ev: inv || invfail, subs,
          what: 'The inventory is read again from Veeam and vCenter' + (why ? ' (' + why + ')' : '') + ': labs first, then the machines. It takes a minute or more.',
          detail: inv ? 'Read again' : (why ? 'Read again: ' + why : '') };
      } else {
        inventory = { k: 'inv', title: 'Bring the inventory up to date', ev: null,
          what: 'Only the newest restore points when the background refresh is recent; otherwise the whole inventory is read again.', detail: '' };
      }
      if (invfail) { inventory.warn = true; inventory.detail = 'Could not be read; the run went on with the inventory as last read'; }

      const stages = [
        { k: 'checks', title: 'Start and check', ev: checks,
          what: od ? 'Starts the runner. A Verify now is not held back by a maintenance window or by a run already done today.'
                   : 'Starts the runner, then checks that today is not in a maintenance window, that no other run is going, and that today\'s run has not finished already (Run now can run it again).',
          detail: checks ? (od ? 'Verify now' : 'Clear to run') : '' },
        inventory
      ];
      if (!od) {
        const sel = this.liveStartCtx(draw, 'selected'), pool = this.liveStartCtx(draw, 'poolBefore'), again = this.liveStartCtx(draw, 'verifiedAgain') || 0;
        const names = String(this.liveStartCtx(draw, 'vms') || '').split(',').filter(Boolean);
        stages.push({ k: 'draw', title: 'Pick the machines', ev: draw,
          what: 'Takes up to the per-run quota from the machines still due, the earliest due date first. With "Verify them again", room left over goes to machines verified longest ago.',
          detail: draw ? (sel === 0 ? 'Nothing is due: no machine picked'
                          : this.plural(sel, 'machine') + (pool !== null ? ' of ' + pool + ' due' : '') + (again ? ', ' + again + ' verified again' : '') + (this.liveStartCtx(draw, 'rolledToNewRound') ? ' · a new round began' : '')) : '',
          names });
      }
      const placed = this.liveStartCtx(place, 'placed'), unplaced = this.liveStartCtx(place, 'unplaced') || 0;
      const labs = String(this.liveStartCtx(place, 'labs') || '').split(',').map(x => x.split('=')).filter(x => x.length === 2 && Number(x[1]) > 0).map(x => x[0] + (Number(x[1]) > 1 ? ' ×' + x[1] : ''));
      stages.push({ k: 'place', title: 'Choose a lab for each machine', ev: place,
        what: 'For each machine, a Virtual Lab on a host with room for it, by the rules in Settings > Virtual labs. Nothing is booted before this is done.',
        detail: place ? (this.plural(placed || 0, 'machine') + ' placed' + (labs.length ? ' in ' + labs.join(', ') : '') + (unplaced ? ' · ' + unplaced + ' could not be placed' : '')) : '',
        warn: !!(place && unplaced) });

      // States: done when its line came, the first one without it is active
      // (unless the runner has stopped or said it will not run), the rest wait.
      const stopped = !!skip || !L.alive;
      let prev = t0, active = false;
      for (const st of stages) {
        const t = at(st.ev);
        if (st.ev) { st.state = st.warn ? 'warn' : 'done'; st.time = dur(t && prev ? Math.max(0, t - prev) : null); prev = t || prev; }
        else if (!active && !stopped) { st.state = 'active'; active = true; st.time = dur(prev ? Math.max(0, now - prev) : null); }
        else { st.state = 'pending'; st.time = ''; }
        st.open = !!L.stageOpen[st.k];
        if (st.subs) {
          let subActive = false;
          for (const x of st.subs) {
            if (x.ev) { x.state = x.warn ? 'warn' : 'done'; x.time = dur(x.ms); }
            else if (st.state === 'active' && !subActive) { x.state = 'active'; subActive = true; x.time = ''; }
            else { x.state = st.state === 'done' || st.state === 'warn' ? 'done' : 'pending'; x.time = ''; }
          }
        }
      }
      stages.forEach((st, i) => { st.n = i + 1; });

      // Why it ended before opening a run.
      let end = null;
      if (skip) {
        const c = skip.Ctx || {};
        end = skip.Kind === 'skip-mw' ? { title: 'Not run: a maintenance window', text: 'Today is in a maintenance window' + (c.from ? ' (' + this.fmtDay(c.from) + (c.to && c.to !== c.from ? ' – ' + this.fmtDay(c.to) : '') + ')' : '') + (c.reason ? ': ' + c.reason : '') + '. Nothing was read or booted.' }
            : skip.Kind === 'skip-ran' ? { title: 'Not run: today\'s run has finished', text: 'Run now asks before running again on the same day.' }
            : { title: 'Not run: another run is going', text: 'Two runs at once would drive the same labs, so this one stopped. Watch the one that is going.' };
      } else if (!L.alive && ((L.startSteps || []).length || (t0 && now - t0 > 20000))) {
        end = { title: 'The runner stopped before opening the run', text: 'It wrote no reason to the log. Its own output is below.', bad: true };
      }
      const doneN = stages.filter(x => x.state === 'done' || x.state === 'warn').length;
      const sub = inventory.subs && inventory.state === 'active' ? inventory.subs.filter(x => x.state === 'done' || x.state === 'warn').length / inventory.subs.length : (active ? 0.4 : 0);
      return { stages, end, pct: end ? 100 : Math.round(Math.min(1, (doneN + sub) / stages.length) * 100), od };
    },
    liveStartStages() { return this.liveStartView().stages; },
    liveStartPct() { return this.liveStartView().pct; },
    liveStageToggle(k) { this.live.stageOpen = Object.assign({}, this.live.stageOpen, { [k]: !this.live.stageOpen[k] }); },
    runPhaseText() {
      const hasRow = (this.live.run && this.live.run.status === 'running') || (this.summary && this.summary.activeRunId);
      return hasRow ? 'Running…' : 'Starting…';
    },

    watchRun() {
      this.live.open = true;
      this.live.mini = false;
      this.watchRunQuietly();
    },

    // Same polling, without forcing the dock open at full size -- used when the
    // run was not started from this browser.
    watchRunQuietly() {
      this.pollRun();
      if (this._liveTimer) clearInterval(this._liveTimer);
      // 4 s: the orchestrator polls Veeam every 20 s, so anything faster only
      // re-reads rows that cannot have changed.
      this._liveTimer = setInterval(() => this.pollRun(), 4000);
    },

    async pollRun() {
      let d;
      try { d = await this.api('/api/run/active', { quiet: true }); } catch (_) { return; }
      const prevRun = this.live.run && this.live.run.id;
      this.live.run     = d.run || null;
      this.live.vms     = d.vms || [];
      this.live.spawn   = d.spawn || null;
      this.live.alive   = !!d.processAlive;
      this.live.logTail = d.logTail || '';
      this.live.startSteps = d.startSteps || [];
      this.live.spawnedUtc = d.spawnedUtc || null;
      // The server sends the timelines of the machines in the lab now (and
      // of the last one finished); timelines opened by hand are kept.
      const fresh = {};
      for (const k of Object.keys(d.steps || {})) fresh[k] = this.tlList(d.steps[k]);
      const keep = (prevRun && this.live.run && prevRun === this.live.run.id) ? (this.live.steps || {}) : {};
      this.live.steps = Object.assign({}, keep, fresh);
      if (!keep || prevRun !== (this.live.run && this.live.run.id)) this.liveOpen = {};

      // Stop polling once nothing can change again: no live process and no
      // run still marked running.
      if (!this.live.alive && (!this.live.run || this.live.run.status !== 'running')) {
        if (this._liveTimer) { clearInterval(this._liveTimer); this._liveTimer = null; }
        await this.loadSummary();
        // The run that just ended took its machines out of the pool, so the
        // next-run panel is now describing a draw that can no longer happen.
        // Without this it went on naming the machines the run had just
        // verified, until somebody reloaded the page.
        await this.loadNextRun(true);
        if (this.page === 'history') await this.loadRuns();
      }
    },

    // Asking the run to stop. The runner owns the Veeam session, so the
    // console never touches it: this writes the request and the runner winds
    // itself down on its next poll, which is also why the button then says
    // "Stopping" rather than pretending it is already over.
    async stopRun() {
      const r = this.live.run;
      if (!r || !r.id) return;
      const done = this.liveDone();
      if (!await this.ask({ title: 'Stop this run?', danger: true, confirmText: 'Stop the run',
            body: 'The machines in the lab now are powered off and unpublished, and anything not yet ' +
                  'started is left for the next run — none of it is recorded as a failure.\n\n' +
                  done + ' of ' + this.plural(r.selected, 'machine') + (done === 1 ? ' has' : ' have') + ' reported so far.' })) return;
      try {
        const res = await fetch('/api/runs/' + r.id + '/stop', {
          method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}'
        });
        const j = await res.json().catch(() => ({}));
        if (!res.ok) { this.notify(j.error || 'The run could not be stopped.', 'warn'); return; }
        this.notify(j.Message || 'Stopping the run.');
        await this.pollRun();
      } catch (e) {
        this.notify('The run could not be stopped: ' + e.message, 'crit');
      }
    },

    // True from the moment the request lands until the run closes, so the
    // dock can stop offering a button that has already been pressed.
    liveStopping() {
      return !!(this.live.run && this.live.run.stop_requested_utc) &&
             this.liveState() === 'running';
    },

    closeRunDock() {
      this.live.open = false;
      if (this._liveTimer) { clearInterval(this._liveTimer); this._liveTimer = null; }
    },


    // What the dock is showing. Deleted by accident when the dry run came
    // out on 2026-09-11, which left four callers -- the dock's Close button,
    // the Full detail link, liveTitle and livePipClass -- throwing
    // ReferenceError on every Alpine re-evaluation. Restored 2026-09-12.
    liveState() {
      const r = this.live.run;
      if (this.live.alive || (r && r.status === 'running')) return 'running';
      if (!r) return '';
      if (r.status === 'aborted') return 'aborted';
      if ((r.failed || 0) > 0) return 'failed';
      if ((r.warned || 0) > 0) return 'warned';
      return 'done';
    },

    liveTitle() {
      switch (this.liveState()) {
        case 'running':     return this.liveStopping() ? 'Stopping the run'
                                 : (this.live.run ? 'Verifying machines' : 'Starting the run');
        case 'aborted':     return 'Run stopped before it finished';
        case 'failed':      return 'Run finished with failures';
        case 'warned':      return 'Run finished with warnings';
        case 'done':        return 'Run finished';
        default:            return 'No run in progress';
      }
    },

    // No run id here, or anywhere else an operator is simply being told what
    // is happening: the number identifies a database row, not anything they
    // chose, named, or can act on. It stays where it is a handle -- behind
    // 'Full detail', the CSV endpoint, the digest footer support reads.
    liveSub() {
      const r = this.live.run;
      if (r && this.liveStopping()) {
        return 'Waiting for the machines in the lab to power off and unpublish';
      }
      if (!r) {
        // The first minute of a run refreshes inventory, so there is no row to
        // read yet. Saying so beats an empty panel.
        return this.live.alive ? (this.live.onDemand ? 'Reading the machines you picked'
                                                     : 'Refreshing inventory before drawing this run’s machines')
                               : 'Nothing running';
      }
      const done = this.liveDone();
      const left = this.liveLeftText();
      return done + ' of ' + this.plural(r.selected, 'machine') + ' reported' + (left ? ' · ' + left : '');
    },

    // What is left, from how long each machine's turn usually takes: a lab
    // verifies one at a time, so a lab's is its machines' together; the run's
    // is its longest lab's. Null when nothing is known.
    liveLeftSec(labId) {
      if (!this.live.run || this.live.run.status !== 'running') return null;
      const now = this.tick || Date.now(), labs = {};
      for (const v of this.live.vms) {
        if (this.liveIsDone(v) || (labId && v.lab_id !== labId)) continue;
        if (!v.est_sec) return null;
        let left = v.est_sec;
        if (this.liveIsCurrent(v)) {
          const st = this.liveSteps(v), t = st.length ? new Date(st[0].StartUtc).getTime() : new Date(v.started_utc || '').getTime();
          if (!isNaN(t)) left = Math.max(30, v.est_sec - (now - t) / 1000);
        }
        labs[v.lab_id] = (labs[v.lab_id] || 0) + left;
      }
      const all = Object.values(labs);
      return all.length ? Math.max(...all) : null;
    },
    minText(min) { min = Math.max(1, Math.ceil(min)); return min < 60 ? min + ' min' : Math.floor(min / 60) + ' h ' + String(min % 60).padStart(2, '0') + ' min'; },
    liveLeftText() {
      if (this.liveState() !== 'running' || this.liveStopping()) return '';
      const s = this.liveLeftSec();
      return s === null ? '' : 'about ' + this.minText(s / 60) + ' to go';
    },
    // Where an estimate comes from, in words (24/11/2026).
    estBasis(list) {
      const l = list || [], n = l.length, h = l.filter(a => a.EstimatedFrom === 'history').length, g = l.filter(a => a.EstimatedFrom === 'average').length;
      if (!n) return '';
      if (h === n) return n === 1 ? 'From its last verifications' : 'From the last verifications of each machine';
      if (!h && !g) return 'A planning value: nothing has been verified yet';
      if (!h) return (n === 1 ? 'Not verified before' : 'None verified before') + ': the average of all machines';
      return h + ' of ' + n + ' from their own last verifications, the rest from the average of all machines';
    },
    // The minimised pill: a short title, n / total, a bar and the time so far.
    liveMiniTitle() {
      switch (this.liveState()) {
        case 'running': return this.liveStopping() ? 'Stopping' : (this.live.run ? 'Verifying' : 'Starting');
        case 'aborted': return 'Stopped';
        case 'failed':  return 'Finished, failures';
        case 'warned':  return 'Finished, warnings';
        case 'done':    return 'Finished';
        default:        return 'Run';
      }
    },
    liveCountText() {
      const r = this.live.run;
      return r && r.selected ? this.liveDone() + ' / ' + r.selected : '';
    },
    liveProgressPct() {
      const r = this.live.run;
      if (!r || !r.selected) return 0;
      return Math.min(100, Math.round(this.liveDone() / r.selected * 100));
    },
    liveElapsedText() {
      const r = this.live.run;
      if (!r || !r.started_utc) return '';
      const end = r.ended_utc && r.status !== 'running' ? new Date(r.ended_utc).getTime() : (this.tick || Date.now());
      return this.fmtElapsed((end - new Date(r.started_utc).getTime()) / 1000);
    },
    // A machine is done once it has a verdict. Veeam reports NotRunning while
    // a machine waits for its turn in the session, which is not one: counted
    // as done, a run with two machines still to boot read "6 of 6 reported".
    liveIsDone(v) {
      if (!v) return false;
      if (v.state === 'Skipped') return true;
      return !!v.result && v.result !== 'NotRunning';
    },
    liveDone() {
      return this.live.vms.filter(v => this.liveIsDone(v)).length;
    },
    // The dock's counters. The run row is only totalled when the run ends, so
    // while it runs they are counted from the machines already done.
    liveKpi(k) {
      const r = this.live.run || {};
      if (r.status !== 'running') return r[k] || 0;
      const vs = this.live.vms.filter(v => this.liveIsDone(v));
      if (k === 'passed')  return vs.filter(v => v.result === 'Success').length;
      if (k === 'warned')  return vs.filter(v => v.result === 'Warning').length;
      if (k === 'failed')  return vs.filter(v => v.result === 'Failed').length;
      if (k === 'skipped') return vs.filter(v => v.state === 'Skipped' || v.result === 'Skipped' || v.result === 'NotVerified').length;
      return r[k] || 0;
    },

    livePipClass() {
      const st = this.liveState();
      if (st === 'running') return 'live';
      if (st === 'aborted')  return 'crit';
      if (st === 'failed')   return 'crit';
      if (st === 'warned')   return 'warn';
      if (st === 'done')     return 'ok';
      return '';
    },


    // Squares, not words: four tests per VM would need four labels per row.
    testSquares(v) {
      return [
        { k: 'H', v: v.heartbeat },
        { k: 'P', v: v.ping },
        { k: 'A', v: v.test_script },
        { k: 'V', v: v.validation }
      ].map(t => ({
        k: t.k,
        title: ({ H: 'Heartbeat', P: 'Ping', A: 'Application test', V: 'Disk integrity' })[t.k] +
               ': ' + (t.v === 'Disabled' ? 'not used' : (t.v || 'not reported yet')),
        cls: t.v === 'Success' ? 'ok'
           : t.v === 'Warning' ? 'warn'
           : (t.v === 'Failed' || t.v === 'NotRunning') ? 'crit' : '',
        // Disabled is a test this machine does not use, not one still to come.
        off: t.v === 'Disabled'
      }));
    },

    vmStateLabel(v) {
      if (v.result && (v.result !== 'NotRunning' || v.state === 'Stopped' || v.state === 'Skipped')) return this.resultWord(v);
      if (v.state === 'Starting') return 'starting';
      if (v.state === 'Started') return 'booting';
      if (v.state === 'Pending') return 'queued';
      return v.state ? String(v.state).toLowerCase() : 'planned';
    },

    // The night strip: the cycle's machines as one bar, cut into what is
    // verified, what each run still ahead takes, and what no run reaches.
    // The bar is machines, not days, so the hatched end IS the shortfall.
    nightStrip() {
      const r = this.quotaPreview || this.rotation;
      if (!r) return null;
      const U = r.Universe || 0, V = Math.min(U, r.Verified || 0), q = Math.max(1, r.EvaluatedQuota || 1);
      // What a run really verifies -- the labs' limits and the window cut a
      // large quota down -- is what each piece of the strip holds.
      const eff = (r.EffectivePerRun === undefined || r.EffectivePerRun === null) ? q : Math.max(0, r.EffectivePerRun);
      const at = eff < q ? 'A run verifies about ' + eff + ' of the ' + q + ' set, so ' : 'At ' + q + ' a run, ';
      const room = r.WindowPerRun || 0;
      const dm = s => s.slice(8, 10) + '/' + s.slice(5, 7);
      const today = new Date(); const todayKey = today.getFullYear() + '-' + String(today.getMonth() + 1).padStart(2, '0') + '-' + String(today.getDate()).padStart(2, '0');
      const nights = (r.Nights || []);
      const open = nights.filter(n => !n.Blocked);
      const blocked = nights.filter(n => n.Blocked);
      // A long cycle is grouped by week, so each piece stays readable.
      const groups = [];
      const per = open.length > 10 ? 7 : 1;
      for (let i = 0; i < open.length; i += per) groups.push(open.slice(i, i + per));
      // What the plan still has to reach is the pool; machines that wait out
      // the round (Unreached) are shown apart, not as verified and not as planned.
      // Set aside (a dependency kept failing) and, apart from them, the tests of
      // More often machines in parts that ended without one (22/11/2026).
      const T = r.Tests || null, M = T ? Math.max(0, T.Missed || 0) : 0;
      const X = T ? Math.max(0, T.SetAside || 0) : Math.max(0, r.Unreached || 0);
      // Counted in tests once a machine is verified More often: one in each part.
      const unit = T && T.Often > 0 ? 'test' : 'machine';
      let left = typeof r.PoolRemaining === 'number' ? r.PoolRemaining : U - V, last = null;
      // The More often machines' tests of a later part wait for that part.
      const waits = (r.Tests && r.Tests.Often) ? (r.PartStarts || []).slice(r.Half || 1).map(d => ({ d, n: r.Tests.Often })) : [];
      let ahead = Math.min(left, waits.reduce((x, w) => x + w.n, 0));
      left -= ahead;
      const segs = [];
      if (V > 0) segs.push({ kind: 'done', n: V, label: 'tested', sub: V + ' so far' });
      for (const g of groups) {
        while (waits.length && ahead && g[g.length - 1].Date >= waits[0].d) { const w = waits.shift(), x = Math.min(ahead, w.n); left += x; ahead -= x; }
        if (left <= 0 || eff < 1) { if (ahead) continue; break; }
        const take = Math.min(left, eff * g.length);
        // The night the last of these machines is reached, not the end of
        // the week: 11 machines at 6 a run need two nights of 31/10-06/11,
        // and "verified by 06/11" was five days late.
        const used = g.slice(0, Math.ceil(take / eff));
        left -= take; last = used[used.length - 1].Date;
        const label = used.length === 1 ? (used[0].Date === todayKey ? 'today' : dm(used[0].Date)) : dm(used[0].Date) + '–' + dm(last);
        segs.push({ kind: 'night', n: take, label, sub: '+' + take });
      }
      left += ahead;
      if (left > 0) segs.push({ kind: 'left', n: left, label: left + ' not reached', sub: 'this cycle' });
      if (X > 0) segs.push({ kind: 'skip', n: X, label: X + ' set aside', sub: 'could not be tested' });
      if (M > 0) segs.push({ kind: 'skip', miss: true, n: M, label: M + ' missed', sub: 'earlier part' });
      for (const s of segs) {
        s.wide = U > 0 && s.n / U >= (s.kind === 'night' ? 0.05 : 0.09);
        s.title = s.kind === 'done' ? V + ' tested so far this cycle'
          : s.kind === 'left' ? this.plural(left, unit) + ' no run reaches before the cycle ends'
          : s.miss ? this.plural(M, 'test') + ' of More often machines no run made before their part of the cycle ended'
          : s.kind === 'skip' ? X + ' machines could not be tested this cycle (a machine started with them kept failing), so they wait for the next cycle'
          : s.label + ': ' + this.plural(s.n, unit);
      }
      const end = r.CycleEnd ? dm(r.CycleEnd) : '';
      let text = r.Verdict, tone = (r.ShortOfCoverage ? 'warn' : '');
      if (U > 0 && (r.DaysRemaining || 0) > 0 && eff > 0) {
        if (V >= U) { text = 'Every machine is tested this cycle.'; tone = 'ok'; }
        else if (left <= 0 && X + M > 0) { text = V + ' of ' + U + ' are tested; ' + (X ? X + ' could not be tested and wait for the next cycle' : '') + (X && M ? ', ' : '') + (M ? M + ' ' + (M === 1 ? 'test of an earlier part was' : 'tests of earlier parts were') + ' missed' : '') + '.'; tone = 'warn'; }
        else if (left > 0) {
          text = at + (U - left - X - M) + ' of ' + U + ' are tested by ' + end + '; ' + (left === 1 ? '1 is' : left + ' are') + ' not reached this cycle. ' +
                 (r.RecommendedQuota <= room
                   ? r.RecommendedQuota + ' a run reaches every machine.'
                   : 'Every machine needs ' + r.RecommendedQuota + ' a run, more than the labs verify in ' + (r.RunWindowMinutes || 240) + ' minutes (' + room + '): allow the run more time, raise the labs\' limits or add a lab.');
          tone = 'warn';
        } else {
          const spare = nights.filter(n => !n.Blocked && n.Date > last).length;
          text = at + 'every machine is verified by ' + dm(last) +
                 (spare > 0 ? ', ' + this.plural(spare, 'day') + ' before the cycle ends on ' + end + '.' : ', the cycle\'s last run.');
          tone = 'ok';
        }
      }
      const blockedText = !blocked.length ? ''
        : blocked.length <= 5 ? 'No run on ' + blocked.map(n => dm(n.Date)).join(', ') + ': maintenance window.'
        : 'No run on ' + blocked.length + ' days between ' + dm(blocked[0].Date) + ' and ' + dm(blocked[blocked.length - 1].Date) + ': maintenance windows.';
      // The ceiling today, said always: it moves with the labs, their limits
      // and the window, so the quota itself is never capped by it.
      // In one sentence: how many a run can verify at most, and why. Either
      // the window (labs verify one machine at a time) or the labs' own
      // per-run limits, whichever is lower.
      let ceilText = '';
      if (r.WindowPerRun !== undefined && r.WindowPerRun !== null) {
        const win = r.RunWindowMinutes || 240, per = Math.max(1, Number(this.settings['placement.minutesPerMachine']) || 20);
        const slots = Math.floor(win / per), labs = this.placeLabs().filter(l => l.IsEnabled !== false).length;
        const limited = r.PlaceablePerRun !== undefined && r.PlaceablePerRun !== null && r.PlaceablePerRun < room;
        const most = limited ? r.PlaceablePerRun : room;
        const why = limited ? "the labs' own per-run limits"
          : (labs > 0 && labs * slots === room ? this.plural(labs, 'lab') + ' × ' + slots + ' in ' + win + ' minutes'
                                               : win + ' minutes, about ' + per + ' per machine, one at a time per lab');
        ceilText = 'A run can verify at most ' + this.plural(most, 'machine') + ' (' + why + ').';
      }
      // The two ends of the cycle under the bar, in full: the bar is machines,
      // so without them nothing on it said when the cycle begins or ends.
      const startFull = r.CycleStart ? this.fmtDay(r.CycleStart) : '', endFull = r.CycleEnd ? this.fmtDay(r.CycleEnd) : '';
      // Runs still ahead, the same count the plan and the calendar use (a day
      // with no run left today, or a maintenance day, is not one).
      const daysLeft = Math.max(0, r.DaysRemaining || 0);
      const endSub = r.CycleEnd ? (daysLeft <= 0 ? 'no days left' : daysLeft === 1 ? '1 day left' : daysLeft + ' days left') : '';
      return { U, V, unit, end, segs, text, tone, blockedText, ceilText, startFull, endFull, endSub };
    },

    // Why the quota is "recommended", for the badge's tooltip (17/11/2026): the
    // machines still to verify over the runs still ahead, rounded up.
    quotaWhy() {
      const r = this.quotaPreview || this.rotation;
      if (!r) return '';
      const rec = r.RecommendedQuota, left = r.DaysRemaining || 0, pool = r.PoolRemaining || 0, end = r.CycleEnd ? this.fmtDay(r.CycleEnd) : '';
      const blocked = r.BlockedDays || 0, NL = String.fromCharCode(10);
      // Tests once a machine is verified More often (22/11/2026), and the
      // deadline that decides (Binding): a part of the cycle can be tighter.
      const T = r.Tests, unit = T && T.Often > 0 ? 'test' : 'machine', B = r.Binding;
      if (left > 0 && B && (B.Kind === 'thisPart' || B.Kind === 'laterPart')) {
        return 'Why ' + rec + ' a run' + NL + this.plural(B.Tests, B.Kind === 'thisPart' ? 'test' : 'More often test') +
          (B.Kind === 'thisPart' ? ' due by ' + this.fmtDay(B.By) + ', the end of part ' + B.Part + ' of ' + B.Parts + ', '
                                 : ' due in part ' + B.Part + ' of ' + B.Parts + ', ' + this.fmtDay(B.From) + ' – ' + this.fmtDay(B.By) + ', ') +
          'with ' + this.plural(B.Runs, 'run') + ' for them. ' + B.Tests + ' ÷ ' + B.Runs + ', rounded up, is ' + rec + ' a run: that part is tighter than the cycle.';
      }
      if (left > 0) {
        return 'Why ' + rec + ' a run' + NL + this.plural(pool, unit) + ' still to verify, ' + this.plural(left, 'run') + ' left until ' + end +
          (blocked ? ' (' + this.plural(blocked, 'maintenance day') + (blocked === 1 ? ' has' : ' have') + ' no run)' : '') + '. ' +
          pool + ' ÷ ' + left + ', rounded up, is ' + rec + ' a run: every machine is reached before the cycle ends.';
      }
      const next = r.NextCycleStart ? this.fmtDay(r.NextCycleStart) : 'soon';
      const nextN = B && B.Kind === 'nextCycle' ? B.Tests : (r.Universe || 0);
      return 'Why ' + rec + ' a run' + NL + 'This cycle has no run left. The next one starts ' + next + ' with ' +
        (unit === 'machine' ? 'all ' + this.plural(nextN, 'machine') + ' due again' : this.plural(nextN, 'test') + ' due') +
        '; ' + rec + ' a run reaches every one of them within it.';
    },

    // Start over (17/11/2026): every machine is due again. Past results stay.
    // With a rolling window (19/11/2026) a new window of the full length opens
    // on the day of the next run; a calendar month keeps its dates. Either way
    // the confirmation says the dates, the runs in them and what a run then
    // needs to take, before it is done.
    startOver() {
      if (!this.canEdit) return;
      if (this.runIsLive()) { this.notify('A run is in progress. Start over when it has finished.'); return; }
      const r = this.rotation || {}, U = r.Universe || 0, V = Math.min(U, r.Verified || 0), p = r.StartOverPlan;
      // In tests once machines are verified More often (22/11/2026).
      const T = r.Tests, mixed = !!(T && T.Often > 0), unit = mixed ? 'test' : 'machine';
      let when = '';
      if (p) {
        const span = this.fmtDay(p.Start) + ' – ' + this.fmtDay(p.End);
        const need = p.Runs > 0
          ? this.plural(p.Runs, 'run') + ' for ' + this.plural(p.Universe || U, unit) + ': about ' + p.NeededPerRun + ' a run' +
            (p.NeededPerRun > (r.CurrentQuota || 0) ? ', more than the quota of ' + (r.CurrentQuota || 0) : '') + '.'
          : 'No run is left in it.';
        when = p.Kind === 'window'
          ? ' A new ' + (Math.round((new Date(p.End) - new Date(p.Start)) / 864e5) + 1) + '-day cycle starts: ' + span + ', ' + need
          : ' The cycle keeps its dates (' + span + '): ' + need;
      }
      const ot = (r.NextOftenTimes && r.OftenTimes && r.NextOftenTimes !== r.OftenTimes && T && T.Often > 0)
        ? ' More often machines are then verified ' + r.NextOftenTimes + '× a cycle (' + r.OftenTimes + '× now).' : '';
      when += ot;
      this.askConfirm('Start the cycle over?',
        (mixed ? 'Every machine due this cycle is due again: ' + this.plural(U, 'test') + (V ? ', including the ' + V + ' already made' : '') + '.'
               : 'All ' + this.plural(U, 'machine') + ' are due again' + (V ? ', including the ' + V + ' already tested this cycle' : '') + '.') + when + ' ' +
        'Results so far are kept. Coverage restarts at 0%, so the dashboard and any coverage warning read low until the runs catch up.',
        'Start over', true, async () => {
          await this.api('/api/rotation/round', { method: 'POST' });
          this.quotaPreview = null;
          await this.refreshPlanning();
          this.notify('Cycle started over: every machine is due again.');
        });
    },

    // Takes the last Start over back, while no run has drawn from its round.
    async undoStartOver() {
      if (!this.canEdit || this.runIsLive()) return;
      try {
        await this.api('/api/rotation/round/undo', { method: 'POST' });
        this.quotaPreview = null;
        await this.refreshPlanning();
        this.notify('Start over taken back: the cycle is as it was.');
      } catch (e) {
        await this.refreshPlanning();
        this.notify((e && e.message) || 'Could not take it back.');
      }
    },
    startOverUndoText() {
      const u = this.rotation && this.rotation.StartOverUndo;
      if (!u || !u.At) return '';
      const d = new Date(u.At);
      const same = d.toDateString() === new Date().toDateString();
      return 'Started over ' + (same ? 'today at ' + this.fmtTime(d) : this.fmtDay(d)) + '. No run has used it yet.';
    },

    // ---- the plan as a calendar (17/11/2026) -------------------------------
    // Settings > Schedule & rotation > "Open calendar": for each day of the
    // cycle still ahead, how many machines the quota will take, from the same
    // numbers the night strip uses; days already run show what was verified.
    planCal: { open: false, month: '', runs: [] },
    async openPlanCal() {
      const n = new Date();
      this.planCal = { open: true, month: n.getFullYear() + '-' + String(n.getMonth() + 1).padStart(2, '0'), runs: [] };
      if (!this.quotaPreview && this.quotaDraft > 0) { try { await this.previewQuota(); } catch (_) {} }
      await this.planCalLoad();
    },
    async planCalLoad() {
      const m = this.planCal.month;
      let runs = [];
      try { runs = await this.api('/api/calendar?month=' + m, { quiet: true }) || []; } catch (_) {}
      if (this.planCal.month === m) this.planCal = Object.assign({}, this.planCal, { runs });
    },
    planCalShift(n) {
      const [y, m] = this.planCal.month.split('-').map(Number);
      const d = new Date(y, m - 1 + n, 1);
      this.planCal = Object.assign({}, this.planCal, { month: d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0'), runs: [] });
      this.planCalLoad();
    },
    planCalMonthLabel() {
      const [y, m] = this.planCal.month.split('-').map(Number);
      return new Date(y, m - 1, 1).toLocaleString('en-GB', { month: 'long', year: 'numeric' });
    },
    // Day -> what the plan does that day, in the order of the cycle's nights.
    planCalPlan() {
      const r = this.quotaPreview || this.rotation, out = {};
      if (!r) return out;
      const U = r.Universe || 0, q = Math.max(1, r.EvaluatedQuota || 1);
      const eff = (r.EffectivePerRun === undefined || r.EffectivePerRun === null) ? q : Math.max(0, r.EffectivePerRun);
      const again = this.settings['rotation.onPoolExhausted'] === 'newRound';
      // The tests of More often machines in a later part of the cycle
      // (22/11/2026) cannot be drawn before it begins, so they join the plan
      // on its first day.
      const waits = (r.Tests && r.Tests.Often) ? (r.PartStarts || []).slice(r.Half || 1).map(d => ({ d, n: r.Tests.Often })) : [];
      let ahead = Math.min(r.PoolRemaining || 0, waits.reduce((x, w) => x + w.n, 0));
      let left = Math.max(0, (r.PoolRemaining || 0) - ahead), round = r.Round || 1;
      for (const n of (r.Nights || [])) {
        while (waits.length && ahead && n.Date >= waits[0].d) { const w = waits.shift(), x = Math.min(ahead, w.n); left += x; ahead -= x; }
        if (n.Blocked) { out[n.Date] = { kind: 'off' }; continue; }
        if (eff < 1) { out[n.Date] = { kind: 'idle' }; continue; }
        let fresh = false;
        if (left <= 0 && again && U > 0) { round++; left = Math.max(0, U - ahead); fresh = true; }
        if (left <= 0) { out[n.Date] = { kind: 'idle' }; continue; }
        let take = Math.min(left, eff), extra = 0;
        left -= take;
        // The last night of a sweep fills the run with machines already
        // verified this round (Select-SbaRotationVms), when they are to be
        // verified again.
        if (left === 0 && take < eff && !fresh && again && U > take) { extra = Math.min(eff, U) - take; take += extra; }
        out[n.Date] = { kind: 'plan', n: take, round, fresh, sweepEnd: left === 0, again: extra, later: round > (r.Round || 1) };
      }
      return out;
    },
    planCalCells() {
      const [y, m] = this.planCal.month.split('-').map(Number);
      const lead = (new Date(y, m - 1, 1).getDay() + 6) % 7, days = new Date(y, m, 0).getDate();
      const now = new Date(), today = now.getFullYear() + '-' + String(now.getMonth() + 1).padStart(2, '0') + '-' + String(now.getDate()).padStart(2, '0');
      const plan = this.planCalPlan(), r = this.quotaPreview || this.rotation || {};
      const cells = [];
      for (let i = 0; i < lead; i++) cells.push({ key: 'e' + i, empty: true });
      for (let d = 1; d <= days; d++) {
        const iso = this.planCal.month + '-' + String(d).padStart(2, '0');
        const runs = this.planCal.runs.filter(x => x.run_date === iso);
        const t = this.calDay({ runs });
        const c = { key: iso, day: d, empty: false, today: iso === today, past: iso < today, plan: plan[iso] || null,
                    ran: runs.length > 0, did: this.calVerified(t), tone: this.calTone(t),
                    tip: runs.length ? this.calSplitTip(runs, iso === today ? 'today' : 'that day') : '',
                    cycleEnd: iso === r.CycleEnd, nextStart: iso === r.NextCycleStart,
                    // Where a part of the cycle begins, when machines are verified More often.
                    halfStart: false, partNo: 0 };
        const ps = (r.PartStarts || []), pi = ps.indexOf(iso);
        if (pi > 0 && r.Tests && r.Tests.Often > 0) {
          c.halfStart = true; c.partNo = pi + 1;
          const NL = String.fromCharCode(10), pe = pi < ps.length - 1 ? (() => { const d = this.toDate(ps[pi + 1]); d.setDate(d.getDate() - 1); return this.isoDate(d); })() : r.CycleEnd;
          c.tip = (c.tip ? c.tip + NL + NL : '') + 'Part ' + c.partNo + ' of ' + ps.length + ' of the cycle' + NL + 'From today ' + this.plural(r.Tests.Often, 'More often machine') +
                  (r.Tests.Often === 1 ? ' is' : ' are') + ' due again, by ' + this.fmtDay(pe) + '.';
        }
        // Today after its run: what it did, not what was planned.
        if (c.ran && c.plan && c.plan.kind === 'plan' && !c.today) c.plan = null;
        cells.push(c);
      }
      return cells;
    },
    // The month in one line: what the plan takes in it.
    planCalSum() {
      // The plan keeps going when the pool empties (the next round starts by
      // itself), so a month can hold more than the estate: the machines of the
      // round in progress, and apart from them those of the round after it.
      const cur = (this.quotaPreview || this.rotation || {}).Round || 1;
      let n = 0, days = 0, more = 0;
      for (const c of this.planCalCells()) {
        if (c.empty || !c.plan || c.plan.kind !== 'plan') continue;
        if (c.plan.round > cur) more += c.plan.n;
        else { n += c.plan.n - (c.plan.again || 0); more += c.plan.again || 0; }
        days++;
      }
      const w = k => k === 1 ? 'machine' : 'machines';
      if (!n && !more) return 'Nothing planned this month.';
      return (n ? n + ' ' + w(n) + ' planned' : '') + (n && more ? ', then ' : '') +
             (more ? more + ' ' + w(more) + ' verified again' : '') + ' on ' + days + ' ' + (days === 1 ? 'day' : 'days');
    },
    async previewQuota() {
      if (!this.quotaDraft || this.quotaDraft < 1) return;
      if (this.quotaDraft > 9999) this.quotaDraft = 9999;
      this.quotaPreview = await this.api('/api/rotation?quota=' + this.quotaDraft);
    },

    async saveQuota() {
      this.rotation = await this.api('/api/rotation/quota', {
        method: 'POST', body: JSON.stringify({ quota: this.quotaDraft })
      });
      this.quotaPreview = null;
      this.planQuota = this.quotaDraft;
      this.notify('Quota saved: ' + this.plural(this.quotaDraft, 'VM') + ' per run.');
      await this.refreshPlanning();
    },

    // A setting the server has just stored by another route: the page's copy
    // and its baseline both take it, so the next save does not resend it.
    settingsSynced(obj) {
      let base = {};
      try { base = JSON.parse(this._settingsBase || '{}'); } catch (_) {}
      for (const k of Object.keys(obj || {})) { this.settings[k] = obj[k]; base[k] = obj[k]; }
      this._settingsBase = JSON.stringify(base);
    },
    // Only what changed on this page since it was loaded is sent. It used to
    // send every setting it held, so a copy loaded an hour earlier wrote
    // back over anything changed since -- the report recipients saved from
    // the Reports page, another administrator's edit -- the next time any
    // checkbox was ticked.
    async saveSettings() {
      let base = {};
      try { base = JSON.parse(this._settingsBase || '{}'); } catch (_) {}
      const changed = {};
      for (const k of Object.keys(this.settings)) {
        if (JSON.stringify(this.settings[k]) !== JSON.stringify(base[k])) changed[k] = this.settings[k];
      }
      if (!Object.keys(changed).length) return;
      const fresh = await this.api('/api/settings', { method: 'PUT', body: JSON.stringify(changed) });
      if (fresh) { this.settings = fresh; this._settingsBase = JSON.stringify(fresh); }
      this.notify('Settings saved.');
      await this.refreshPlanning();
    },

    // The VBR endpoint is https://localhost:<port>, and only the port is the
    // operator's to choose -- see ConvertTo-SbaLocalVbrUrl in src\Sba.psm1 for
    // why the host cannot be. The URL stays the wire format in both directions
    // so nothing downstream had to learn a new shape; these two just read a
    // port out of it and put one back.
    vbrPort() {
      const m = /:(\d{1,5})(?:\/|$)/.exec(this.config.vbr?.baseUrl || '');
      return m ? m[1] : '9419';
    },


    async saveConfig() {
      await this.api('/api/config', {
        method: 'PUT',
        body: JSON.stringify({
          server: this.config.server, vbr: this.config.vbr,
          // _pw is the transient password box, never persisted: it goes to the
          // secret store through its own endpoint and must not reach config.json.
          // Left out until the configuration has been read: an empty list is
          // a real one (the last vCenter removed) and would clear it.
          vcenters: !(this.config.secrets && this.config.secrets.vcenters) ? undefined : (this.config.vcenters || []).map(v => ({
            host: v.host, username: v.username, skipCertCheck: v.skipCertCheck !== false
          })),
          run: this.config.run, logging: this.config.logging
        })
      });
      this.notify('Configuration saved.');
    },


    async saveSecret(name, value) {
      if (!value) { this.notify('Enter a value first.', 'crit'); return; }
      await this.api('/api/config/secret', { method: 'POST', body: JSON.stringify({ name: name, value: value }) });
      this.vbrPassword = ''; this.smtpPassword = '';
      await this.loadConfig();
      // A stored password is what unblocks the next step of the checklist, so
      // the panel has to be told: otherwise it keeps saying "no password
      // stored" until the page is reloaded.
      this.loadSetup(true);
      this.notify('Password stored (encrypted, machine scope).');
    },

    // One button per connection, because the operator's intent is one thing:
    // "here are the details, tell me they work". It used to be two -- Store
    // password, then Test connection -- which made them sequence it by hand
    // and left a password stored but unproven if they stopped after the first.
    // Typing a password and being told nothing is not a state worth offering.
    //
    // The wizard has always done it this way; this is the same action, reached
    // from the page an operator returns to later.
    async saveAndConnect(target, vc) {
      this.busy = true;
      try {
        if (target === 'vcenter') {
          if (!vc || !vc.host) { this.notify('Enter the host first.', 'crit'); return; }
          // Written before the secret, so the per-host secret name the server
          // will accept already exists.
          await this.api('/api/config', {
            method: 'PUT', quiet: true,
            body: JSON.stringify({
              vcenters: (this.config.vcenters || []).map(v => ({
                host: v.host, username: v.username, skipCertCheck: v.skipCertCheck !== false
              }))
            })
          });
          if (vc._pw) {
            await this.api('/api/config/secret', {
              method: 'POST', quiet: true,
              body: JSON.stringify({ name: 'vcenter.' + vc.host.trim().toLowerCase() + '.password', value: vc._pw })
            });
            vc._pw = '';
          }
        } else {
          await this.api('/api/config', {
            method: 'PUT', quiet: true, body: JSON.stringify({ vbr: this.config.vbr })
          });
          if (this.vbrPassword) {
            await this.api('/api/config/secret', {
              method: 'POST', quiet: true,
              body: JSON.stringify({ name: 'vbr.password', value: this.vbrPassword })
            });
            this.vbrPassword = '';
          }
        }

        const body = { target: target };
        if (target === 'vcenter') body.host = vc.host;
        const r = await this.api('/api/connections/test', {
          method: 'POST', quiet: true, body: JSON.stringify(body)
        });

        if (target === 'vcenter') {
          this.vcResults = Object.assign({}, this.vcResults, { [(vc.host || '').toLowerCase()]: r });
        } else {
          this.connResult = Object.assign({}, this.connResult, { vbr: r });
        }

        // The stored password is what unblocks the next step of the checklist,
        // so the panel is told rather than left to go stale until a reload.
        await this.loadConfig();
        this.loadSetup(true);

        const ok = !!(r && r.Reachable);
        let msg;
        if (ok && target === 'vcenter') msg = 'Connected to ' + (r.Host || vc.host) + ', ' + r.VmCount + ' VMs.';
        else if (ok)                    msg = 'Connected to ' + r.Name + ' build ' + r.BuildVersion + '.';
        else                            msg = 'Could not connect: ' + ((r && r.Error) || 'no answer.');
        this.notify(msg, ok ? 'ok' : 'crit');
      } catch (e) {
        this.notify(e.message || String(e), 'crit');
      } finally { this.busy = false; }
    },


    vcResult(host) { return (this.vcResults || {})[(host || '').toLowerCase()]; },

    // ---- Connections: status list -----------------------------------------
    cxTone(res, stored) {
      if (res && res.Reachable) return 'ok';
      if (res && !res.Reachable) return 'crit';
      if (!stored) return 'warn';
      return 'idle';
    },
    // The card's status word: what the square says, in one word or two.
    cxChipText(res, stored) {
      if (res && res.Reachable) return 'Connected';
      if (res && !res.Reachable) return 'Not reachable';
      if (!stored) return 'No password';
      return this.cxChecking ? 'Checking…' : 'Not tested';
    },
    cxCheckedText() {
      if (this.cxChecking) return 'Testing now…';
      return this._cxCheckedAt ? 'Tested ' + this.fmtAgo(new Date(this._cxCheckedAt).toISOString()) : 'Not tested yet';
    },
    // Every connection, quietly, when the page opens (at most every 5 min),
    // so each row says whether it answers without anybody pressing a button.
    async cxCheck(force) {
      if (this.cxChecking) return;
      if (!force && Date.now() - this._cxCheckedAt < 300000) return;
      this.cxChecking = true;
      try {
        if (this.config.secrets && this.config.secrets.vbr) {
          try {
            const r = await this.api('/api/connections/test', { method: 'POST', quiet: true, body: JSON.stringify({ target: 'vbr' }) });
            this.connResult = Object.assign({}, this.connResult, { vbr: r });
          } catch (_) {}
        }
        if ((this.config.vcenters || []).some(v => v.host)) {
          try {
            const list = this.tlList(await this.api('/api/connections/test', { method: 'POST', quiet: true, body: JSON.stringify({ target: 'vcenter' }) }));
            const map = Object.assign({}, this.vcResults);
            for (const r of list) if (r && r.Host) map[String(r.Host).toLowerCase()] = r;
            this.vcResults = map;
          } catch (_) {}
        }
        this._cxCheckedAt = Date.now();
      } finally { this.cxChecking = false; }
    },
    cxEdit(kind, vc) {
      const isVbr = kind === 'vbr';
      this.cxDlg = {
        open: true, kind, isNew: !isVbr && !vc, origHost: vc ? vc.host : '',
        host: vc ? vc.host : '', username: isVbr ? ((this.config.vbr && this.config.vbr.username) || '') : (vc ? vc.username || '' : ''),
        port: this.vbrPort(), pw: '', busy: false, error: '',
        stored: isVbr ? !!(this.config.secrets && this.config.secrets.vbr) : (vc ? this.vcHasPassword(vc.host) : false)
      };
      this.$nextTick(() => { const el = isVbr || vc ? this.$refs.cxUser : this.$refs.cxHost; if (el) el.focus(); });
    },
    cxClose() { if (!this.cxDlg.busy) this.cxDlg = Object.assign({}, this.cxDlg, { open: false }); },
    async cxSave() {
      const d = this.cxDlg;
      if (d.busy) return;
      d.error = '';
      if (!String(d.username || '').trim()) { d.error = 'Enter the account to connect with.'; return; }
      let res = null;
      d.busy = true;
      try {
        if (d.kind === 'vbr') {
          const n = parseInt(String(d.port).trim(), 10);
          if (!Number.isInteger(n) || n < 1 || n > 65535) { d.error = 'Enter a port between 1 and 65535.'; return; }
          if (!d.pw && !d.stored) { d.error = 'Enter the password for that account.'; return; }
          if (!this.config.vbr) this.config.vbr = {};
          this.config.vbr.baseUrl = 'https://localhost:' + n;
          this.config.vbr.username = d.username.trim();
          this.vbrPassword = d.pw;
          this.busy = false;
          await this.saveAndConnect('vbr');
          res = this.connResult.vbr;
        } else {
          const host = String(d.host || '').trim().toLowerCase();
          if (!host) { d.error = 'Enter the vCenter host.'; return; }
          const list = this.config.vcenters || (this.config.vcenters = []);
          if (list.some(v => (v.host || '').toLowerCase() === host && host !== (d.origHost || '').toLowerCase())) { d.error = host + ' is already in the list.'; return; }
          if (!d.pw && !(d.stored && host === (d.origHost || '').toLowerCase())) { d.error = 'Enter the password for that account.'; return; }
          let vc = d.isNew ? null : list.find(v => v.host === d.origHost);
          if (!vc) { vc = { host, username: '', skipCertCheck: true, _pw: '' }; list.push(vc); }
          vc.host = host; vc.username = d.username.trim(); vc._pw = d.pw;
          this.busy = false;
          await this.saveAndConnect('vcenter', vc);
          res = this.vcResult(host);
          if (res) { d.origHost = host; d.isNew = false; d.stored = this.vcHasPassword(host); }
        }
        if (res && res.Reachable) { this.cxDlg = Object.assign({}, this.cxDlg, { open: false, busy: false }); return; }
        d.error = 'Saved, but it does not answer: ' + ((res && res.Error) || 'no answer.');
      } catch (e) {
        d.error = e.message || String(e);
      } finally { d.busy = false; }
    },
    async cxRemove() {
      const d = this.cxDlg;
      const i = (this.config.vcenters || []).findIndex(v => v.host === d.origHost);
      if (i < 0) { this.cxClose(); return; }
      this.cxDlg = Object.assign({}, this.cxDlg, { open: false });
      await this.removeVc(i);
    },

    // The backup server's account and password, deleted (27/10/2026). Its
    // address stays: this tool runs on the backup server and only ever talks
    // to it on this machine. Only the vbr section is sent, so settings waiting
    // in the save bar are not saved with it.
    async cxRemoveVbr() {
      this.cxDlg = Object.assign({}, this.cxDlg, { open: false });
      if (!await this.ask({ title: 'Remove the backup server?', danger: true, confirmText: 'Remove',
            body: 'Its account and password are deleted from this tool. Until a backup server is set again, nothing is read from VBR: no inventory, no verification runs, no sandboxes. The verification history is kept.' })) return;
      try {
        await this.api('/api/config', { method: 'PUT', body: JSON.stringify({ vbr: Object.assign({}, this.config.vbr || {}, { username: '' }) }) });
        await this.api('/api/config/secret', { method: 'POST', body: JSON.stringify({ name: 'vbr.password', value: '' }) });
      } finally {
        // Run and log edits still waiting in the save bar stay waiting.
        const keep = this.pendingGroups().some(g => g.id === 'config') ? { run: this.config.run, logging: this.config.logging } : null;
        await this.loadConfig();
        if (keep) this.config = Object.assign({}, this.config, keep);
        this.connResult = Object.assign({}, this.connResult, { vbr: null });
        this.loadSetup(true);
        this.loadHealth();
      }
      this.notify('The backup server was removed. Set it again with Edit to resume verification.');
    },

    vcHasPassword(host) {
      const list = (this.config.secrets && this.config.secrets.vcenters) || [];
      const hit = list.find(x => (x.host || '').toLowerCase() === (host || '').toLowerCase());
      return !!(hit && hit.password);
    },


    async removeVc(i) {
      const vc = (this.config.vcenters || [])[i];
      if (!vc) return;
      if (!await this.ask({ title: 'Remove ' + (vc.host || 'this vCenter') + '?', danger: true, confirmText: 'Remove',
            body: 'Machines backed up from it will no longer be matched, so they leave the rotation. Their history is kept.' })) return;
      this.config.vcenters.splice(i, 1);
      await this.saveConfig();
      await this.loadConfig();
    },

    // VBR knows every vCenter it manages, so this adds all of them at once
    // rather than only the first -- which is exactly the case a multi-vCenter
    // customer would otherwise have to notice and fix by hand.
    async discoverVc() {
      const list = await this.api('/api/config/discover-vcenter') || [];
      const found = list.filter(x => x.IsVCenter);
      if (!found.length) { this.notify('VBR does not have a vCenter registered.', 'crit'); return; }
      if (!this.config.vcenters) this.config.vcenters = [];
      let added = 0;
      found.forEach(vc => {
        const h = (vc.Name || '').trim().toLowerCase();
        if (!h) return;
        if (this.config.vcenters.some(x => (x.host || '').trim().toLowerCase() === h)) return;
        this.config.vcenters.push({ host: h, username: vc.Username || '', skipCertCheck: true, _pw: '' });
        added++;
      });
      await this.saveConfig();
      await this.loadConfig();
      this.notify(added ? ('Added ' + this.plural(added, 'vCenter') + '. Enter ' + (added === 1 ? 'its' : 'each') + ' password to finish.')
                        : 'Every vCenter VBR knows about is already listed.');
    },

    // ---- Virtual Labs: the lab floor ----------------------------------------
    // ready: in service, nothing under test | live: a machine in the chamber |
    // off: taken out of service here | down: cannot be used (Veeam, host, cache).
    labTone(l) {
      // Held by a sandbox until somebody stops it (Sba.Sandbox).
      if (l.Sandbox) return 'sandbox';
      if (!l.IsEnabled) return 'off';
      if (!l.IsEligible) return 'down';
      if (l.Activity && l.Activity.Now) return 'live';
      return 'ready';
    },
    labStateText(l) {
      // Switched off while a run still has machines here: the run finishes
      // them, and the lab is out of service from the next one.
      if (!l.IsEnabled && l.Activity && (l.Activity.Now || l.Activity.Queued)) return 'Out of service after this run';
      switch (this.labTone(l)) {
        case 'live': return 'Testing';
        case 'sandbox': return l.Sandbox && l.Sandbox.Status === 'starting' ? 'Sandbox starting' : (l.Sandbox && l.Sandbox.Status === 'stopping' ? 'Sandbox stopping' : 'Sandbox');
        case 'off':  return 'Out of service';
        case 'down': return 'Needs attention';
        default:     return 'Ready';
      }
    },
    // Advanced single-host only (02/10/2026). An unread lab (no type yet) is
    // not called unsupported: its own reason says what is wrong with it.
    labSupported(l) { return !l.LabType || l.LabType === 'Advanced' || l.LabType === 'AdvancedMultiHost'; },
    // The type tag on the bench: what the lab is, and whether it can be used.
    labTypeTag(l) {
      if (!l.LabType) return { text: 'Type not read yet', cls: 'idle', title: 'The lab could not be read from Veeam; its type is not known.' };
      if (l.LabType === 'Advanced') return { text: 'Advanced single-host', cls: 'ok',
        title: 'Supported. Its network mapping is set for each machine whose tests need the network, before it is verified.' };
      if (l.LabType === 'AdvancedMultiHost') return { text: 'Advanced multi-host', cls: 'ok',
        title: 'Supported. Its network mapping is set for each machine whose tests need the network, before it is verified, on the VLAN IDs its isolated networks were given in the Veeam console; before each machine the tool checks that no other port group on its distributed switch carries them.' };
      const name = l.LabType === 'Simple' ? 'Basic' : l.LabType;
      return { text: name + ' · not supported', cls: 'off',
        title: 'Only advanced labs can be used. Change this lab to advanced in the Veeam console, or create one.' };
    },
    labSubtitle(l) {
      const t = { Simple: 'Basic lab', Advanced: 'Advanced lab' }[l.LabType] || (l.LabType ? l.LabType + ' lab' : 'Virtual lab');
      // No "managed by this tool" suffix any more: the tool's job is removed
      // at the end of every run, so it said nothing about the lab.
      return t;
    },
    // Reasons come from the server in lower case, written to follow "Not eligible:".
    labReason(r) { const s = String(r || ''); return s.charAt(0).toUpperCase() + s.slice(1) + (/[.!?]$/.test(s) ? '' : '.'); },
    labPassPct(l) {
      const a = l.Activity; if (!a || !a.Tests) return null;
      return Math.round(((a.Passed + a.Warned) / a.Tests) * 100);
    },
    labPassTone(l) { const p = this.labPassPct(l); return p === null ? '' : p >= 90 ? 't-ok' : p >= 70 ? 't-warn' : 't-crit'; },
    // The benches show the labs this tool can use; the others are listed
    // apart, under "Not supported".
    usableLabs() { return this.labs.filter(l => this.labSupported(l)); },
    // Only once the list has really been read: before that it is empty too.
    noUsableLab() { return this.labsKnown && this.usableLabs().length === 0; },
    unsupportedLabs() { return this.labs.filter(l => !this.labSupported(l)); },
    labsTotals() {
      let tests = 0, good = 0, testing = 0, inService = 0;
      for (const l of this.usableLabs()) {
        const a = l.Activity || {};
        tests += a.Tests || 0; good += (a.Passed || 0) + (a.Warned || 0);
        if (a.Now) testing++;
        if (l.IsEnabled && l.IsEligible) inService++;
      }
      return { tests, testing, inService, passPct: tests ? Math.round(good / tests * 100) : null };
    },
    labAgo(d) {
      if (!d) return 'never';
      const ms = Date.now() - new Date(d).getTime();
      if (isNaN(ms)) return String(d);
      const m = Math.round(ms / 60000);
      if (m < 1) return 'just now';
      if (m < 60) return m + ' min ago';
      if (m < 24 * 60) return Math.round(m / 60) + ' h ago';
      return this.vmAgo(d);
    },
    labSince(d) {
      const m = Math.max(0, Math.round((Date.now() - new Date(d).getTime()) / 60000));
      return m < 1 ? 'under a minute' : m < 60 ? m + ' min' : Math.floor(m / 60) + ' h ' + (m % 60) + ' min';
    },
    // The list view: each bench folded to one line. One lab is always a card.
    labsCompact() {
      const n = this.usableLabs().length;
      if (n < 2) return false;
      return this.labView !== 'cards';
    },
    setLabView(v) {
      this.labView = v;
      try { localStorage.setItem('sba.labView', v); } catch (_) {}
    },
    labFull(l) { return !this.labsCompact() || !!this.labExpanded[l.Id]; },
    labRunPct(l) { const a = l.Activity; return a && a.RunTotal ? Math.round(a.RunDone / a.RunTotal * 100) : 0; },
    labEta(l) {
      const lf = this.liveLeftSec(l.Id);
      if (lf !== null) return '· about ' + this.minText(lf / 60) + ' to go';
      const a = l.Activity; if (!a || !a.RunTotal || !a.AvgMinutes) return '';
      const left = Math.max(0, a.RunTotal - a.RunDone);
      if (!left) return '';
      let min = left * a.AvgMinutes;
      if (a.Now && a.Now.StartedUtc) min -= Math.min(a.AvgMinutes * 0.9, (Date.now() - new Date(a.Now.StartedUtc).getTime()) / 60000);
      min = Math.max(1, Math.round(min));
      return '· about ' + (min < 60 ? min + ' min' : Math.floor(min / 60) + ' h ' + (min % 60) + ' min') + ' to go';
    },
    // Taking a lab out of service while a run is using it: the run keeps the
    // machines it already placed there -- stopping a SureBackup session half
    // way proves nothing -- so say that, and ask.
    // Out of service asks why first (optional, 05/10/2026): the reason is
    // kept on the lab, shown on its bench and in "why not eligible", and goes
    // into the audit log. Back in service needs no question.
    async labService(l, on) {
      if (!this.canEdit || !this.labSupported(l)) return;
      if (on) { l.IsEnabled = true; this.saveLab(l); return; }
      const r = await new Promise(resolve => {
        if (this.labOff.open && this.labOff.resolve) this.labOff.resolve(null);
        this.labOff = { open: true, lab: l, reason: '', untilText: '', sandbox: false, resolve };
        this.$nextTick(() => { if (this.$refs.labOffReason) this.$refs.labOffReason.focus(); });
      });
      if (!r) return;
      l.IsEnabled = false;
      await this.saveLab(l, r);
    },
    labServiceTitle(l) {
      if (!this.labSupported(l)) return 'Only advanced single-host labs can be used. Change this lab to advanced single-host in the Veeam console to use it.';
      if (!this.canEdit) return l.IsEnabled ? 'In service' : 'Out of service';
      return l.IsEnabled ? 'In service: runs may place machines here. Click to take it out of service.'
                         : 'Out of service: no machine is placed here. Click to put it back in service.';
    },
    closeLabOff(val) {
      const r = this.labOff.resolve;
      this.labOff = Object.assign({}, this.labOff, { open: false, resolve: null });
      if (r) r(val);
    },
    labOffBusy() { const a = (this.labOff.lab && this.labOff.lab.Activity) || {}; return !!(a.Now || a.Queued); },
    labOffWhen(l) {
      if (!l.DisabledUtc) return '';
      return ' · ' + (l.DisabledBy ? l.DisabledBy + ', ' : '') + this.fmtDate(l.DisabledUtc);
    },
    // "back on 14/11/2026 · no sandboxes either", for the lab card.
    labOffScope(l) {
      if (l.IsEnabled) return '';
      const out = [];
      if (l.OffUntil) { const p = String(l.OffUntil).split('-'); out.push('back on ' + p[2] + '/' + p[1] + '/' + p[0]); }
      out.push(l.SandboxOff ? 'no sandboxes either' : 'sandboxes allowed');
      return out.join(' · ');
    },
    // "Back in service on", typed as DD/MM/YYYY (a date input shows the
    // browser's own order, MM/DD on an English Windows). Returns
    // { iso: 'YYYY-MM-DD' | '', bad: message | '' }.
    labOffUntil() {
      const t = String(this.labOff.untilText || '').trim();
      if (!t) return { iso: '', bad: '' };
      const m = /^(\d{1,2})[\/.\-](\d{1,2})[\/.\-](\d{4})$/.exec(t);
      if (!m) return { iso: '', bad: 'Write the date as DD/MM/YYYY.' };
      const d = new Date(+m[3], +m[2] - 1, +m[1]);
      if (d.getDate() !== +m[1] || d.getMonth() !== +m[2] - 1) return { iso: '', bad: 'That date does not exist.' };
      const today = new Date(); today.setHours(0, 0, 0, 0);
      if (d <= today) return { iso: '', bad: 'Pick a day after today.' };
      return { iso: m[3] + '-' + String(+m[2]).padStart(2, '0') + '-' + String(+m[1]).padStart(2, '0'), bad: '' };
    },
    labOffConfirm() {
      const u = this.labOffUntil();
      if (u.bad) return;
      this.closeLabOff({ reason: (this.labOff.reason || '').trim(), until: u.iso, sandbox: this.labOff.sandbox });
    },
    // Cache as fractions of the datastore: written, held back, and usable.
    labCache(l) {
      const cap = l.CacheCapacityBytes || 0;
      if (!cap) return { used: 0, reserve: 0, usable: 0, known: false };
      const free = Math.max(0, Math.min(cap, l.CacheFreeBytes || 0));
      const used = (cap - free) / cap;
      const reserve = free * (l.CacheReservePct || 0) / 100 / cap;
      return { used, reserve, usable: Math.max(0, 1 - used - reserve), known: true };
    },
    // The list's status line under a lab's name (07/11/2026).
    labListLine(l) {
      const a = l.Activity || {};
      if (a.Now) return 'Testing ' + a.Now.Name + (a.Queued ? ' · ' + a.Queued + ' queued' : '');
      const t = this.labTone(l);
      if (t === 'off') return 'Out of service' + (l.OffUntil ? ' until ' + this.fmtDay(l.OffUntil) : '');
      if (t === 'down') return (l.IneligibleReasons || []).length ? this.labReason(l.IneligibleReasons[0]) : 'Needs attention';
      if (t !== 'ready') return this.labStateText(l);
      return 'Ready · ' + (a.LastUsedUtc ? 'used ' + this.fmtAgo(a.LastUsedUtc) : 'not used yet');
    },
    labCacheLow(l) { return (l.Warnings || []).some(w => /cache/i.test(this.labReason(w))); },
    labCacheTitle(l) {
      const c = this.labCache(l);
      if (!c.known) return 'Cache size unknown';
      return Math.round(c.used * 100) + '% of the datastore already used, ' + Math.round(c.reserve * 100) + '% held back, ' + Math.round(c.usable * 100) + '% available to booted machines';
    },
    // The flask on the door: its liquid takes the lab's colour, and it
    // bubbles while a machine is under test.
    labFlask(l) {
      const tone = this.labTone(l), live = tone === 'live';
      const id = 'fl' + l.Id;
      const level = tone === 'off' ? 38 : tone === 'down' ? 34 : 30;
      return '<svg viewBox="0 0 48 48" width="46" height="46">' +
        '<defs><clipPath id="' + id + '"><path d="M20 6v12.5L8.6 38.6A4 4 0 0 0 12 44.5h24a4 4 0 0 0 3.4-5.9L28 18.5V6z"/></clipPath></defs>' +
        '<g clip-path="url(#' + id + ')"><rect class="lab-liquid" x="0" y="' + level + '" width="48" height="20"/>' +
        '<path class="lab-liquid-top" d="M0 ' + level + ' q6 -2 12 0 t12 0 t12 0 t12 0 v2 H0z"/>' +
        (live ? '<circle class="lab-bub b1" cx="19" cy="42" r="1.8"/><circle class="lab-bub b2" cx="26" cy="42" r="1.3"/><circle class="lab-bub b3" cx="30" cy="42" r="1.6"/>' : '') +
        '</g>' +
        '<path d="M20 6v12.5L8.6 38.6A4 4 0 0 0 12 44.5h24a4 4 0 0 0 3.4-5.9L28 18.5V6" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round"/>' +
        '<path d="M17 5.5h14" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"/>' +
        '<path d="M22 24h4M21 29h3" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" opacity=".45"/>' +
        '</svg>';
    },
    // The cache beaker: written data as liquid, the held-back share hatched
    // at the top, graduations every quarter.
    labBeaker(l) {
      const c = this.labCache(l);
      const top = 12, bottom = 92, h = bottom - top;
      const usedH = c.used * h, resH = c.reserve * h;
      const id = 'bk' + l.Id;
      const tone = c.known && (l.CacheFreePct < 15) ? 'crit' : (c.known && l.CacheFreePct < 30 ? 'warn' : 'ok');
      let ticks = '';
      for (let i = 1; i < 4; i++) { const y = bottom - h * i / 4; ticks += '<path d="M16 ' + y.toFixed(1) + 'h' + (i === 2 ? 10 : 6) + '" class="lab-tick"/>'; }
      return '<svg viewBox="0 0 64 100" width="58" height="92">' +
        '<defs><clipPath id="' + id + '"><path d="M14 10v76a8 8 0 0 0 8 8h20a8 8 0 0 0 8-8V10z"/></clipPath>' +
        '<pattern id="' + id + 'h" width="6" height="6" patternUnits="userSpaceOnUse" patternTransform="rotate(45)"><rect width="3" height="6" class="lab-hatch"/></pattern></defs>' +
        '<g clip-path="url(#' + id + ')">' +
        '<rect class="lab-cache-used ' + tone + '" x="0" y="' + (bottom - usedH).toFixed(1) + '" width="64" height="' + (usedH + 4).toFixed(1) + '"/>' +
        '<rect fill="url(#' + id + 'h)" x="0" y="' + top + '" width="64" height="' + resH.toFixed(1) + '"/>' +
        '</g>' + ticks +
        '<path d="M14 10v76a8 8 0 0 0 8 8h20a8 8 0 0 0 8-8V10" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linejoin="round"/>' +
        '<path d="M9 9.5h9M46 9.5h9" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"/>' +
        '</svg>';
    },
    // The rack: one test tube per machine verified here, newest first,
    // filled with its result's colour.
    labRack(l) {
      const esc = s => String(s == null ? '' : s).replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
      const rec = (l.Activity && l.Activity.Recent) || [];
      if (!rec.length) return '<div class="lab-rack-empty small t-faint">No machine has been verified here yet.</div>';
      const tone = r => r === 'Success' ? 'ok' : r === 'Warning' ? 'warn' : 'crit';
      const word = r => r === 'Success' ? 'passed' : r === 'Warning' ? 'warning' : 'failed';
      return rec.map(r => {
        const tip = r.Name + ' — ' + word(r.Result) + ', ' + this.fmtDate(r.AtUtc) + (r.DurationSec ? ' · ' + this.fmtDuration(r.DurationSec) : '') + (r.Error ? '\n' + r.Error : '');
        return '<div class="lab-tube ' + tone(r.Result) + '" title="' + esc(tip) + '">' +
          '<svg viewBox="0 0 20 60" width="18" height="54" aria-hidden="true">' +
          '<path class="lab-tube-fill" d="M4.5 24v25a5.5 5.5 0 0 0 11 0V24z"/>' +
          '<path d="M4 4v45a6 6 0 0 0 12 0V4" fill="none" stroke="currentColor" stroke-width="1.6"/>' +
          '<path d="M2 4h16" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>' +
          '<span class="lab-tube-name">' + esc(r.Name) + '</span></div>';
      }).join('');
    },

    // ---- Virtual Labs: one lab's history ------------------------------------
    //
    // The drawer behind each bench's History button. Everything is drawn
    // from one request (/api/labs/{id}/history): the host's load as vCenter
    // measured it, the cache datastore, and every machine the lab verified in
    // the period. The views are worked out here, once per load, and in the
    // viewer's own time zone -- "busy on Tuesdays at 23:00" means the
    // viewer's 23:00.
    labHistRanges: [
      { d: 1, label: '24 hours' }, { d: 7, label: '7 days' }, { d: 30, label: '30 days' },
      { d: 90, label: '90 days' }, { d: 365, label: '1 year' }
    ],
    async openLabHistory(l, days) {
      const h = this.labHist;
      if (days) { if (days !== h.days) h.win = null; h.days = days; }
      if (h.lab !== l) {
        h.data = null; h.calc = null;
        h.tab = 'overview'; h.mf = 'all'; h.sf = 'all'; h.win = null;
        this.tbl.labMach.q = ''; this.tbl.labSess.q = '';
      }
      h.lab = l; h.open = true; h.loading = true; h.error = ''; this.lh2Shown = 10; h.shown = 25;
      const want = l.Id + ':' + h.days;
      h.want = want;
      try {
        const d = await this.api('/api/labs/' + l.Id + '/history?days=' + h.days);
        if (!h.open || h.want !== want) return;            // closed, or another range asked for since
        h.data = d;
        h.calc = this.labHistCalc(d, l);
      } catch (e) {
        if (h.want === want) h.error = (e && e.message) || 'This lab’s history could not be read.';
      } finally {
        if (h.want === want) h.loading = false;
      }
    },
    closeLabHistory() { this.labHist.open = false; this.labHist.want = ''; },
    lh2Shown: 10,
    lh2Pct(v) { return v === null || v === undefined ? '—' : Math.round(v) + '%'; },
    lh2CacheOutlook() {
      const c = this.labHist.calc && this.labHist.calc.cache; if (!c || c.state !== 'ok') return '';
      if (c.fullIn !== null && c.fullIn !== undefined) return 'Full in about ' + this.plural(c.fullIn, 'day');
      return c.trend ? 'Not filling up' : c.freePct + '% free';
    },
    // What needs a look, in plain sentences; nothing when all is well.
    lh2Alerts() {
      const c = this.labHist.calc, l = this.labHist.lab, out = [];
      if (!c || !l) return out;
      if (!l.IsEnabled) out.push({ tone: 'warn', t: 'Out of service' + (l.OffUntil ? ' until ' + this.fmtDay(l.OffUntil) : '') + ': no machine is placed here.' });
      const k = c.cache;
      if (k && k.state === 'ok') {
        if (k.fullIn !== null && k.fullIn !== undefined && k.fullIn < 90) out.push({ tone: k.fullIn < 30 ? 'crit' : 'warn', t: 'Cache datastore full in about ' + this.plural(k.fullIn, 'day') + ' at the current rate.' });
        else if (k.freePct < 15) out.push({ tone: 'crit', t: 'Cache datastore only ' + k.freePct + '% free.' });
      }
      const h = c.host;
      if (h && h.state === 'ok') {
        if (h.peak && h.peak.v >= 85) out.push({ tone: 'warn', t: 'Host CPU reached ' + Math.round(h.peak.v) + '% on ' + this.fmtDate(new Date(h.peak.t)) + '.' });
        if (h.memPeak && h.memPeak.v >= 90) out.push({ tone: 'warn', t: 'Host memory reached ' + Math.round(h.memPeak.v) + '% on ' + this.fmtDate(new Date(h.memPeak.t)) + '.' });
      }
      if (c.causes && c.causes.rows && c.causes.rows.length) {
        const r = c.causes.rows[0];
        out.push({ tone: 'crit', t: this.plural(c.fail, 'verification') + ' failed' + (r ? '; most often: ' + r.label.toLowerCase() + '.' : '.') });
      }
      if (c.nv) out.push({ tone: 'warn', t: this.plural(c.nv, 'try', 'tries') + ' stopped by a lab problem, not the machine.' });
      return out;
    },
    // A lab's verifications, in a dialog of their own (the rack's button).
    labVer: { open: false, lab: null, days: 30, loading: false, error: '', rows: [], shown: 25, want: '' },
    labVerRanges: [{ d: 7, label: '7 days' }, { d: 30, label: '30 days' }, { d: 90, label: '90 days' }],
    async loadLabVer(days) {
      const v = this.labVer, l = v.lab; if (!l) return;
      const want = l.Id + ':' + days;
      v.days = days; v.want = want; v.loading = true; v.error = ''; v.shown = 25; this.tbl.labVer.q = '';
      try {
        const d = await this.api('/api/labs/' + l.Id + '/history?days=' + days, { quiet: true });
        if (!v.open || v.want !== want) return;
        v.rows = ((d && d.Sessions) || []).slice().sort((a, b) => String(b.Start).localeCompare(String(a.Start)));
      } catch (e) {
        if (v.want === want) v.error = (e && e.message) || 'This lab’s verifications could not be read.';
      } finally {
        if (v.want === want) v.loading = false;
      }
    },
    // The dialog's rows as shown: searched (machine, result, error) and sorted.
    labVerRows() { return this.tRows('labVer', this.labVer.rows, ['Vm', 'Result', 'Err']); },
    labVerDoc() {
      const v = this.labVer, l = v.lab, rows = this.labVerRows(), q = (this.tbl.labVer.q || '').trim();
      const range = (this.labVerRanges.find(r => r.d === v.days) || {}).label || this.plural(v.days, 'day');
      return {
        kind: 'Lab verifications', title: l.Name + ' — verifications',
        subtitle: this.plural(rows.length, 'verification') + ' in the last ' + range + ' (' + this.periodDatesText(v.days) + ')' + (q ? ' · matching "' + q + '"' : '') +
                  (l.VCenter ? ' · ' + l.VCenter : '') + (l.EsxiHost ? ' · host ' + l.EsxiHost : ''),
        filename: 'SureBackup-lab-' + l.Name + '-verifications-' + this.isoDate(new Date()),
        sections: [{ type: 'table', columns: ['When', 'Machine', 'Result', 'Duration', 'Error'],
          rows: rows.map(x => [this.fmtDate(x.Start), x.Vm, { v: this.labAllWord(x.Result), tone: this.labAllTone(x.Result) },
                               x.Dur ? this.fmtDuration(x.Dur) : '–', x.Result === 'Success' ? '' : (x.Err || '')]) }]
      };
    },
    async labVerExport(kind) {
      const doc = this.labVerDoc();
      if (kind === 'csv') {
        const out = [['When (local time)', 'Machine', 'Result', 'Duration (s)', 'Error']];
        for (const x of this.labVerRows()) out.push([this.csvDate(x.Start), x.Vm, this.labAllWord(x.Result), x.Dur || '', x.Result === 'Success' ? '' : (x.Err || '')]);
        this.downloadCsv(doc.filename + '.csv', out);
      } else if (kind === 'pdf') await this.exportDocPdf(doc);
      else this.openMailDlg(doc);
    },
    // The lab's History drawer for the period, as a document: its figures,
    // what each chart says, and the tables underneath.
    labHistDoc() {
      const h = this.labHist, l = h.lab, c = h.calc; if (!l || !c) return null;
      const range = this.labHistRangeLabel();
      const kv = [
        ['Verifications', String(c.n)],
        ['Passed', c.passPct === null ? '—' : { v: c.passPct + '%', tone: c.passPct >= 90 ? 'ok' : c.passPct >= 70 ? 'warn' : 'crit' }],
        ['Failed', String(c.fail)],
        ['Lab problems', String(c.nv)],
        ['Per machine', c.avgSec ? this.fmtDuration(c.avgSec) : '—']
      ];
      const said = this.lh2Alerts().map(a => ['Needs attention', a.t]).concat([['Cache', c.cache && c.cache.head], ['Results', c.volume && c.volume.head]]).filter(x => x[1]);
      const sections = [{ type: 'kv', heading: 'The last ' + range, items: kv }];
      if (said.length) sections.push({ type: 'kv', heading: 'What the charts show', items: said.map(x => [x[0], String(x[1])]) });
      if (c.causes && c.causes.total) sections.push({ type: 'table', heading: 'Why verifications failed', columns: ['Cause', 'Failures', 'Share', 'Machines'],
        rows: c.causes.rows.map(x => [x.label, String(x.n), x.pct + '%', x.vms || '']) });
      if (c.blocked && c.blocked.total) sections.push({ type: 'table', heading: 'Tries stopped by something other than the machine', columns: ['Reason', 'Tries', 'Last', 'Machines'],
        rows: c.blocked.rows.map(x => [x.label, String(x.n), x.last || '', x.vms || '']) });
      if (c.machines && c.machines.rows.length) sections.push({ type: 'table', heading: 'Machines verified here', columns: ['Machine', 'Runs', 'Passed', 'Failed', 'Avg time', 'Last'],
        rows: c.machines.rows.map(m => [m.vm, String(m.n), String(m.ok), String(m.fail), m.avg ? this.fmtDuration(m.avg) : '–', this.labAllWord(m.last)]) });
      return {
        kind: 'Lab history', title: l.Name + ' — history',
        subtitle: 'The last ' + range + ' (' + this.periodDatesText(h.days) + ')' + (l.VCenter ? ' · ' + l.VCenter : '') + (l.EsxiHost ? ' · host ' + l.EsxiHost : ''),
        filename: 'SureBackup-lab-' + l.Name + '-history-' + this.isoDate(new Date()),
        sections: sections
      };
    },
    labVerSum() {
      const c = { ok: 0, warn: 0, crit: 0, idle: 0 };
      for (const r of this.labVer.rows) c[this.labAllTone(r.Result)]++;
      const lab = { ok: 'passed', warn: 'warning', crit: 'failed', idle: 'not verified' };
      return ['ok', 'warn', 'crit', 'idle'].filter(k => c[k]).map(k => ({ k: k, n: c[k], label: c[k] + ' ' + lab[k], svg: this.calSvg[k] }));
    },
    labAllTone(r) { return r === 'Success' ? 'ok' : r === 'Warning' ? 'warn' : r === 'Failed' ? 'crit' : 'idle'; },
    labAllWord(r) { return r === 'Success' ? 'Passed' : r === 'Warning' ? 'Warning' : r === 'Failed' ? 'Failed' : r === 'NotVerified' ? 'Not verified' : r; },
    // "01/11/2026 – 17/11/2026" for a period given as a number of days back: an archived document must say which days it covers.
    periodDatesText(days) {
      const to = new Date(), from = new Date(to.getTime() - Number(days || 0) * 86400000);
      return this.fmtDay(this.isoDate(from)) + ' – ' + this.fmtDay(this.isoDate(to));
    },
    labHistRangeLabel() { const r = this.labHistRanges.find(x => x.d === this.labHist.days); return r ? r.label : this.plural(this.labHist.days, 'day'); },

    // ---- the History drawer's tabs, tables and links (18/11/2026) ----------
    labHistTabs() {
      const c = this.labHist.calc;
      return [
        { k: 'overview', label: 'Overview' },
        { k: 'machines', label: 'Machines', n: c ? c.machines.rows.length : null },
        { k: 'runs', label: 'Verifications', n: c ? c.sess.length : null },
        { k: 'infra', label: 'Host & cache' }
      ];
    },
    lhTab(k) { this.labHist.tab = k; this.labHist.shown = 25; this.$nextTick(() => { const b = document.querySelector('.lab-drawer .vm-drawer-body'); if (b) b.scrollTop = 0; }); },
    // A machine's name opens its record on the Machines page; the drawer steps aside.
    async lhOpenVm(id) { this.closeLabHistory(); await this.openVmById(id); },
    lhOpenRun(id) { if (id) this.openRun(id); },
    // "Runs" in the machines table: that machine's tries, in the Verifications tab.
    lhRunsFor(vm, res) { this.tbl.labSess.q = vm; this.labHist.sf = res || 'all'; this.labHist.win = null; this.lhTab('runs'); },
    lhClear() { this.tbl.labMach.q = ''; this.tbl.labSess.q = ''; this.labHist.mf = 'all'; this.labHist.sf = 'all'; this.labHist.win = null; this.labHist.shown = 25; },

    // Machines: filtered by chip, searched by name, sorted by column.
    lhMachCounts() {
      const r = (this.labHist.calc && this.labHist.calc.machines.rows) || [];
      return { all: r.length, bad: r.filter(x => x.fail > 0).length, clean: r.filter(x => !x.fail).length };
    },
    lhMachRows() {
      const c = this.labHist.calc; if (!c) return [];
      const f = this.labHist.mf;
      const rows = c.machines.rows.filter(x => f === 'bad' ? x.fail > 0 : f === 'clean' ? !x.fail : true);
      return this.tRows('labMach', rows, ['vm']);
    },
    // Verifications: the same, by result.
    lhSessCounts() {
      const c = { all: 0, Success: 0, Warning: 0, Failed: 0, NotVerified: 0 };
      for (const s of this.lhInWin((this.labHist.calc && this.labHist.calc.sess) || [])) { c.all++; if (c[s.Result] !== undefined) c[s.Result]++; }
      return c;
    },
    lhSessRows() {
      const c = this.labHist.calc; if (!c) return [];
      const f = this.labHist.sf;
      const rows = this.lhInWin(c.sess).filter(x => f === 'all' ? true : x.Result === f);
      return this.tRows('labSess', rows, ['Vm', 'Err']);
    },
    lhFiltered() { return !!(this.tbl.labMach.q || this.tbl.labSess.q || this.labHist.mf !== 'all' || this.labHist.sf !== 'all' || this.labHist.win); },
    // The tries inside the time window a chart bar was clicked for, if one is set.
    lhInWin(rows) { const w = this.labHist.win; return w ? rows.filter(x => x.t0 >= w.t0 && x.t0 < w.t1) : rows; },
    // A bar of the volume chart: open that day (week, hour, month) in the Verifications tab.
    lhBarClick(e) {
      const el = e.target && e.target.closest ? e.target.closest('[data-t0]') : null;
      if (!el) return;
      const h = this.labHist;
      h.win = { t0: +el.dataset.t0, t1: +el.dataset.t1, label: el.dataset.lbl || '' };
      h.sf = 'all'; this.tbl.labSess.q = ''; h.tip = null;
      this.lhTab('runs');
    },
    // The four checks of a try as tiny marks: heartbeat, ping, application test, disk.
    lhChecks(s) {
      return [['Heartbeat', s.Hb], ['Ping', s.Ping], ['Application test', s.App], ['Disk check', s.Disk]]
        .map(([n, v]) => ({ n, tone: this.resBadge(v), tip: n + ': ' + (v ? (v === 'NotRunning' ? 'did not run' : v) : 'not run') }));
    },
    lhPassRate(m) { return m.rate === null || m.rate === undefined ? '–' : m.rate + '%'; },

    // Exports follow the tab: its table as shown (filters and sort included),
    // or the whole record on the Overview and Host & cache tabs.
    // Nothing to export when the open tab's table is empty (filters included).
    lhExportable() {
      const h = this.labHist;
      if (!h.calc || h.loading) return false;
      if (h.tab === 'machines') return this.lhMachRows().length > 0;
      if (h.tab === 'runs') return this.lhSessRows().length > 0;
      return h.calc.sess.length > 0;
    },
    lhExportHint(kind) {
      const t = this.labHist.tab;
      if (kind === 'csv') return t === 'machines' ? 'The machines shown, for Excel' : t === 'runs' ? 'The verifications shown, for Excel' : 'Every verification in the period, for Excel';
      return t === 'machines' ? 'The machines shown, as a document' : t === 'runs' ? 'The verifications shown, as a document' : 'The whole record for the period';
    },
    lhDocHead() {
      const h = this.labHist, l = h.lab;
      return {
        sub: (l.VCenter ? l.VCenter + ' · ' : '') + (l.EsxiHost ? 'host ' + l.EsxiHost + ' · ' : '') + 'the last ' + this.labHistRangeLabel() + ' (' + this.periodDatesText(h.days) + ')',
        file: 'SureBackup-lab-' + l.Name
      };
    },
    lhMachDoc() {
      const l = this.labHist.lab, rows = this.lhMachRows(), q = (this.tbl.labMach.q || '').trim(), hd = this.lhDocHead();
      return {
        kind: 'Lab machines', title: l.Name + ' — machines verified',
        subtitle: this.plural(rows.length, 'machine') + ' · ' + hd.sub + (q ? ' · matching "' + q + '"' : '') + (this.labHist.mf !== 'all' ? ' · ' + (this.labHist.mf === 'bad' ? 'with failures' : 'without failures') : ''),
        filename: hd.file + '-machines-' + this.isoDate(new Date()),
        sections: [{ type: 'table', columns: ['Machine', 'Runs', 'Passed', 'Failed', 'Pass rate', 'Avg time', 'Last result', 'Last run'],
          rows: rows.map(m => [m.vm, String(m.n), String(m.ok), String(m.fail), this.lhPassRate(m), m.avg ? this.fmtDuration(m.avg) : '–',
                               { v: this.labAllWord(m.last), tone: this.labAllTone(m.last) }, this.fmtDate(new Date(m.lastT))]) }]
      };
    },
    lhSessDoc() {
      const l = this.labHist.lab, rows = this.lhSessRows(), q = (this.tbl.labSess.q || '').trim(), hd = this.lhDocHead();
      return {
        kind: 'Lab verifications', title: l.Name + ' — verifications',
        subtitle: this.plural(rows.length, 'verification') + ' · ' + hd.sub + (q ? ' · matching "' + q + '"' : '') + (this.labHist.sf !== 'all' ? ' · ' + this.labAllWord(this.labHist.sf).toLowerCase() + ' only' : '') + (this.labHist.win ? ' · ' + this.labHist.win.label : ''),
        filename: hd.file + '-verifications-' + this.isoDate(new Date()),
        sections: [{ type: 'table', columns: ['When', 'Machine', 'Result', 'Duration', 'Error'],
          rows: rows.map(x => [this.fmtDate(x.Start), x.Vm, { v: this.labAllWord(x.Result), tone: this.labAllTone(x.Result) },
                               x.Dur ? this.fmtDuration(x.Dur) : '–', x.Result === 'Success' ? '' : (x.Err || '')]) }]
      };
    },
    async lhExport(kind) {
      const t = this.labHist.tab;
      if (!this.labHist.calc) return;
      if (kind === 'csv') {
        if (t === 'machines') {
          const out = [['Machine', 'Runs', 'Passed', 'Failed', 'Pass rate (%)', 'Avg time (s)', 'Last result', 'Last run (local time)']];
          for (const m of this.lhMachRows()) out.push([m.vm, m.n, m.ok, m.fail, m.rate === null ? '' : m.rate, m.avg || '', this.labAllWord(m.last), this.csvDate(m.lastT)]);
          this.downloadCsv(this.lhDocHead().file + '-machines-' + this.isoDate(new Date()), out);
        } else {
          const out = [['When (local time)', 'Machine', 'Result', 'Duration (s)', 'Error']];
          for (const x of (t === 'runs' ? this.lhSessRows() : this.labHist.calc.sess.slice().sort((a, b) => b.t0 - a.t0)))
            out.push([this.csvDate(x.Start), x.Vm, this.labAllWord(x.Result), x.Dur || '', x.Result === 'Success' ? '' : (x.Err || '')]);
          this.downloadCsv(this.lhDocHead().file + '-verifications-' + this.isoDate(new Date()), out);
        }
        return;
      }
      const doc = t === 'machines' ? this.lhMachDoc() : t === 'runs' ? this.lhSessDoc() : this.labHistDoc();
      if (!doc) return;
      if (kind === 'pdf') await this.exportDocPdf(doc); else this.openMailDlg(doc);
    },

    labHistCalc(d, l) {
      const S = (d.Sessions || []).map(s => {
        const t0 = Date.parse(s.Start);
        const t1 = s.End ? Date.parse(s.End) : t0 + (s.Dur || 0) * 1000;
        return Object.assign({}, s, { t0, t1: Math.max(t1, t0 + 60000) });
      }).filter(s => !isNaN(s.t0));
      const from = Date.parse(d.FromUtc), to = Date.now();
      // Tries that infrastructure kept from being a verdict: the lab was busy
      // with them (host load, busy hours), but they say nothing about the
      // machines and stay out of every rate and count below.
      const R = S.filter(s => s.Result !== 'NotVerified');
      const nv = S.length - R.length;
      const count = k => R.filter(s => s.Result === k).length;
      const ok = count('Success'), warn = count('Warning'), fail = count('Failed');
      const timed = R.filter(s => s.Dur > 0);
      const avgSec = timed.length ? Math.round(timed.reduce((a, s) => a + s.Dur, 0) / timed.length) : null;

      // Time the lab was actually occupied: overlapping sessions merged.
      const busy = [];
      for (const s of S.slice().sort((a, b) => a.t0 - b.t0)) {
        const last = busy[busy.length - 1];
        if (last && s.t0 <= last[1]) last[1] = Math.max(last[1], s.t1); else busy.push([s.t0, s.t1]);
      }
      const busyMs = busy.reduce((a, b) => a + (b[1] - b[0]), 0);

      // The largest machine it has had to hold, against the limits set here.
      let big = null;
      for (const s of R) {
        if (!s.MemMib && !s.Vcpu) continue;
        if (!big || (s.MemMib || 0) > (big.MemMib || 0) || ((s.MemMib || 0) === (big.MemMib || 0) && (s.Vcpu || 0) > (big.Vcpu || 0))) big = s;
      }

      return {
        n: R.length, ok, warn, fail, nv,
        passPct: R.length ? Math.round((ok + warn) / R.length * 100) : null,
        avgSec, busyMs, busyPct: Math.round(busyMs / Math.max(1, to - from) * 1000) / 10,
        big: big ? { vm: big.Vm, vcpu: big.Vcpu, mem: big.MemMib } : null,
        limit: { vcpu: l.BudgetVcpu, mem: l.BudgetMemoryMib },
        host: this.labHostView(d, busy, from, to, S),
        cache: this.labCacheView(d, l, from, to),
        volume: this.labVolumeView(S, d.Days, from, to),
        causes: this.labCauses(R),
        blocked: this.labBlocked(S),
        heat: null,
        machines: this.labMachines(R),
        // Every try in the period, lab problems included, for the Verifications tab.
        sess: S.map(s => ({ key: s.RunId + ':' + s.VmId + ':' + s.t0, t0: s.t0, Start: s.Start, Vm: s.Vm, VmId: s.VmId, RunId: s.RunId, Result: s.Result,
                            Dur: s.Dur, Err: s.Err, Hb: s.Hb, Ping: s.Ping, App: s.App, Disk: s.Disk, Vcpu: s.Vcpu, MemMib: s.MemMib }))
      };
    },

    _esc(s) { return String(s == null ? '' : s).replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]); },
    _shortDay(t) { const d = new Date(t), p = n => String(n).padStart(2, '0'); return p(d.getDate()) + '/' + p(d.getMonth() + 1); },
    _hhmm(t) { const d = new Date(t), p = n => String(n).padStart(2, '0'); return p(d.getHours()) + ':' + p(d.getMinutes()); },
    _gib(mib) { if (!mib) return '?'; const g = mib / 1024; return (g >= 10 ? Math.round(g) : Math.round(g * 10) / 10) + ' GiB'; },

    // Hover for the history charts: every point, bar or cell carries its
    // own text in data-tip (and data-x, in chart units, for a guide line),
    // and one handler per chart turns that into a card beside the pointer --
    // at once, rather than the browser's own title that takes a second to
    // appear and cannot be styled.
    lhTip(e, k) {
      const el = e.target && e.target.closest ? e.target.closest('[data-tip]') : null;
      if (!el) { this.labHist.tip = null; return; }
      const box = e.currentTarget.getBoundingClientRect();
      const left = e.clientX - box.left, top = e.clientY - box.top;
      const gx = el.dataset.x ? parseFloat(el.dataset.x) / 720 * box.width : null;
      this.labHist.tip = { k, lines: el.dataset.tip.split('\n'), left, top, gx, flip: left > box.width - 230 };
    },
    _tip(s) { return ' data-tip="' + this._esc(s) + '"'; },

    // A 0-100 % time chart (the cache). Gridlines at 0, 50 and 100, dates
    // along the bottom, and hover on every point.
    labTimeSvg(o) {
      const W = 720, H = o.h || 170, L = 40, R = 12, T = 12, B = 26;
      const iw = W - L - R, ih = H - T - B, span = Math.max(1, o.to - o.from);
      const x = t => L + (t - o.from) / span * iw;
      const y = v => T + ih - Math.max(0, Math.min(100, v)) / 100 * ih;
      const f = n => n.toFixed(1);
      let g = '';
      for (const v of [0, 50, 100]) {
        g += '<line class="lc-grid" x1="' + L + '" x2="' + (W - R) + '" y1="' + f(y(v)) + '" y2="' + f(y(v)) + '"/>' +
             '<text class="lc-yl" x="' + (L - 7) + '" y="' + f(y(v) + 3.5) + '">' + v + '%</text>';
      }
      g += this._xAxis(o.from, o.to, o.days, x, H - 7);
      let ln = '';
      for (const s of o.series) ln += this._line(s, x, y, o.gap, T + ih);
      let hv = '';
      if (o.hover && o.hover.length) {
        const w = Math.max(3, iw * (o.step || span / o.hover.length) / span);
        for (const h of o.hover) hv += '<rect class="lc-hit" x="' + f(x(h.t) - w / 2) + '" y="' + T + '" width="' + f(w) + '" height="' + ih + '" data-x="' + f(x(h.t)) + '"' + this._tip(h.tip) + '/>';
      }
      return '<svg class="lc" viewBox="0 0 ' + W + ' ' + H + '" role="img" aria-label="' + this._esc(o.label || '') + '">' + g + ln + (o.extra ? o.extra(x, y) : '') + hv + '</svg>';
    },
    _xAxis(from, to, days, x, yy) {
      const nt = 6, span = to - from;
      let g = '';
      for (let i = 0; i <= nt; i++) {
        const t = from + span * i / nt;
        const lab = days <= 1 ? this._hhmm(t) : days <= 7 ? new Date(t).toLocaleString('en-US', { weekday: 'short' }) + ' ' + this._shortDay(t) : this._shortDay(t);
        g += '<text class="lc-xl" x="' + x(t).toFixed(1) + '" y="' + yy + '" text-anchor="' + (i === 0 ? 'start' : i === nt ? 'end' : 'middle') + '">' + lab + '</text>';
      }
      return g;
    },
    // One series as a line (and an area under it), split where readings are
    // missing so a gap shows as a gap, not a straight line across hours
    // nobody measured.
    _line(s, x, y, gapMs, base) {
      const f = n => n.toFixed(1);
      const segs = []; let cur = [], prev = null;
      for (const p of s.pts) {
        if (p[1] == null || isNaN(p[1])) { if (cur.length) segs.push(cur); cur = []; prev = null; continue; }
        if (prev !== null && p[0] - prev > gapMs && cur.length) { segs.push(cur); cur = []; }
        cur.push([x(p[0]), y(p[1])]); prev = p[0];
      }
      if (cur.length) segs.push(cur);
      let out = '', d = '';
      for (const sg of segs) {
        const line = sg.map((q, i) => (i ? 'L' : 'M') + f(q[0]) + ' ' + f(q[1])).join(' ');
        if (s.area && sg.length > 1) out += '<path class="' + s.cls + '-area" d="' + line + ' L' + f(sg[sg.length - 1][0]) + ' ' + f(base) + ' L' + f(sg[0][0]) + ' ' + f(base) + ' Z"/>';
        d += line + ' ';
      }
      return out + (d ? '<path class="' + s.cls + '" d="' + d + '"/>' : '');
    },

    // Host load: CPU and memory as two lanes over one time axis, rather than
    // two lines crossing each other in one box. The stretches when machines
    // were under test are shaded across both, and each lane says where it
    // stands now at its right-hand end.
    labHostView(d, busy, from, to, S) {
      const H = d.Host || {};
      if (!H.Known) return { state: 'unknown' };
      const pts = (d.HostSeries || []).map(p => ({ t: Date.parse(p.T), cpu: p.Cpu, cpuMax: p.CpuMax, mem: p.Mem, memMax: p.MemMax }));
      if (!pts.length) return { state: 'empty', now: H };
      const step = (d.BucketSec || 3600) * 1000;
      const vals = k => pts.map(p => p[k]).filter(v => v != null);
      const mean = a => a.length ? Math.round(a.reduce((s, v) => s + v, 0) / a.length) : null;
      let peak = null, memPeak = null;
      for (const p of pts) {
        if (p.cpuMax != null && (!peak || p.cpuMax > peak.v)) peak = { t: p.t, v: p.cpuMax };
        if (p.memMax != null && (!memPeak || p.memMax > memPeak.v)) memPeak = { t: p.t, v: p.memMax };
      }
      const avgCpu = mean(vals('cpu')), avgMem = mean(vals('mem'));
      const under = t => S.filter(s => s.t1 > t && s.t0 < t + step);
      const inBusy = t => busy.some(([a, z]) => t + step > a && t < z);
      const during = pts.filter(p => p.cpu != null && inBusy(p.t)).map(p => p.cpu), outside = pts.filter(p => p.cpu != null && !inBusy(p.t)).map(p => p.cpu);

      // The takeaway, in words, before any chart.
      const pk = peak ? Math.round(peak.v) : 0;
      const head = pk < 60 ? 'Plenty of headroom. CPU averaged ' + avgCpu + '% and never went above ' + pk + '%.'
                 : pk < 85 ? 'Busy at times. CPU averaged ' + avgCpu + '% and peaked at ' + pk + '% on ' + this.fmtDate(new Date(peak.t)) + '.'
                 : 'Runs hot. CPU reached ' + pk + '% on ' + this.fmtDate(new Date(peak.t)) + '; machines verified then may boot slowly.';
      let note = '';
      if (during.length >= 3 && outside.length) {
        const a = mean(during), b = mean(outside);
        note = Math.abs(a - b) < 3 ? 'Verification barely registers: ' + a + '% CPU while machines were under test, ' + b + '% otherwise.'
             : a > b ? 'Verification adds load: ' + a + '% CPU while machines were under test, against ' + b + '% otherwise.'
             : 'Other workloads drive this host: ' + a + '% CPU while machines were under test, against ' + b + '% otherwise.';
      }
      if (memPeak && memPeak.v >= 90) note += (note ? ' ' : '') + 'Memory reached ' + Math.round(memPeak.v) + '% on ' + this.fmtDate(new Date(memPeak.t)) + '.';

      // Two lanes, one axis.
      const W = 720, L = 40, R = 58, lane = 88, gapY = 30, T = 8, iw = W - L - R, span = Math.max(1, to - from);
      const Hh = T + lane * 2 + gapY + 26;
      const x = t => L + (t - from) / span * iw;
      const f = n => n.toFixed(1);
      let g = '';
      // shaded verification stretches, across both lanes
      for (const [a, z] of busy) {
        if (z < from) continue;
        const xa = x(Math.max(a, from)), xz = x(Math.min(z, to));
        g += '<rect class="lc-band" x="' + f(xa) + '" y="' + T + '" width="' + f(Math.max(1.5, xz - xa)) + '" height="' + (lane * 2 + gapY) + '"/>';
      }
      const laneSvg = (top, key, cls, label, nowV) => {
        const y = v => top + lane - Math.max(0, Math.min(100, v)) / 100 * lane;
        let s = '';
        for (const v of [0, 50, 100]) s += '<line class="lc-grid" x1="' + L + '" x2="' + (W - R) + '" y1="' + f(y(v)) + '" y2="' + f(y(v)) + '"/>' +
                                          '<text class="lc-yl" x="' + (L - 7) + '" y="' + f(y(v) + 3.5) + '">' + v + '%</text>';
        s += this._line({ cls, area: true, pts: pts.map(p => [p.t + step / 2, p[key]]) }, x, y, step * 3, top + lane);
        s += '<text class="lc-lane" x="' + (L + 6) + '" y="' + (top + 12) + '">' + label + '</text>';
        if (nowV != null) s += '<text class="lc-now ' + cls + '-t" x="' + (W - R + 8) + '" y="' + f(y(nowV) + 4) + '">' + Math.round(nowV) + '%</text>';
        return s;
      };
      g += laneSvg(T, 'cpu', 'lc-cpu', 'CPU', H.CpuPct);
      g += laneSvg(T + lane + gapY, 'mem', 'lc-mem', 'Memory', H.MemPct);
      if (peak) {
        const py = T + lane - Math.min(100, peak.v) / 100 * lane;
        g += '<circle class="lc-peak" cx="' + f(x(peak.t + step / 2)) + '" cy="' + f(py) + '" r="3.5"/>';
      }
      g += this._xAxis(from, to, d.Days, x, Hh - 7);
      // hover strips
      const w = Math.max(3, iw * step / span);
      for (const p of pts) {
        const on = under(p.t);
        const when = d.Days <= 1 ? this._hhmm(p.t) + '–' + this._hhmm(p.t + step)
                   : step < 86400000 ? this.fmtDay(new Date(p.t)) + ' ' + this._hhmm(p.t) + '–' + this._hhmm(p.t + step)
                   : this.fmtDay(new Date(p.t));
        const tip = when +
          '\nCPU ' + (p.cpu == null ? '—' : Math.round(p.cpu) + '%') + (p.cpuMax != null && Math.round(p.cpuMax) > Math.round(p.cpu) ? ' (peak ' + Math.round(p.cpuMax) + '%)' : '') +
          '\nMemory ' + (p.mem == null ? '—' : Math.round(p.mem) + '%') +
          (on.length ? '\nUnder test: ' + [...new Set(on.map(s => s.Vm))].slice(0, 4).join(', ') + (new Set(on.map(s => s.Vm)).size > 4 ? '…' : '') : '');
        g += '<rect class="lc-hit" x="' + f(x(p.t + step / 2) - w / 2) + '" y="' + T + '" width="' + f(w) + '" height="' + (lane * 2 + gapY) + '" data-x="' + f(x(p.t + step / 2)) + '"' + this._tip(tip) + '/>';
      }
      const svg = '<svg class="lc" viewBox="0 0 ' + W + ' ' + Hh + '" role="img" aria-label="Host CPU and memory use">' + g + '</svg>';
      return { state: 'ok', svg, head, note, now: H, avgCpu, avgMem, peak, memPeak };
    },

    // Cache: a gauge while there are only a few readings (a chart of one
    // point says nothing), the chart and a forecast once there is a trend.
    labCacheView(d, l, from, to) {
      const pts = (d.Cache || []).filter(c => c.Cap > 0).map(c => ({ t: Date.parse(c.T), free: c.Free, cap: c.Cap, used: (c.Cap - c.Free) / c.Cap * 100 }));
      if (!pts.length) return { state: 'empty' };
      const last = pts[pts.length - 1], since = pts[0].t;
      const spanDays = (last.t - since) / 86400000;
      const reserve = last.free * (l.CacheReservePct || 0) / 100;
      const gauge = {
        used: Math.round(last.used), reserve: Math.round(reserve / last.cap * 100),
        usable: Math.max(0, 100 - Math.round(last.used) - Math.round(reserve / last.cap * 100)),
        usedB: last.cap - last.free, reserveB: reserve, usableB: Math.max(0, last.free - reserve), cap: last.cap
      };
      const freePct = Math.round(100 - last.used);
      let head, tone = '', fullIn = null;
      if (pts.length >= 3 && spanDays >= 2) {
        const n = pts.length, mx = pts.reduce((a, p) => a + p.t, 0) / n, my = pts.reduce((a, p) => a + p.free, 0) / n;
        let num = 0, den = 0;
        for (const p of pts) { num += (p.t - mx) * (p.free - my); den += (p.t - mx) * (p.t - mx); }
        const perDay = (den ? num / den : 0) * 86400000;
        if (perDay < -(last.cap * 0.001)) {
          const days = Math.round(last.free / -perDay); fullIn = days;
          head = 'Filling up: at the current rate the datastore is full in about ' + this.plural(days, 'day') + ' (' + this.fmtDay(new Date(Date.now() + days * 86400000)) + '), losing ' + this.bytes(-perDay) + ' a day.';
          tone = days < 30 ? 'crit' : days < 90 ? 'warn' : '';
        } else {
          head = 'Steady. ' + freePct + '% free, and free space is not shrinking over the period.';
        }
      } else {
        head = freePct < 15 ? 'Nearly full: only ' + freePct + '% of the datastore is free.' : freePct + '% of the datastore is free.';
        tone = freePct < 15 ? 'crit' : freePct < 30 ? 'warn' : '';
      }
      const trend = pts.length >= 3 && spanDays >= 1;
      const svg = trend ? this.labTimeSvg({
        from, to, days: d.Days, gap: 86400000 * 2, h: 140, label: 'Cache datastore used',
        series: [{ cls: 'lc-used', pts: pts.map(p => [p.t, p.used]), area: true }],
        hover: pts.map(p => ({ t: p.t, tip: this.fmtDate(new Date(p.t)) + '\n' + this.bytes(p.free) + ' free of ' + this.bytes(p.cap) + '\n' + Math.round(p.used) + '% used' })),
        step: Math.max(3600000, (to - from) / Math.max(1, pts.length)),
        extra: (x, y) => '<line class="lc-limit" x1="40" x2="708" y1="' + y(85).toFixed(1) + '" y2="' + y(85).toFixed(1) + '"/>' +
                         '<text class="lc-limit-l" x="706" y="' + (y(85) - 5).toFixed(1) + '" text-anchor="end">only 15% free above this line</text>'
      }) : '';
      return { state: 'ok', svg, trend, head, tone, gauge, free: last.free, cap: last.cap, usedPct: Math.round(last.used), fullIn, freePct,
               since: this.fmtDate(new Date(since)) };
    },

    // Verifications per hour (a day), day (a month), week (a quarter) or month (a year).
    labVolumeView(S, days, from, to) {
      const unit = days <= 2 ? 'hour' : days <= 31 ? 'day' : days <= 120 ? 'week' : 'month';
      const key = t => {
        const d = new Date(t);
        if (unit === 'hour') { d.setMinutes(0, 0, 0); return d.getTime(); }
        d.setHours(0, 0, 0, 0);
        if (unit === 'week') d.setDate(d.getDate() - ((d.getDay() + 6) % 7));
        if (unit === 'month') d.setDate(1);
        return d.getTime();
      };
      const buckets = new Map();
      for (let t = key(from); t <= to; ) {
        buckets.set(t, { t, ok: 0, warn: 0, fail: 0, nv: 0 });
        const d = new Date(t);
        if (unit === 'hour') d.setHours(d.getHours() + 1); else if (unit === 'day') d.setDate(d.getDate() + 1); else if (unit === 'week') d.setDate(d.getDate() + 7); else d.setMonth(d.getMonth() + 1);
        t = d.getTime();
      }
      for (const s of S) {
        const b = buckets.get(key(s.t0)); if (!b) continue;
        if (s.Result === 'Success') b.ok++; else if (s.Result === 'Warning') b.warn++; else if (s.Result === 'NotVerified') b.nv++; else b.fail++;
      }
      const arr = [...buckets.values()];
      const name = b => unit === 'hour' ? this.fmtDay(new Date(b.t)) + ' ' + this._hhmm(b.t) + '–' + this._hhmm(b.t + 3600000)
                     : unit === 'day' ? new Date(b.t).toLocaleString('en-US', { weekday: 'long' }) + ' ' + this.fmtDay(new Date(b.t))
                     : unit === 'week' ? 'Week of ' + this.fmtDay(new Date(b.t))
                     : new Date(b.t).toLocaleString('en-US', { month: 'long', year: 'numeric' });
      let best = null;
      for (const b of arr) { const n = b.ok + b.warn + b.fail; if (n && (!best || n > best.n)) best = { b, n }; }
      const max = Math.max(1, ...arr.map(b => b.ok + b.warn + b.fail + b.nv));
      const W = 720, H = 150, L = 12, R = 12, T = 18, B = 24, iw = W - L - R, ih = H - T - B;
      const bw = iw / arr.length, gap = Math.max(Math.min(4, bw * 0.25), bw - 44);
      const everyN = Math.ceil(arr.length / 10);
      let g = '<line class="lc-grid" x1="' + L + '" x2="' + (W - R) + '" y1="' + (T + ih) + '" y2="' + (T + ih) + '"/>';
      arr.forEach((b, i) => {
        const x0 = L + i * bw + gap / 2, w = Math.max(1, bw - gap);
        let yy = T + ih;
        const tot = b.ok + b.warn + b.fail;
        for (const [k, c] of [['ok', 'ok'], ['warn', 'warn'], ['fail', 'crit'], ['nv', 'nv']]) {
          if (!b[k]) continue;
          const h = b[k] / max * ih;
          yy -= h;
          g += '<rect class="lv-' + c + '" x="' + x0.toFixed(1) + '" y="' + yy.toFixed(1) + '" width="' + w.toFixed(1) + '" height="' + h.toFixed(1) + '"/>';
        }
        if (tot && bw >= 14) g += '<text class="lv-n" x="' + (x0 + w / 2).toFixed(1) + '" y="' + (yy - 4).toFixed(1) + '" text-anchor="middle">' + tot + '</text>';
        if (i % everyN === 0) {
          const lab = unit === 'month' ? new Date(b.t).toLocaleString('en-US', { month: 'short' }) : unit === 'hour' ? this._hhmm(b.t) : this._shortDay(b.t);
          g += '<text class="lc-xl" x="' + (x0 + w / 2).toFixed(1) + '" y="' + (H - 7) + '" text-anchor="middle">' + lab + '</text>';
        }
        const tip = name(b) + '\n' + (tot ? tot + ' verified' + '\n' + b.ok + ' passed' + (b.warn ? ' · ' + b.warn + ' warning' : '') + (b.fail ? ' · ' + b.fail + ' failed' : '') : 'Nothing verified') +
                    (b.nv ? '\n' + b.nv + ' not verified (infrastructure)' : '');
        const has = tot + b.nv > 0, t1 = i + 1 < arr.length ? arr[i + 1].t : b.t + (unit === 'hour' ? 3600000 : 86400000 * (unit === 'week' ? 7 : unit === 'month' ? 31 : 1));
        g += '<rect class="lc-hit' + (has ? ' lc-link' : '') + '" x="' + (L + i * bw).toFixed(1) + '" y="' + T + '" width="' + bw.toFixed(1) + '" height="' + ih + '"' +
             this._tip(tip + (has ? '\nClick to list them' : '')) + (has ? ' data-t0="' + b.t + '" data-t1="' + t1 + '" data-lbl="' + this._esc(name(b)) + '"' : '') + '/>';
      });
      const V = S.filter(s => s.Result !== 'NotVerified');
      const ok = V.filter(s => s.Result !== 'Failed').length;
      const head = V.length ? V.length + ' verified, ' + ok + ' passed (' + Math.round(ok / V.length * 100) + '%).' +
                   (best && arr.length > 1 ? ' Busiest ' + unit + ': ' + (unit === 'hour' ? this._hhmm(best.b.t) : unit === 'month' ? new Date(best.b.t).toLocaleString('en-US', { month: 'long' }) : this.fmtDay(new Date(best.b.t))) + ', with ' + best.n + '.' : '')
                 : '';
      return { unit, head, svg: '<svg class="lc" viewBox="0 0 ' + W + ' ' + H + '" role="img" aria-label="Verifications per ' + unit + '">' + g + '</svg>' };
    },

    // Why machines failed here, most common first, with what to look at for
    // the leading cause. A lab whose failures are mostly ping is a lab with a
    // network problem, not a set of broken machines.
    labCauseOf(s) {
      const e = String(s.Err || '');
      if (/allotted time/i.test(e)) return 'boot';
      if (/^publishing|gateway server|repository.*unavailable|unavailable/i.test(e)) return 'mount';
      if (/domain controller/i.test(e)) return 'dc';
      if (/time limit/i.test(e)) return 'limit';
      if (s.Hb === 'Failed') return 'heartbeat';
      if (s.Ping === 'Failed') return 'ping';
      if (s.App === 'Failed') return 'app';
      if (s.Disk === 'Failed') return 'disk';
      // Ended with no error and no test ever started: the session was
      // stopped from outside before it got that far.
      if (!e && (!s.Hb || s.Hb === 'NotRunning') && (!s.Ping || s.Ping === 'NotRunning' || s.Ping === 'Disabled')) return 'stopped';
      return 'other';
    },
    labCauses(S) {
      const info = {
        boot:      ['Did not boot in time', 'The guest did not finish booting within the Max boot time. A slow guest, or a host busy at the time, are the usual reasons.'],
        mount:     ['Backup could not be mounted', 'The lab could not reach the backup: the repository or its gateway server was unavailable when the machine was published.'],
        dc:        ['Domain controller restore refused', 'Veeam will not restore a domain controller from a crash-consistent backup. Enable application-aware processing on its backup job.'],
        limit:     ['Stopped at the time limit', 'The machine outlived the per-machine time limit and was stopped so the rest of the run could go on.'],
        heartbeat: ['No heartbeat', 'VMware Tools did not report from inside the lab. Check that the machine has VMware Tools installed and running.'],
        ping:      ['Ping failed', 'When ping fails in one lab and not in others, look at this lab’s isolated network and masquerade settings before the machines.'],
        app:       ['Application test failed', 'The application test ran and did not pass. The machine’s record shows the test that failed.'],
        disk:      ['Disk integrity failed', 'The backup file failed its checksum check. Run a health check on the backup job.'],
        stopped:   ['Ended before any test ran', 'Veeam ended the session before the first test started and gave no reason. A run stopped by hand ends its sessions this way; otherwise the SureBackup job’s session log in the Veeam console has the detail.'],
        other:     ['Other', 'See the failed machines’ records for the error Veeam reported.']
      };
      const failed = S.filter(s => s.Result === 'Failed');
      const m = new Map();
      for (const s of failed) {
        const k = this.labCauseOf(s);
        if (!m.has(k)) m.set(k, { k, n: 0, vms: new Set(), ids: new Map(), sample: '' });
        const c = m.get(k); c.n++; c.vms.add(s.Vm); c.ids.set(s.VmId, s.Vm); if (!c.sample && s.Err) c.sample = s.Err;
      }
      const rows = [...m.values()].sort((a, b) => b.n - a.n).map(c => ({
        k: c.k, label: info[c.k][0], n: c.n, pct: Math.round(c.n / failed.length * 100),
        vms: [...c.vms].slice(0, 6).join(', ') + (c.vms.size > 6 ? ' and ' + (c.vms.size - 6) + ' more' : ''),
        // The same machines as links; the sentence above stays for the PDF.
        links: [...c.ids].slice(0, 6).map(([id, vm]) => ({ id, vm })), more: Math.max(0, c.ids.size - 6),
        title: c.sample
      }));
      const head = !rows.length ? '' : rows[0].pct >= 50 ? 'Mostly one cause: ' + rows[0].label.toLowerCase() + ' (' + rows[0].pct + '% of the failures).'
                 : 'The leading cause is ' + rows[0].label.toLowerCase() + ' (' + rows[0].pct + '%), then ' + (rows[1] ? rows[1].label.toLowerCase() + ' (' + rows[1].pct + '%)' : 'nothing else') + '.';
      return { total: failed.length, rows, head, hint: rows.length ? info[rows[0].k][1] : '' };
    },

    // Tries that infrastructure kept from being a verdict, grouped by the
    // first part of Veeam's message -- the repository, the lab, the space.
    labBlocked(S) {
      const b = S.filter(s => s.Result === 'NotVerified');
      if (!b.length) return { total: 0, rows: [] };
      const reason = e => {
        const t = String(e || '');
        if (/gateway server .+ is unavailable|Data Domain|repository/i.test(t)) return 'Repository or its gateway unreachable';
        if (/space/i.test(t)) return 'Out of space in the lab';
        if (/mount server|antivirus/i.test(t)) return 'VBR setting missing';
        if (/no objects to process/i.test(t)) return 'SureBackup job had nothing to process';
        if (/^Publishing/i.test(t)) return 'Backup could not be mounted';
        return 'Other infrastructure problem';
      };
      const m = new Map();
      for (const s of b) {
        const k = reason(s.Err);
        if (!m.has(k)) m.set(k, { label: k, n: 0, vms: new Set(), last: 0, sample: s.Err });
        const r = m.get(k); r.n++; r.vms.add(s.Vm); r.last = Math.max(r.last, s.t0);
      }
      return {
        total: b.length,
        rows: [...m.values()].sort((a, z) => z.n - a.n).map(r => ({ label: r.label, n: r.n, vms: [...r.vms].join(', '), last: this.fmtDate(new Date(r.last)), title: r.sample }))
      };
    },


    labMachines(S) {
      const m = new Map();
      for (const s of S) {
        if (!m.has(s.VmId)) m.set(s.VmId, { id: s.VmId, vm: s.Vm, n: 0, fail: 0, dur: 0, timed: 0 });
        const r = m.get(s.VmId); r.n++;
        if (s.Result === 'Failed') r.fail++;
        if (s.Dur > 0) { r.dur += s.Dur; r.timed++; }
      }
      for (const sx of S) { const r = m.get(sx.VmId); if (sx.Result === 'Success' || sx.Result === 'Warning') r.ok = (r.ok || 0) + 1; if (!r.lastT || sx.t0 > r.lastT) { r.lastT = sx.t0; r.last = sx.Result; r.lastAt = this.fmtDate(new Date(sx.t0)); r.lastRun = sx.RunId; } }
      const all = [...m.values()];
      const rows = all.map(r => ({ id: r.id, vm: r.vm, n: r.n, ok: r.ok || 0, fail: r.fail, rate: r.n ? Math.round((r.ok || 0) / r.n * 100) : null,
                                   avg: r.timed ? Math.round(r.dur / r.timed) : null, last: r.last, lastAt: r.lastAt, lastT: r.lastT, lastRun: r.lastRun }))
        .sort((a, b) => b.fail - a.fail || b.n - a.n || String(a.vm).localeCompare(String(b.vm)));
      const slowest = all.filter(r => r.timed).map(r => Object.assign(r, { avg: Math.round(r.dur / r.timed) })).sort((a, b) => b.avg - a.avg).slice(0, 5);
      const failing = all.filter(r => r.fail).sort((a, b) => b.fail - a.fail || b.fail / b.n - a.fail / a.n).slice(0, 5);
      const maxAvg = slowest.length ? slowest[0].avg : 1;
      slowest.forEach(r => { r.pct = Math.max(4, Math.round(r.avg / maxAvg * 100)); });
      return { slowest, failing, rows, distinct: all.length };
    },
    labHostNowTitle(l) {
      return (l.HostCpuModel ? l.HostCpuModel + '\n' : '') + (l.HostCores ? l.HostCores + ' cores' : '') + (l.HostMemMib ? ' · ' + this._gib(l.HostMemMib) + ' memory' : '') +
             (l.HostStatsUtc ? '\nRead from vCenter ' + this.labAgo(l.HostStatsUtc) : '');
    },
    labLoadTone(p) { return p == null ? '' : p >= 90 ? 'crit' : p >= 75 ? 'warn' : 'ok'; },

    // Where a lab's per-machine limit comes from, in one sentence for its Limits panel.
    labSizingText(l) {
      const gb = m => Math.round(m / 1024).toLocaleString('en-GB') + ' GB';
      const now = 'Up to ' + l.BudgetVcpu + ' vCPU and ' + gb(l.BudgetMemoryMib) + ' per machine';
      if (l.SizingSource === 'host') {
        const from = 'host ' + (l.EsxiHost || '') +
          (l.HostThreads ? ', ' + l.HostThreads + ' logical CPUs' : '') +
          (l.HostMemMib ? ', ' + gb(l.HostMemMib) + ' at ' + l.HostMemCeilingPct + '%' : '');
        const capped = (l.CapVcpu && l.CapVcpu < (l.AutoVcpu || 1e9)) || (l.CapMemoryMib && l.CapMemoryMib < (l.AutoMemoryMib || 1e12));
        const pool = (l.Pool && l.Pool.Narrows) ? ', narrowed by resource pool ' + l.Pool.Name + ' (' + gb(l.Pool.MemMaxMib) + ' at most)' : '';
        return now + ': sized from ' + from + pool + (capped ? ', narrowed by your limit' : '') +
          '. Each machine is also checked against the host’s free memory just before it starts.';
      }
      if (l.SizingSource === 'cap') return now + ': your limit. The host has not been measured yet, so nothing is checked against it.';
      return now + ': fixed defaults, because the host has not been measured yet (that needs vCenter 8.0 Update 1 or later).';
    },
    // The same, as the one line under the lab's settings; the sentence above
    // is its tooltip.
    labSizingShort(l) {
      const gb = m => Math.round(m / 1024).toLocaleString('en-GB') + ' GB';
      const from = { host: 'sized from the host', cap: 'your limit' }[l.SizingSource] || 'defaults, host not measured';
      return 'Now: up to ' + l.BudgetVcpu + ' vCPU and ' + gb(l.BudgetMemoryMib) + ' per machine · ' + from;
    },
    // The pool's five settings as three lines: memory, CPU, shares.
    labPoolBrief(l) {
      const p = l.Pool; if (!p || !p.Known) return [];
      const gb = m => (m / 1024).toLocaleString('en-GB', { maximumFractionDigits: 1 }) + ' GB';
      const ghz = m => (m / 1000).toLocaleString('en-GB', { maximumFractionDigits: 1 }) + ' GHz';
      const line = (lim, res, exp, unit) =>
        (lim == null ? 'no limit' : unit(lim) + ' limit') + ' · ' +
        (res > 0 ? unit(res) + ' reserved' + (exp ? '' : ', fixed') : 'no reservation');
      return [
        { k: 'Memory', v: line(p.MemLimitMib, p.MemReservationMib, p.MemExpandable, gb),
          warn: p.MemLimitMib != null || (!p.MemExpandable && p.MemReservationMib > 0),
          why: 'Limit: the most all machines in the lab may use together; past it they are swapped and slow. A fixed reservation refuses a machine once it is used up.' },
        { k: 'CPU', v: line(p.CpuLimitMhz, p.CpuReservationMhz, p.CpuExpandable, ghz),
          warn: p.CpuLimitMhz != null || (!p.CpuExpandable && p.CpuReservationMhz > 0),
          why: 'Limit: the most CPU all machines may use together; a limit slows every boot.' },
        { k: 'Shares', v: 'memory ' + (p.MemShares || '?') + ' · CPU ' + (p.CpuShares || '?'),
          warn: p.MemShares === 'low' || p.CpuShares === 'low',
          why: 'Priority when the host runs short. Low means the lab gives way first.' }
      ];
    },
    // A lab's resource pool, in words. Veeam creates it with no limit, no
    // reservation (expandable) and Normal shares; anything else is named.
    labPoolFlags(l) {
      const p = l.Pool; if (!p || !p.Known) return [];
      const f = [];
      if (p.MemLimitMib != null) f.push((p.MemLimitMib / 1024).toLocaleString('en-GB', { maximumFractionDigits: 1 }) + ' GB memory limit');
      if (p.CpuLimitMhz != null) f.push((p.CpuLimitMhz / 1000).toLocaleString('en-GB', { maximumFractionDigits: 1 }) + ' GHz CPU limit');
      if ((!p.MemExpandable && p.MemReservationMib > 0) || (!p.CpuExpandable && p.CpuReservationMhz > 0)) f.push('fixed reservation');
      if (p.MemShares === 'low' || p.CpuShares === 'low') f.push('Low shares');
      return f;
    },
    labPoolTone(l) { return this.labPoolFlags(l).length ? 'warn' : 'ok'; },
    // The spec sheet's line under the pool name: its limits, or that it has none.
    labPoolSub(l) {
      const p = l.Pool; if (!p || !p.Name) return '';
      if (!p.Known) return 'Not read yet';
      const f = this.labPoolFlags(l);
      return f.length ? f.join(' · ') : 'No limits';
    },
    // NOT_RESPONDING -> Not responding
    esxiStateText(s) { const t = String(s || '').replace(/_/g, ' ').toLowerCase(); return t.charAt(0).toUpperCase() + t.slice(1); },
    // One line per setting, for the resource pool tag's tooltip.
    labPoolRows(l) {
      const p = l.Pool; if (!p || !p.Known) return [];
      const gb = m => (m / 1024).toLocaleString('en-GB', { maximumFractionDigits: 1 }) + ' GB';
      const ghz = m => (m / 1000).toLocaleString('en-GB', { maximumFractionDigits: 1 }) + ' GHz';
      const res = (v, exp, unit) => (v > 0 ? unit(v) : 'none') + (exp ? ', can borrow from its parent' : ', fixed');
      return [
        { k: 'Memory limit', v: p.MemLimitMib == null ? 'none' : gb(p.MemLimitMib), warn: p.MemLimitMib != null,
          why: 'The most all machines in the lab may use together. Past it they are swapped and slow.' },
        { k: 'Memory reservation', v: res(p.MemReservationMib, p.MemExpandable, gb), warn: !p.MemExpandable && p.MemReservationMib > 0,
          why: 'Memory set aside for the lab. When fixed, a machine is refused once it is used up.' },
        { k: 'CPU limit', v: p.CpuLimitMhz == null ? 'none' : ghz(p.CpuLimitMhz), warn: p.CpuLimitMhz != null,
          why: 'The most CPU all machines may use together. A limit slows every boot.' },
        { k: 'CPU reservation', v: res(p.CpuReservationMhz, p.CpuExpandable, ghz), warn: !p.CpuExpandable && p.CpuReservationMhz > 0,
          why: 'CPU set aside for the lab.' },
        { k: 'Shares', v: 'memory ' + (p.MemShares || '?') + ', CPU ' + (p.CpuShares || '?'), warn: p.MemShares === 'low' || p.CpuShares === 'low',
          why: 'Priority when the host runs short. Low means the lab gives way first.' }
      ];
    },
    labPoolTitle(l) {
      const p = l.Pool; if (!p || !p.Name) return '';
      if (!p.Known) return 'Resource pool ' + p.Name + ': read at the next inventory refresh (needs vCenter 8.0 Update 1 or later).';
      const nl = String.fromCharCode(10);
      return 'Resource pool ' + p.Name + nl + this.labPoolRows(l).map(r => r.k + ': ' + r.v).join(nl) +
        (this.labPoolFlags(l).length ? '' : nl + 'Veeam’s defaults: the pool adds no limit of its own.');
    },
    // A lab's own settings, as compared for "unsaved".
    labFields: ['MaxVmsPerRun', 'CapVcpu', 'CapMemoryMib', 'CacheReservePct'],
    labKey(l) { return JSON.stringify(this.labFields.map(k => (l[k] === '' || l[k] === undefined) ? null : l[k])); },
    labDirty(l) { return !!l && l._base !== undefined && this.labKey(l) !== l._base; },
    discardLab(l) {
      const b = JSON.parse(l._base);
      this.labFields.forEach((k, i) => { l[k] = b[i]; });
    },
    // What an unsaved lab edit changes (08/11/2026): each changed setting with
    // its stored value, the new one, and what the new one means.
    labChanges(l) {
      if (!this.labDirty(l)) return [];
      const b = JSON.parse(l._base), out = [];
      const nz = v => (v === '' || v === undefined) ? null : v;
      const gb = m => Math.round(m / 1024);
      const show = {
        CapVcpu: v => v == null ? 'auto' + (l.AutoVcpu ? ' (' + l.AutoVcpu + ' vCPU)' : '') : v + ' vCPU',
        CapMemoryMib: v => v == null ? 'auto' + (l.AutoMemoryMib ? ' (' + gb(l.AutoMemoryMib) + ' GB)' : '') : gb(v) + ' GB',
        MaxVmsPerRun: v => v == null ? 'no limit' : String(v),
        CacheReservePct: v => (v == null ? 0 : v) + ' %'
      };
      const label = { CapVcpu: 'Largest machine, vCPU', CapMemoryMib: 'Largest machine, memory', MaxVmsPerRun: 'Machines per night', CacheReservePct: 'Cache held back' };
      const effect = {
        CapVcpu: v => v == null ? 'Sized from the host again.' : 'Machines with more than ' + v + ' vCPU skip this lab.',
        CapMemoryMib: v => v == null ? 'Sized from the host again.' : 'Machines with more than ' + gb(v) + ' GB memory skip this lab.',
        MaxVmsPerRun: v => v == null ? 'The run\'s own quota decides.' : 'At most ' + v + (v === 1 ? ' machine' : ' machines') + ' a night here; the rest go to other labs.',
        CacheReservePct: v => (v == null ? 0 : v) + ' % of the cache\'s free space is never used.'
      };
      this.labFields.forEach((k, i) => {
        const was = nz(b[i]), now = nz(l[k]);
        if (JSON.stringify(was) !== JSON.stringify(now)) out.push({ key: k, label: label[k], was: show[k](was), now: show[k](now), effect: effect[k](now) });
      });
      return out;
    },
    labChanged(l, k) { return this.labChanges(l).some(c => c.key === k); },
    // off: { reason, until, sandbox } when it is being taken out of service.
    async saveLab(l, off) {
      try {
        await this.api('/api/labs/' + l.Id, {
        method: 'PUT',
        body: JSON.stringify({
          ...(off ? { disabledReason: off.reason || '', offUntil: off.until || '', sandboxOff: !!off.sandbox } : {}),
          // Blank = no limit of its own.
          isEnabled: l.IsEnabled, maxVmsPerRun: (l.MaxVmsPerRun === null || l.MaxVmsPerRun === undefined || l.MaxVmsPerRun === '') ? '' : l.MaxVmsPerRun,
          // Blank = automatic, sized from the lab's host.
          capVcpu: (l.CapVcpu === null || l.CapVcpu === undefined || l.CapVcpu === '') ? '' : l.CapVcpu,
          capMemoryMib: (l.CapMemoryMib === null || l.CapMemoryMib === undefined || l.CapMemoryMib === '') ? '' : l.CapMemoryMib,
          cacheReservePct: l.CacheReservePct
        })
        });
      } catch (_) { await this.loadLabs(true); return; }     // refused: show what is stored, not what was typed
      await this.loadLabs(true);                              // the stored values, lists normalised
      this.notify(l.Name + ': settings saved.');
      // A lab switched off or given a new limit changes where the next run goes.
      this.refreshPlanning();
    },

    // Resolves { reason } when confirmed, null when cancelled -- by the
    // button, the cross, Esc or the backdrop. Nothing is sent before it
    // resolves, so a cancel leaves every machine exactly as it was.
    askExclusion(mode, vms) {
      if (this.exDlg.open && this.exDlg.resolve) this.exDlg.resolve(null);
      return new Promise(resolve => {
        this.exDlg = { open: true, mode, vms: vms.slice(), reason: '', resolve };
        this.$nextTick(() => {
          const el = mode === 'include' ? this.$refs.exGo : this.$refs.exReason;
          if (el) el.focus();
        });
      });
    },
    closeExDlg(result) {
      const r = this.exDlg.resolve;
      this.exDlg = Object.assign({}, this.exDlg, { open: false, resolve: null });
      if (r) r(result);
    },
    exTitle() {
      const d = this.exDlg, n = d.vms.length;
      const who = n === 1 ? (d.vms[0] && d.vms[0].name) : n + ' machines';
      return d.mode === 'include' ? 'Verify ' + who + ' again?' : 'Don\'t verify ' + who + '?';
    },
    exGoText() {
      const d = this.exDlg, n = d.vms.length;
      if (d.mode === 'include') return n === 1 ? 'Verify again' : 'Verify ' + n + ' machines again';
      return n === 1 ? 'Don\'t verify' : 'Don\'t verify ' + n + ' machines';
    },
    exFacts() {
      const one = this.exDlg.vms.length === 1;
      const it = one ? 'It' : 'They', its = one ? 'its' : 'their';
      const I = {
        stop: '<svg viewBox="0 0 24 24" width="15" height="15"><circle cx="12" cy="12" r="8" fill="none" stroke="currentColor" stroke-width="2"/><path d="M6.4 17.6L17.6 6.4" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>',
        keep: '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3.5v9M8 9l4 4 4-4"/><path d="M4.5 14.5v3a2 2 0 0 0 2 2h11a2 2 0 0 0 2-2v-3"/></svg>',
        ring: '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="12" cy="12" r="8"/><path d="M12 4a8 8 0 0 1 8 8"/></svg>',
        undo: '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M9 7H5V3"/><path d="M5.6 7A8 8 0 1 1 4 12"/></svg>',
        play: '<svg viewBox="0 0 24 24" width="15" height="15"><path d="M8 5.5v13l10.5-6.5z" fill="currentColor"/></svg>'
      };
      if (this.exDlg.mode === 'include') return [
        { k: 'xf-go',   i: I.play, t: it + ' can be picked from the next run, in this cycle.' },
        { k: 'xf-keep', i: I.keep, t: 'Every earlier result is still there.' },
        { k: 'xf-ring', i: I.ring, t: 'Coverage counts ' + (one ? 'it' : 'them') + ' again until verified.' }
      ];
      return [
        { k: 'xf-stop', i: I.stop, t: 'No run will pick ' + (one ? 'it' : 'them') + ' until ' + (one ? 'it is' : 'they are') + ' set to be verified again.' },
        { k: 'xf-keep', i: I.keep, t: it + ' stay' + (one ? 's' : '') + ' in the inventory with ' + its + ' full history.' },
        { k: 'xf-ring', i: I.ring, t: 'Coverage stops counting ' + (one ? 'it' : 'them') + ' as missing.' },
        { k: 'xf-undo', i: I.undo, t: 'Undo any time: select ' + (one ? 'it' : 'them') + ' under Don\'t verify and choose Add to "In rotation" list.' }
      ];
    },

    // ---- how often a machine is verified (22/11/2026, 23/11/2026) -----------
    // One choice per machine: More often (in each part of a cycle, the
    // number of parts being rotation.oftenTimes), Standard (once a cycle) or
    // Don't verify (Pause verification, with a reason). "Less often" was
    // dropped on 23/11/2026; anything else stored reads as Standard.
    fqKinds: ['often', 'normal', 'paused'],
    fqOf(v) { return v.is_excluded ? 'paused' : (v.test_frequency === 'often' ? 'often' : 'normal'); },
    fqName(k) { return ({ often: 'More often', normal: 'Standard', paused: 'Don\'t verify', inherit: 'As above' })[k] || 'Standard'; },
    // The name with the number of times, where a choice is shown: "More often · 3×".
    fqLabel(k) { return k === 'often' ? 'More often · ' + this.fqParts() + '×' : this.fqName(k); },
    // Folder and tag rules may say how often their machines are verified
    // (22/11/2026, tests.groupRules 'rotation.frequency'). A machine follows
    // them unless it has a choice of its own (freq_own); the server writes
    // the result into test_frequency (Update-SbaVmInheritedFrequency).
    fqRuleFor(v) {
      const g = this.vmGroupTests(v), k = g.values['rotation.frequency'];
      return k ? { k: k === 'often' ? 'often' : 'normal', from: g.from['rotation.frequency'] } : null;
    },
    fqIsOwn(v) { return !!Number(v && v.freq_own); },
    // What "As above" gives a machine, in words: "More often · 3× · folder photon".
    fqInhText(v) { const r = this.fqRuleFor(v); return r ? this.fqLabel(r.k) + ' · ' + this.fqFromShort(r.from) : 'Standard'; },
    // "folder dc / linux / web" as "folder web": the full path is in the choice line.
    fqFromShort(from) { return String(from || '').replace(/^folder (?:.* \/ )?/, 'folder '); },
    fqInhKind(v) { const r = this.fqRuleFor(v); return r ? r.k : 'normal'; },
    // One mark per test in a cycle: More often as many as its parts, Standard
    // one, Don't verify one hollow.
    fqCells(k) { return k === 'often' ? Array(this.fqParts()).fill(1) : (k === 'paused' ? [0] : [1]); },
    fqCycleDays() {
      const r = this.rotation; if (r && r.DaysInPeriod) return r.DaysInPeriod;
      return this.settings['rotation.cycleMode'] === 'rollingDays' ? Math.max(1, Number(this.settings['rotation.rollingDays']) || 30) : 30;
    },
    fqMonthly() { return this.settings['rotation.cycleMode'] !== 'rollingDays'; },
    // How many times a cycle a More often machine is verified: the setting,
    // as the server cuts a cycle of this length (Get-SbaCycleParts): no part
    // shorter than 3 days; two parts for any cycle of two days or more.
    // This cycle's: fixed when it began (cycle.often_times, 23/11/2026). The
    // setting is the next cycle's (fqNextTimes); a change waits for it, or
    // for a Start over.
    fqTimes() { const n = (this.rotation && this.rotation.OftenTimes) || Number(this.settings['rotation.oftenTimes']) || 2; return Math.max(2, Math.min(4, n)); },
    fqNextTimes() { const n = Number(this.settings['rotation.oftenTimes']) || 2; return Math.max(2, Math.min(4, n)); },
    // Settings > Coverage target (23/11/2026, made plain): a change of N that
    // waits for the next cycle shows as one short tag; the why is its tip.
    fqNextFrom() {
      const r = this.rotation || {};
      return r.NextCycleStart || (r.CycleEnd ? (() => { const d = this.toDate(r.CycleEnd); d.setDate(d.getDate() + 1); return this.isoDate(d); })() : '');
    },
    fqTimesPending() {
      const nxt = this.fqNextTimes(); if (!this.rotation || nxt === this.fqTimes()) return '';
      const from = this.fqNextFrom();
      return nxt + '× starts with the next cycle' + (from ? ', ' + this.fqDm(from) : '');
    },
    fqTimesTip() {
      const cur = this.fqTimes(), nxt = this.fqNextTimes();
      if (this.rotation && nxt !== cur)
        return 'This cycle stays at ' + cur + '×, so no part of it moves and no machine turns overdue. To use ' + nxt + '× now, choose Start over on the Rotation card.';
      return 'The cycle is cut into equal parts and a More often machine is verified once in each. Here: ' + this.fqCycleDays() + ' days in ' + this.fqParts() + ' parts, ' + this.fqEvery('often') +
             '. A change takes effect with the next cycle, or a Start over.';
    },
    // "This cycle: 17/11 – 06/12 · 13 days left" under the period choice.
    ctCycleLine() {
      const r = this.rotation; if (!r || !r.CycleStart) return '';
      const span = /^\d{4}-\d{2}$/.test(r.CycleLabel || '') ? this.periodText(r.CycleLabel) : this.fqDm(r.CycleStart) + ' – ' + this.fqDm(r.CycleEnd);
      const ns = this.nightStrip();
      return { span, left: ns && ns.endSub ? ns.endSub : '' };
    },
    fqPartsFor(days, times) {
      let n = Math.max(2, Math.min(4, times || this.fqTimes()));
      while (n > 2 && Math.floor(days / n) < 3) n--;
      return n === 2 && days < 2 ? 1 : n;
    },
    fqParts() { return this.fqPartsFor(this.fqCycleDays(), this.fqTimes()); },
    // The cycle's parts as dates, "17–22/11, 23–29/11, 30/11–06/12", from the
    // quota advice's own (PartStarts).
    fqPartRanges() {
      const r = this.rotation, st = (r && r.PartStarts) || []; if (st.length < 2) return '';
      const dm = s => this.fqDm(s);
      const dayBefore = s => { const d = this.toDate(s); d.setDate(d.getDate() - 1); return this.isoDate(d); };
      return st.map((x, i) => {
        const e = i < st.length - 1 ? dayBefore(st[i + 1]) : r.CycleEnd;
        return x.slice(5, 7) === e.slice(5, 7) ? x.slice(8, 10) + '–' + dm(e) : dm(x) + '–' + dm(e);
      }).join(', ');
    },
    // The period in words, as the Coverage target is set.
    fqEvery(k, many) {
      if (k === 'paused') return many ? 'no run picks them' : 'no run picks it';
      if (k === 'inherit') return many ? 'by their rules' : 'by its rules';
      const n = this.fqMonthly() ? 30 : Math.max(1, Number(this.settings['rotation.rollingDays']) || 30);
      if (k === 'often') {
        const p = this.fqPartsFor(n, this.fqTimes());
        if (p < 2) return n === 1 ? 'every day' : 'every ' + n + ' days';
        if (this.fqMonthly()) return p === 2 ? 'twice a month' : p + ' times a month';
        return 'about every ' + Math.round(n / p) + ' days';
      }
      if (this.fqMonthly()) return 'every month';
      return n === 1 ? 'every day' : 'every ' + n + ' days';
    },
    // Tests a machine makes in one cycle.
    fqPerCycle(k) { return ({ often: this.fqParts(), normal: 1, paused: 0 })[k]; },
    // What a cycle needs a run, for every machine as it is set and with the
    // machines in the panel set to k. "About": an average over a whole cycle,
    // before maintenance windows; the quota advice itself counts what is left.
    fqNeed(k, ids) {
      const t = this.rotation && this.rotation.Tests; if (!t) return null;
      let now = t.Normal + t.Often * this.fqPerCycle('often');
      let then = now;
      for (const id of ids) {
        const v = this.vms.find(x => x.id === id); if (!v || !v.is_present || !v.restorable) continue;
        then += this.fqPerCycle(k === 'inherit' ? this.fqInhKind(v) : k) - this.fqPerCycle(this.fqOf(v));
      }
      const d = Math.max(1, this.fqCycleDays());
      return { now: Math.max(0, Math.ceil(now / d)), then: Math.max(0, Math.ceil(then / d)) };
    },
    fqFoot(k, ids) {
      const n = this.fqNeed(k, ids); if (!n) return '';
      return n.then === n.now ? 'About ' + this.plural(n.now, 'machine') + ' a run, as now'
                              : 'About ' + this.plural(n.then, 'machine') + ' a run · now ' + n.now;
    },
    // The quiet line under the status: by when it is due, or that it is late.
    fqDm(s) { return s ? s.slice(8, 10) + '/' + s.slice(5, 7) : ''; },
    vmDueLine(v) {
      if (!v || !v.is_present || !v.restorable || v.is_excluded) return null;
      if (v.overdue) {
        const NL = String.fromCharCode(10);
        const why = v.blocked_reason ? 'Its last try ended before a verdict: ' + String(v.blocked_reason).split(NL)[0]
                  : (v.power_state && v.power_state !== 'POWERED_ON') ? 'It is powered off in vCenter.'
                  : 'No run reached it before then.';
        return { late: true, text: 'was due by ' + this.fqDm(v.was_due_by),
                 tip: 'Overdue: not verified in time' + NL + 'Was due by ' + this.fmtDay(v.was_due_by) + ' · last tested ' +
                      (v.last_verified_date ? this.fmtDay(v.last_verified_date) : 'never') + NL + why + NL +
                      'Select it and Verify now, or raise the quota on Settings › Schedule.' };
      }
      if (v.due_by) return { late: false, text: 'due by ' + this.fqDm(v.due_by), tip: this.fqLabel(this.fqOf(v)) + ', ' + this.fqEvery(this.fqOf(v)) + ': to be verified by ' + this.fmtDay(v.due_by) };
      if (v.next_due_by) return { late: false, text: 'next by ' + this.fqDm(v.next_due_by), tip: this.fqLabel(this.fqOf(v)) + ', ' + this.fqEvery(this.fqOf(v)) + ': tested for this period; next by ' + this.fmtDay(v.next_due_by) };
      return null;
    },
    // Settings > Coverage target: what the three frequencies mean in this
    // cycle, how many machines each has and the tests they make in it, from
    // the quota advice's own count (Get-SbaCycleTestCounts).
    rhRows() {
      const r = this.rotation, t = r && r.Tests; if (!t) return [];
      const parts = r.Parts || 1, paused = this.rhPaused();
      return [
        { k: 'often', n: t.Often, tests: this.plural(t.Often * parts, 'test'), every: this.fqPartRanges() || this.fqEvery('often'), extra: '' },
        { k: 'normal', n: t.Normal, tests: this.plural(t.Normal, 'test'), every: 'once this cycle', extra: '' },
        { k: 'paused', n: paused, tests: '—', every: 'not tested', extra: '' }
      ];
    },
    rhPaused() { const i = this.summary && this.summary.inventory; return i ? (i.Excluded || 0) : 0; },
    rhTitle() {
      const r = this.rotation; if (!r) return '';
      return /^\d{4}-\d{2}$/.test(r.CycleLabel || '') ? 'This cycle, ' + this.periodText(r.CycleLabel)
                                                     : 'This cycle, ' + this.fmtDay(r.CycleStart) + ' – ' + this.fmtDay(r.CycleEnd);
    },

    // The same words in the CSV and the PDF.
    vmDueText(v) {
      const d = this.vmDueLine(v); if (!d) return '';
      if (d.late) return 'Overdue, was due by ' + this.fmtDay(v.was_due_by);
      return v.due_by ? 'Due by ' + this.fmtDay(v.due_by) : 'Next by ' + this.fmtDay(v.next_due_by);
    },
    vmFreqCell(v) {
      const k = this.fqOf(v);
      if (k === 'paused') return { v: this.fqName(k), tone: 'warn' };
      if (v.overdue) return { v: this.fqLabel(k) + ' · overdue', tone: 'warn' };
      return this.fqLabel(k);
    },
    fqBtnTip(v) {
      const k = this.fqOf(v), r = !this.fqIsOwn(v) && k !== 'paused' ? this.fqRuleFor(v) : null;
      return 'How often it is verified: ' + this.fqName(k) + (k === 'paused' ? (v.exclude_reason ? ' (' + v.exclude_reason + ')' : '') : ', ' + this.fqEvery(k) + (r ? ' (' + r.from + ')' : ''));
    },
    // Where a machine's frequency comes from, for the Tests hover card.
    fqSrc(v) {
      if (this.fqOf(v) === 'paused' || this.fqIsOwn(v)) return 'this machine';
      const r = this.fqRuleFor(v); return r ? r.from : 'default';
    },

    async openRun(id) {
      this.vmLog = null;
      this.runDetail = await this.api('/api/runs/' + id);
    },

    // Opens the machine's record UNDER its own row rather than over the list.
    // A dialog meant losing your place in a long table, dismissing it before
    // you could look at the next machine, and covering the very rows you were
    // comparing against. Clicking the open machine closes it and clicking a
    // different one moves the panel, so there is no dismiss gesture at all.
    async openVm(v) {
      if (this.vmIsOpen(v)) { this.vmDetail = null; return; }
      this.vmDetail = { vm: v, history: [], loading: true };
      this.vhShown = 10;
      try {
        const w = this.$refs.vmWrap;
        if (w) w.style.setProperty('--vm-wrap-w', w.clientWidth + 'px');
      } catch (_) {}
      // Where it would be verified now (07/11/2026): the same placement a
      // run uses, so a lab without its port groups or a vCenter with no lab
      // shows in the daytime rather than in the morning's report.
      const placeP = v.restorable ? this.api('/api/verify/preview?ids=' + v.id, { quiet: true }).catch(() => null) : Promise.resolve(null);
      const history = await this.api('/api/vms/' + v.id + '/history') || [];
      // Another row may have been clicked while this was in flight; the last
      // click is the one the person is waiting for.
      if (this.vmIsOpen(v)) this.vmDetail = { vm: v, history: history, loading: false, place: null };
      const pl = await placeP;
      if (pl && this.vmIsOpen(v) && this.vmDetail) {
        const a = (pl.Assignments || [])[0], u = (pl.Unplaced || [])[0];
        this.vmDetail = Object.assign({}, this.vmDetail, { place: a ? { ok: true, lab: a.LabName, cross: !!a.CrossVCenter, why: a.Reason || '' }
                                                               : u ? { ok: false, why: u.Reason || '' } : null });
      }
    },
    // The placement reason without the lab's figures, for the drawer line.
    vmPlaceWhy(p) {
      let t = String(p.why || '');
      if (p.ok) {
        if (p.lab && t.startsWith(p.lab + ' - ')) t = t.slice(p.lab.length + 3);
        const j = t.indexOf('. '); t = j > 0 ? t.slice(0, j) : t;
        const h = t.indexOf(', host at '); t = h > 0 ? t.slice(0, h) : t;
        if (p.cross) t += '; another vCenter, so a failed ping counts as a warning';
      } else {
        const i = t.indexOf(': '); if (i > 0 && i < 80) t = t.slice(i + 2);
      }
      return t.replace(/\.$/, '');
    },
    // ---- a machine's own test settings ---------------------------------------
    // A dialog of their own (30/10/2026), opened from the Tests cell of the
    // row. They used to fold inside the machine record's drawer, between the
    // eligibility line and the history, where nobody found them.
    // vmtVm is the machine the dialog is for; vmTests the server's answer for
    // it (profile, overrides, keys); vmTestDraft the edit in progress: a key
    // that is present holds this machine's value, a key that is absent
    // follows the profile.
    vmtVm: null,
    // Rows of the drawer's verification history shown (newest first).
    vhShown: 10,
    vmTests: null,
    vmTestsOpen: false,
    vmTestDraft: {},
    vmTestsBusy: false,
    vmTestsError: '',
    // The dialog's six tiles, from the draft: the Tests column's letters.
    vtTiles() {
      const noNet = this.vmtVm && this.vmtNoNet(this.vmtVm), prof = (this.vmTests && this.vmTests.profile) || {};
      return this.vmtSlotDefs.map(d => {
        let on, own = false, sub, skip = false;
        if (!d.k) { on = this.vmtRoles.length > 0; sub = on ? this.vmtRoles.map(r => this.roleLabel(r)).join(', ') : 'No role'; }
        else { const inh = this.vtInh(d.k); own = this.vmTestDraft[d.k] !== undefined; on = !!this.vmTestEff(d.k); sub = (on ? 'On' : 'Off') + (own ? ' · ' + (inh.from === 'Test Profile' ? 'profile' : inh.from) + ' ' + (inh.v ? 'on' : 'off') : ' · ' + inh.from); }
        if (noNet && (d.L === 'P' || d.L === 'A')) { skip = true; sub = 'Skipped: powered off'; }
        return { L: d.L, k: d.k, name: d.name, on, own, sub, skip };
      });
    },
    // A value equal to the Test Profile's is not kept as the machine's own.
    vtFlip(k) {
      const nv = !this.vmTestEff(k);
      this.vmTestSet(k, nv === !!this.vtInh(k).v ? undefined : nv);
    },
    // Named like a domain controller without the role (Test-SbaNamedLikeDc has
    // the same pattern): by name and role alone, nothing is asked of vCenter.
    looksDc(name) { return /^(p|b|ro|ad)?dc\d{0,3}([-_. (]|$)|dc\d{1,3}([-_. (]|$)/i.test(String(name || '')); },
    vtAskDc() { return !!this.vmtVm && this.looksDc(this.vmtVm.name) && !this.vmtRoles.some(r => /^DomainController/.test(r)); },
    // Every test off, as the window stands now.
    vtNone() {
      const t = this.vmTests ? this.vtTiles() : [];
      return t.length > 0 && !(this.vmtVm && this.vmtNoNet(this.vmtVm)) && t.every(x => !x.on);
    },
    // The same for the Test Profile as it stands on the page.
    profNone() {
      const s = this.settings || {};
      return s['test.heartbeat'] !== undefined && !['test.heartbeat', 'test.ping', 'verify.diskContentValidation', 'verify.malwareScan', 'verify.yaraScan'].some(k => s[k]);
    },
    vtToggle(t) {
      if (!t.k) { const e = document.getElementById('vtd-roles'); if (e) e.scrollIntoView({ behavior: 'smooth', block: 'center' }); return; }
      this.vtFlip(t.k);
    },
    vtNum(k, raw) {
      const p = this.vtInh(k).v;
      if (raw === '') { this.vmTestSet(k, undefined); return; }
      const n = Number(raw);
      this.vmTestSet(k, n === Number(p) ? undefined : n);
    },
    vtText(k, raw) {
      const p = this.vtInh(k).v || '';
      this.vmTestSet(k, raw.trim() === String(p) ? undefined : raw);
    },
    // The − / + beside a timing field: a sensible step, kept within the key's range.
    vtStep(k, dir) {
      const t = this.vmTestKey(k), step = ({ 'test.maxBootTimeSec': 60, 'test.appInitTimeoutSec': 5, 'test.allocatedMemoryPct': 10 })[k] || 1;
      const cur = Number(this.vmTestEff(k)) || 0;
      let n = Math.round((cur + dir * step) / step) * step;
      if (t.Min !== undefined) n = Math.max(t.Min, n);
      if (t.Max !== undefined) n = Math.min(t.Max, n);
      this.vtNum(k, String(n));
    },
    vtShort(k) { return ({ 'test.maxBootTimeSec': 'Boot time', 'test.appInitTimeoutSec': 'App start wait', 'test.allocatedMemoryPct': 'Memory' })[k] || k; },
    vmtOwnCount() { return Object.keys(this.vmTestDraft).length + (this.vmtRoles.length ? 1 : 0) + (this.vmtTvc ? 1 : 0) + (this.vmtDeps.length ? 1 : 0) + (this.vmtFq !== 'inherit' ? 1 : 0); },
    // How often, in the Tests window (22/11/2026; it was a button on the
    // row): 'inherit' (As above) or the machine's own choice, saved with the
    // window's Save. Paused asks for its reason when saved.
    vmtFq: 'inherit', vmtFqBase: 'inherit',
    // The window's three tabs (22/11/2026). Each says in one line what is
    // set, and has a dot while it holds a change not saved yet.
    vmtTab: 'tests',
    vmtTabKeys: {
      tests: ['test.heartbeat', 'test.ping', 'verify.diskContentValidation', 'verify.malwareScan', 'verify.yaraScan', 'verify.yaraRule', 'test.appCredential'],
      boot: ['test.maxBootTimeSec', 'test.appInitTimeoutSec', 'test.allocatedMemoryPct', 'test.disableWindowsFirewall']
    },
    vmtKeysDirty(keys) {
      const a = this.vmTestDraft, b = (this.vmTests && this.vmTests.overrides) || {};
      return keys.some(k => JSON.stringify(a[k]) !== JSON.stringify(b[k]));
    },
    vmtTabs() {
      const v = this.vmtVm; if (!v) return [];
      const tiles = this.vmTests ? this.vtTiles() : [];
      const on = tiles.filter(t => t.on).map(t => t.L);
      const testsSum = !this.vmTests ? 'Reading…' : this.plural(on.length, 'test') + ' on' + (this.vmtRoles.length ? ' · ' + this.vmtRoles.map(r => this.roleLabel(r)).join(', ') : '');
      const boot = this.vmTests ? this.vmTestEff('test.maxBootTimeSec') : null;
      const bootSum = (this.vmtDeps.length ? 'after ' + this.plural(this.vmtDeps.length, 'machine') : 'alone') + (boot ? ' · up to ' + boot + ' s' : '');
      const fq = this.fqLabel(this.vmtFq === 'inherit' ? this.fqInhKind(v) : this.vmtFq);
      const place = this.vmtTvc ? this.placeShort(this.vmtTvc, v) : 'as in Settings';
      const own = ks => ks.filter(k => this.vmTestDraft[k] !== undefined).length;
      const tabs = [
        { k: 'tests', name: 'Tests', sum: testsSum, n: own(this.vmtTabKeys.tests) + (this.vmtRoles.length ? 1 : 0),
          dirty: this.vmtKeysDirty(this.vmtTabKeys.tests) || this.vmtRolesDirty() },
        { k: 'boot', name: 'Boot', sum: bootSum.charAt(0).toUpperCase() + bootSum.slice(1), n: own(this.vmtTabKeys.boot) + (this.vmtDeps.length ? 1 : 0),
          dirty: this.vmtKeysDirty(this.vmtTabKeys.boot) || this.vmtDepsDirty() },
        { k: 'where', name: 'Where & how often', sum: (this.vmCanVerify(v) ? fq + ' · ' : '') + place, n: (this.vmtTvc ? 1 : 0) + (this.vmtFq !== 'inherit' ? 1 : 0),
          dirty: this.vmtTvcDirty() || this.vmtFqDirty() }
      ];
      for (const t of tabs) t.tip = t.sum + '\n' + (t.n ? this.plural(t.n, 'setting') + ' of its own' : 'Nothing of its own: as the Test Profile and its rules') + (t.dirty ? '\nChanged, not saved yet' : '');
      return tabs;
    },
    vmtFqOf(v) { return v.is_excluded ? 'paused' : (this.fqIsOwn(v) ? this.fqOf(v) : 'inherit'); },
    vmtFqDirty() { return !!this.vmtVm && this.vmtFq !== this.vmtFqBase; },
    // What it comes to: its own choice, or what its folder and tags say.
    vmtFqEff() { const v = this.vmtVm; return !v ? 'normal' : this.vmtFq === 'inherit' ? this.fqInhKind(v) : this.vmtFq; },
    // A tile's small line: how often that is, and for the one in force whose word it is.
    vmtFqSub(k) {
      const v = this.vmtVm, e = this.fqEvery(k), r = v && this.fqRuleFor(v), t = e.charAt(0).toUpperCase() + e.slice(1);
      if (k === 'paused') return (v && v.is_excluded && v.exclude_reason) || t;
      return this.vmtFq === 'inherit' && this.vmtFqEff() === k ? t + ' · ' + (r ? this.fqFromShort(r.from) : 'default') : t;
    },
    // What its folder and tags would make of it.
    vmtFqWhy() {
      const v = this.vmtVm, r = v && this.fqRuleFor(v);
      return r ? 'Its ' + r.from + ' says ' + this.fqName(r.k) + '.' : 'None on its folder and tags: Standard.';
    },
    vmtFqDue() {
      const v = this.vmtVm; if (!v) return null;
      if (this.vmtFq === 'paused') return null;
      if (this.vmtFqDirty()) return { text: 'Worked out when saved', late: false, tip: '' };
      const d = this.vmDueLine(v); if (!d) return null;
      return { text: d.late ? 'Overdue: was due by ' + this.fmtDay(v.was_due_by)
                            : (v.due_by ? 'By ' + this.fmtDay(v.due_by) : 'Tested for this period · next by ' + this.fmtDay(v.next_due_by)),
               late: d.late, tip: d.tip };
    },
    vmtFqRuns() { const v = this.vmtVm; if (!v || this.vmtFq === 'paused') return ''; return this.fqFoot(this.vmtFq, [v.id]); },
    // How many settings differ from what is saved.
    vmTestChanges() {
      const a = this.vmTestDraft, b = (this.vmTests && this.vmTests.overrides) || {};
      const keys = new Set([...Object.keys(a), ...Object.keys(b)]);
      let n = 0; for (const k of keys) if (JSON.stringify(a[k]) !== JSON.stringify(b[k])) n++;
      return n + (this.vmtRolesDirty() ? 1 : 0) + (this.vmtTvcDirty() ? 1 : 0) + (this.vmtDepsDirty() ? 1 : 0) + (this.vmtFqDirty() ? 1 : 0);
    },
    overrideList: [],
    ownOpen: false,

    async loadVmTests(v) {
      this.vmTests = null;
      const r = await this.api('/api/vms/' + v.id + '/tests', { quiet: true }).catch(e => { this.vmTestsError = (e && e.message) || String(e); return null; });
      if (!r || !this.vmTestsOpen || !this.vmtVm || this.vmtVm.id !== v.id) return;
      this.vmTests = r;
      this.vmTestDraft = Object.assign({}, r.overrides || {});
    },
    vmTestKey(k) { return ((this.vmTests && this.vmTests.keys) || []).find(x => x.Key === k) || { Label: k, Type: 'text' }; },
    vmTestText(k, v) {
      const t = this.vmTestKey(k);
      if (t.Type === 'bool') return v ? 'On' : 'Off';
      if (t.Type === 'int') return v + (t.Unit === 's' ? ' s' : (t.Unit || ''));
      if (t.Type === 'credential' || k === 'test.appCredential') return this.vbrCredName(v);
      return v ? String(v) : 'none';
    },
    vmTestEff(k) { return this.vmTestDraft[k] !== undefined ? this.vmTestDraft[k] : this.vtInh(k).v; },
    // What a setting is without the machine's own: its tag or folder rule, else the profile.
    vtInh(k) {
      const t = this.vmTests; if (!t) return { v: undefined, from: '' };
      if (t.group && k in t.group) return { v: t.group[k], from: (t.groupFrom && t.groupFrom[k]) || 'a rule' };
      return { v: t.profile[k], from: 'Test Profile' };
    },
    vmTestSet(k, v) {
      const d = Object.assign({}, this.vmTestDraft);
      if (v === undefined) delete d[k]; else d[k] = v;
      this.vmTestDraft = d;
      this.vmTestsError = '';
    },
    vmTestsDirty() { return JSON.stringify(this.vmTestDraft) !== JSON.stringify(Object.assign({}, (this.vmTests && this.vmTests.overrides) || {})); },
    openVmTests(v) {
      if (!v) return;
      this.vmtVm = v;
      this.vmTestDraft = {}; this.vmTestsError = '';
      this.vmtRoles = this.vmRoles(v);
      this.vmtTvc = String(v.test_vcenter || '');
      this.vmtMulti = /^lab\|\d+(,lab\|\d+)+$/.test(this.vmtTvc);
      this.vmtOther = false;
      this.vmtFq = this.vmtFqBase = this.vmtFqOf(v);
      this.vmtTab = 'tests';
      if (!this.rotation) this.loadRotation();
      this.vmTestsOpen = true;
      this.vmtDepQ = ''; this.vmtDepHits = [];
      this.loadVmTests(v);
      this.loadVmDeps(v);
      this.loadVbrCreds();
      // Where it would be verified now, as the drawer shows it.
      this.vmtPlace = null;
      if (v.restorable) this.api('/api/verify/preview?ids=' + v.id, { quiet: true }).then(pl => {
        if (!pl || !this.vmtVm || this.vmtVm.id !== v.id) return;
        const a = (pl.Assignments || [])[0], u = (pl.Unplaced || [])[0];
        this.vmtPlace = a ? { ok: true, lab: a.LabName, cross: !!a.CrossVCenter, why: a.Reason || '' } : u ? { ok: false, why: u.Reason || '' } : null;
      }).catch(() => {});
      else this.vmtPlace = { ok: false, why: 'Not restorable: no restore point to verify' };
    },
    vmtPlace: null,
    closeVmTests() { this.vmtPlace = null; this.vmTestsOpen = false; this.vmtVm = null; this.vmTests = null; this.vmTestDraft = {}; this.vmtRoles = []; this.vmtTvc = ''; this.vmTestsError = '';
                     this.vmtDeps = []; this.vmtDepsBase = ''; this.vmtDepInfo = null; this.vmtDepFinding = false;
                     this.vmtDepQ = ''; this.vmtDepHits = []; clearTimeout(this._vmtDepTimer); },
    // The machine's roles, ticked in the dialog and saved with its Save (they
    // were a menu of their own in a Role column until 30/10/2026). Each role
    // adds Veeam's application test for it. The two domain-controller roles
    // are opposite restore modes for one machine, so choosing one clears the
    // other.
    vmtRoles: [],
    vmtRoleSet(r, on) {
      let list = this.vmtRoles.filter(x => x !== r);
      if (on) {
        if (r.startsWith('DomainController')) list = list.filter(x => !x.startsWith('DomainController'));
        list.push(r);
      }
      this.vmtRoles = this.roles.filter(x => list.includes(x));
      this.vmTestsError = '';
    },
    vmtTvc: '',
    vmtTvcDirty() { return !!this.vmtVm && this.vmtTvc !== String(this.vmtVm.test_vcenter || ''); },
    // The choices: the setting (saying what it resolves to), its own
    // vCenter, and every other one.
    vmtTvcOptions() {
      const v = this.vmtVm; if (!v) return [];
      const own = String(v.vcenter || '').toLowerCase();
      const fr = this.folderRuleFor(own, v._folder);
      const m = this.savedTestVcMap(), byset = fr ? (fr.t === 'own' ? own : fr.t) : (own && m[own]) ? String(m[own]).toLowerCase() : own;
      return [{ k: '', t: 'As set for ' + (fr ? 'its folder ' + fr.path : this.vcShort(own) + ' machines') + ': ' + this.placeText(byset, v) },
              { k: 'own', t: 'Its own labs' }];
    },
    // Several labs (07/11/2026): 'lab|1,lab|2' -- any of them, the least busy first.
    vmtMulti: false,
    vmtOther: false,
    // A place that is not one or more labs: a vCenter, datacenter, cluster or 'own'.
    vmtIsOther() { return !!this.vmtTvc && !/^lab\|\d+(,lab\|\d+)*$/.test(this.vmtTvc); },
    vmtTvcOptionsHtml() { return this.placeOptionsHtml(this.vmtTvcOptions(), this.vmtTvc); },
    vmtTvcPick(val) {
      this.vmTestsError = '';
      if (val === '__multi') { this.vmtMulti = true; if (!/^lab\|/.test(this.vmtTvc)) this.vmtTvc = ''; return; }
      this.vmtMulti = false; this.vmtTvc = val;
    },
    // The choice in words: what it is, and how a lab is picked from it.
    vmtChoiceText() {
      const v = this.vmtVm; if (!v) return '';
      const ids = this.vmtLabIds();
      if (!this.vmtTvc) {
        const t = this.vmtTvcOptions()[0].t;
        return t.charAt(0).toUpperCase() + t.slice(1) + '.';
      }
      if (ids.length) {
        const names = ids.map(id => { const l = (this.labs || []).find(x => String(x.Id) === id); return l ? l.Name : 'a lab that no longer exists'; });
        return ids.length === 1 ? 'Only ' + names[0] + '.' : 'Any of ' + names.join(', ') + ': the least busy one that is free.';
      }
      return this.placeCovers(this.vmtTvc, v);
    },
    // What the next run would do with it, or that a Save comes first.
    vmtNext() {
      if (this.vmtTvcDirty()) return { text: 'After you save', bad: false, why: '' };
      const p = this.vmtPlace;
      if (!p) return { text: '', bad: false, why: '' };
      return p.ok ? { text: p.lab, bad: false, why: p.why || '' } : { text: 'No lab can test it now', bad: true, why: p.why || '' };
    },
    vmtLabIds() { return /^lab\|/.test(this.vmtTvc) ? this.vmtTvc.split(',').map(x => x.replace(/^lab\|/, '')) : []; },
    vmtLabToggle(id) {
      const ids = this.vmtLabIds(), s = String(id);
      const next = ids.includes(s) ? ids.filter(x => x !== s) : ids.concat([s]);
      const order = this.placeLabs().map(l => String(l.Id));
      this.vmtTvc = next.sort((a, b) => order.indexOf(a) - order.indexOf(b)).map(x => 'lab|' + x).join(',');
    },
    vmtRolesDirty() { return !!this.vmtVm && this.vmtRoles.join(',') !== this.vmRoles(this.vmtVm).join(','); },
    // Boot order in the lab (1.7.0): the machines started before this one --
    // a domain controller before the Exchange server that needs it -- drawn
    // as what the lab will do: numbered cards left to right, this machine
    // last. One "+ Add" slot opens a panel of suggestions (directory and DNS
    // servers, ones already started with other machines) with a search on
    // top. The order is the tool's: directory servers, then DNS, then others.
    // Helpers are booted, never verified.
    vmtDeps: [],
    vmtDepsBase: '',
    vmtDepInfo: null,
    vmtDepFinding: false,
    vmtDepQ: '',
    vmtDepHits: [],
    vmtDepBusy: false,
    _vmtDepTimer: null,
    async loadVmDeps(v) {
      this.vmtDepInfo = null; this.vmtDeps = []; this.vmtDepsBase = '';
      this.vmtDepFinding = false; this.vmtDepQ = ''; this.vmtDepHits = [];
      const r = await this.api('/api/vms/' + v.id + '/dependencies', { quiet: true }).catch(e => { this.vmTestsError = (e && e.message) || String(e); return null; });
      if (!r || !this.vmTestsOpen || !this.vmtVm || this.vmtVm.id !== v.id) return;
      this.vmtDepInfo = r;
      this.vmtDeps = (r.dependsOn || []).map(d => Object.assign({}, d));
      this.vmtDepsBase = this.vmtDepKey(this.vmtDeps);
    },
    vmtDepMax() { return ((this.vmtDepInfo && this.vmtDepInfo.maxGroup) || 5) - 1; },
    // Suggestions not already picked, or the search's answer once typed.
    vmtDepOptions() {
      if (String(this.vmtDepQ || '').trim().length >= 2) return this.vmtDepHits;
      return ((this.vmtDepInfo && this.vmtDepInfo.suggested) || []).filter(s => !this.vmtDepOn(s));
    },
    vmtDepNeedy() { return this.vmtRoles.filter(r => /MailServer|SQLServer|WebServer|VBO/.test(r)); },
    vmtDepAddText() {
      if (this.vmtDeps.length) return 'Add another';
      return this.vmtDepNeedy().length ? 'Add the server it needs' : 'Add a machine';
    },
    // Right of the heading: what the group costs.
    vmtDepSum() {
      const v = this.vmtVm; if (!v || !this.vmtDeps.length) return '';
      const mem = this.vmtDeps.reduce((s, d) => s + (Number(d.memoryMib) || 0), Number(v.memory_mib) || 0);
      const per = Number((this.settings && this.settings['placement.minutesPerDependency']) || 10);
      return this.plural(this.vmtDeps.length + 1, 'machine') + ' together' + (mem ? ' · ' + this.mib(mem) : '') + ' · about +' + (per * this.vmtDeps.length) + ' min';
    },
    vmtDepKey(list) { return list.map(d => d.id).sort((a, b) => a - b).join(','); },
    vmtDepsDirty() { return !!this.vmtDepInfo && this.vmtDepKey(this.vmtDeps) !== this.vmtDepsBase; },
    // Mirrors Get-SbaDependencyBootRank on the server.
    vmtDepRank(d) { const r = String((d && d.role) || ''); return /DomainController|GlobalCatalog/.test(r) ? 0 : /DNSServer/.test(r) ? 1 : /SQLServer/.test(r) ? 2 : 3; },
    vmtDepOn(d) { return this.vmtDeps.some(x => x.id === d.id); },
    vmtDepToggle(d) {
      if (!this.canEdit || this.vmTestsBusy) return;
      this.vmTestsError = '';
      if (this.vmtDepOn(d)) { this.vmtDeps = this.vmtDeps.filter(x => x.id !== d.id); return; }
      const max = this.vmtDepMax();
      if (this.vmtDeps.length >= max) { this.vmTestsError = 'At most ' + (max + 1) + ' machines can be started together.'; return; }
      const l = this.vmtDeps.concat([d]);
      this.vmtDeps = l.map((x, i) => [x, i]).sort((a, b) => this.vmtDepRank(a[0]) - this.vmtDepRank(b[0]) || a[1] - b[1]).map(p => p[0]);
    },
    // A machine row from /api/vms in the shape of the server's dependency rows.
    vmtDepFromRow(h) {
      return { id: h.id, name: h.name, vcenter: h.vcenter, role: h.role, memoryMib: h.memory_mib,
               isPresent: !!h.is_present, restorable: !!h.restorable, isExcluded: !!h.is_excluded };
    },
    vmtDepOpenFind() {
      if (this.vmtDepFinding) { this.vmtDepCloseFind(); return; }
      this.vmtDepFinding = true; this.vmTestsError = '';
      this.$nextTick(() => { const i = document.getElementById('vtd-dep-q'); if (i) i.focus(); });
    },
    vmtDepCloseFind() { this.vmtDepFinding = false; this.vmtDepQ = ''; this.vmtDepHits = []; clearTimeout(this._vmtDepTimer); },
    vmtDepFind(q) {
      this.vmtDepQ = q;
      clearTimeout(this._vmtDepTimer);
      const s = String(q || '').trim();
      if (s.length < 2) { this.vmtDepHits = []; return; }
      this._vmtDepTimer = setTimeout(async () => {
        this.vmtDepBusy = true;
        try {
          const rows = await this.api('/api/vms?scope=all&limit=40&q=' + encodeURIComponent(s), { quiet: true });
          if (this.vmtDepQ !== q || !this.vmtVm) return;
          const taken = new Set([this.vmtVm.id, ...this.vmtDeps.map(d => d.id), ...((this.vmtDepInfo && this.vmtDepInfo.usedBy) || []).map(d => d.id)]);
          // Bootable ones first: a machine with no restore point can be picked,
          // but it is rarely the one meant.
          this.vmtDepHits = (rows || []).filter(x => !taken.has(x.id) && !x.is_infrastructure && x.is_present)
            .sort((a, b) => (b.restorable ? 1 : 0) - (a.restorable ? 1 : 0)).slice(0, 8).map(h => this.vmtDepFromRow(h));
        } catch (_) { this.vmtDepHits = []; }
        finally { this.vmtDepBusy = false; }
      }, 200);
    },
    vmtDepPick(d) {
      this.vmtDepToggle(d);
      this.vmtDepCloseFind();
    },
    // Why a machine cannot be booted now, or ''. Shown on its chip.
    vmtDepWhy(d) {
      if (!d.isPresent) return 'Gone from vCenter';
      if (!d.restorable) return 'No restore point';
      return '';
    },
    // A card's second line: what the machine serves, or why it is offered.
    vmtDepTag(d) {
      const w = this.vmtDepWhy(d); if (w) return w;
      if (d.role) return this.vmtDepRoleShort(d.role);
      return d.why || (d.memoryMib ? this.mib(d.memoryMib) : '');
    },
    // A role in a few words, for a card: the two DC restore modes read the same.
    vmtDepRoleShort(role) {
      const r = String(role || '').split(',')[0];
      return /^DomainController/.test(r) ? 'Domain controller' : this.roleLabel(r);
    },
    // A suggestion row's detail: why it is offered, its size, where it is.
    vmtDepOptText(d) {
      const bits = [];
      if (d.why) bits.push(d.why);
      else if (d.role) bits.push(this.vmtDepRoleShort(d.role));
      if (d.memoryMib) bits.push(this.mib(d.memoryMib));
      if (this.vmtVm && d.vcenter && this.vmtVm.vcenter && d.vcenter !== this.vmtVm.vcenter) bits.push(this.vcShort(d.vcenter));
      return bits.join(' · ');
    },
    // Machines a picked one brings along itself (its own dependencies).
    vmtDepNeeds(d) { const n = (d && d.needs) || []; return n.length ? 'brings ' + n.join(', ') : ''; },
    vmtDepTitle(d) {
      const bits = [d.name];
      if (d.why) bits.push(d.why);
      if (d.memoryMib) bits.push(this.mib(d.memoryMib));
      if (this.vmtVm && d.vcenter && this.vmtVm.vcenter && d.vcenter !== this.vmtVm.vcenter) bits.push('in vCenter ' + d.vcenter + ': the lab may not map its network');
      if (d.isExcluded) bits.push('set to Don\'t verify, still booted here');
      const w = this.vmtDepWhy(d); if (w) bits.push(w + ': while it is picked, this machine is Not verified');
      return bits.join(' · ');
    },
    // The one line under the sequence: what will happen, or what to do.
    vmtDepLine() {
      const v = this.vmtVm; if (!v || !this.vmtDepInfo) return { t: '', k: '' };
      const used = ((this.vmtDepInfo.usedBy) || []).map(u => u.name);
      const also = used.length ? ' It is itself started before ' + used.join(', ') + '.' : '';
      if (this.vmtDeps.length) {
        const bad = this.vmtDeps.filter(d => this.vmtDepWhy(d));
        if (bad.length) return { t: bad.map(d => d.name).join(', ') + ' cannot be booted now (' + this.vmtDepWhy(bad[0]).toLowerCase() + '), so ' + v.name + ' is Not verified until it can.' + also, k: 'is-bad' };
        return { t: 'Booted in this order in the same lab; ' + v.name + ' starts once they are up. They are not verified themselves, and if one does not come up, ' + v.name + ' is Not verified, not Failed.' + also, k: '' };
      }
      const needy = this.vmtDepNeedy();
      if (needy.length) return { t: 'A ' + this.roleLabel(needy[0]) + ' test usually needs a domain controller or DNS server running beside it. Booted alone, it can fail for that reason only.' + also, k: 'is-ask' };
      return { t: v.name + ' boots alone. Add a machine it needs, and the lab boots it first.' + also, k: '' };
    },
    vmtDirty() { return this.vmTestsDirty() || this.vmtRolesDirty() || this.vmtTvcDirty() || this.vmtDepsDirty() || this.vmtFqDirty(); },
    async saveVmTests() {
      const v = this.vmtVm; if (!v || !this.vmtDirty()) return;
      // Paused asks why before anything is saved; Cancel saves nothing.
      let fqReason = '';
      if (this.vmtFqDirty() && this.vmtFq === 'paused') {
        const a = await this.askExclusion('exclude', [v]);
        if (!a) return;
        fqReason = a.reason || '';
      }
      this.vmTestsBusy = true; this.vmTestsError = '';
      const said = [];
      try {
        // First: the one the server may refuse (a loop, too large a group),
        // so a refusal leaves the window's other edits unsaved together.
        if (this.vmtDepsDirty()) {
          const r = await this.api('/api/vms/' + v.id + '/dependencies', { method: 'PUT', quiet: true, body: JSON.stringify({ dependsOn: this.vmtDeps.map(d => d.id) }) });
          const names = ((r && r.dependsOn) || []).map(d => d.name);
          this.replaceVm(v.id, { depends_on: names.length ? names.join(',') : null });
          this.vmtDepInfo = r; this.vmtDepsBase = this.vmtDepKey(this.vmtDeps);
          said.push(names.length ? 'started with ' + names.join(', ') : 'started alone');
        }
        if (this.vmtRolesDirty()) {
          const r = await this.api('/api/vms/' + v.id + '/role', { method: 'POST', quiet: true, body: JSON.stringify({ role: this.vmtRoles.join(',') }) });
          // The server's normalised value, not what was sent.
          const role = (r && 'role' in r) ? (r.role || null) : (this.vmtRoles.join(',') || null);
          this.replaceVm(v.id, { role: role });
          this.vmtVm = this.vms.find(x => x.id === v.id) || Object.assign({}, v, { role: role });
          said.push(role ? this.roleLabel(role) : 'no role, so no application test');
        }
        if (this.vmtTvcDirty()) {
          const r = await this.api('/api/vms/' + v.id + '/testvcenter', { method: 'PUT', quiet: true, body: JSON.stringify({ vcenter: this.vmtTvc || null }) });
          const tv = (r && 'test_vcenter' in r) ? (r.test_vcenter || null) : (this.vmtTvc || null);
          this.replaceVm(v.id, { test_vcenter: tv });
          this.vmtVm = this.vms.find(x => x.id === v.id) || Object.assign({}, v, { test_vcenter: tv });
          said.push(tv ? 'verified in ' + (tv === 'own' ? 'its own vCenter' : tv) : 'verified where its vCenter\'s setting says');
        }
        if (this.vmtFqDirty()) {
          const k = this.vmtFq;
          const r = await this.api('/api/vms/frequency', { method: 'POST', quiet: true, body: JSON.stringify({ vmIds: [v.id], frequency: k, reason: fqReason }) });
          const d = ((r && r.due) || []).find(x => x.VmId === v.id) || {};
          this.replaceVm(v.id, {
            is_excluded: k === 'paused' ? 1 : 0, exclude_reason: k === 'paused' ? (fqReason || null) : null,
            test_frequency: k === 'paused' ? (v.test_frequency || 'normal') : (d.SetFrequency || (k === 'inherit' ? 'normal' : k)),
            freq_own: k === 'paused' ? v.freq_own : (k === 'inherit' ? 0 : 1),
            due_by: d.Verified ? null : (d.DueBy || null), next_due_by: d.NextDueBy || null, overdue: !!d.Overdue, was_due_by: d.WasDueBy || null
          });
          this.vmtFqBase = k;
          said.push(k === 'paused' ? 'paused' : k === 'inherit' ? this.fqName(d.SetFrequency || 'normal') + ', as its rules say' : this.fqName(k) + ', ' + this.fqEvery(k));
          this.loadSummary(true);
          this.loadRotation();
        }
        if (this.vmTestsDirty()) {
          // every key the server knows is sent: absent ones as null, so a
          // setting taken back to the profile is removed, not left behind
          const body = {};
          for (const k of ((this.vmTests && this.vmTests.keys) || []).map(x => x.Key)) body[k] = this.vmTestDraft[k] === undefined ? null : this.vmTestDraft[k];
          const r = await this.api('/api/vms/' + v.id + '/tests', { method: 'PUT', quiet: true, body: JSON.stringify({ overrides: body }) });
          const ov = (r && r.overrides) || {}, n = Object.keys(ov).length;
          this.replaceVm(v.id, { test_overrides: n ? JSON.stringify(ov) : null });
          said.push(n ? this.plural(n, 'setting') + ' of its own' : 'follows the Test Profile');
        }
        this.dropVmCache();
        this.closeVmTests();
        this.notify(v.name + ': ' + said.join('; ') + '.');
      } catch (e) { this.vmTestsError = e.message || String(e); }
      finally { this.vmTestsBusy = false; }
    },
    // The row badge: how many settings a machine has of its own, and which.
    vmOwnTests(v) {
      if (!v || !v.test_overrides) return [];
      try { const o = JSON.parse(v.test_overrides); return (o && typeof o === 'object' && !Array.isArray(o)) ? Object.keys(o) : []; } catch (_) { return []; }
    },
    // The Tests cell of the machine list: one fixed slot per test, so the
    // column reads down like a grid. A slot is dark when the test runs,
    // faint when it does not, and underlined when the value is the machine's
    // own rather than the Test Profile's. The profile is the SAVED one
    // (_settingsBase), not an edit in progress on the Settings page.
    vmtSlotDefs: [
      { L: 'H', k: 'test.heartbeat',               name: 'Heartbeat' },
      { L: 'P', k: 'test.ping',                    name: 'Ping' },
      { L: 'A', k: null,                           name: 'Application test' },
      { L: 'D', k: 'verify.diskContentValidation', name: 'Disk integrity' },
      { L: 'M', k: 'verify.malwareScan',           name: 'Malware scan' },
      { L: 'Y', k: 'verify.yaraScan',              name: 'YARA scan' }
    ],
    vmtProfile() {
      const s = this._settingsBase || '{}';
      if (vmtProf.src !== s) { let val = {}; try { val = JSON.parse(s) || {}; } catch (_) {} vmtProf = { src: s, val: val }; }
      return vmtProf.val;
    },
    vmtOverrides(v) {
      try { const o = JSON.parse((v && v.test_overrides) || '{}'); return (o && typeof o === 'object' && !Array.isArray(o)) ? o : {}; } catch (_) { return {}; }
    },
    // Off in production, it boots without network and only the heartbeat is
    // tested (the run's rule, Sba.Orchestrator); the cell says so in advance.
    vmtNoNet(v) {
      return !!(v && v.power_state && v.power_state !== 'POWERED_ON' && this.vmtProfile()['test.poweredOffWithoutNetwork']);
    },
    vmtSlots(v) {
      const p = this.vmtProfile(), o = this.vmtOverrides(v), noNet = this.vmtNoNet(v), roles = this.vmRoles(v);
      return this.vmtSlotDefs.map(d => {
        let on, own = false, grp = false, why = '';
        if (!d.k) { on = roles.length > 0; why = on ? this.roleLabel(v.role) : 'no role'; }
        else {
          const gr = this.vmGroupTests(v);
          own = o[d.k] !== undefined; grp = !own && d.k in gr.values;
          on = !!(own ? o[d.k] : grp ? gr.values[d.k] : p[d.k]);
          why = own ? 'this machine’s own' : grp ? gr.from[d.k] : 'Test Profile';
        }
        if (noNet && (d.L === 'P' || d.L === 'A')) { on = false; why = 'powered off, boots without network'; }
        if (noNet && d.L === 'H') { on = true; why = 'powered off, the only test'; }
        return { L: d.L, on: on, own: own, grp: grp, t: d.name + ': ' + (on ? 'on' : 'off') + ' (' + why + ')' };
      });
    },
    // Own values the slots cannot show: boot times, memory, firewall, rule.
    vmtMore(v) {
      const shown = this.vmtSlotDefs.map(d => d.k);
      return Object.keys(this.vmtOverrides(v)).filter(k => !shown.includes(k));
    },
    // The Tests cell's hover card (07/11/2026): each test with where its
    // value comes from, the machine's other settings, where it is verified.
    tcard: { v: null, x: 0, y: 0, below: false },
    _tcTimer: null,
    _tcWatch: null,
    tcShow(e, v) {
      clearTimeout(this._tcTimer);
      const el = e.currentTarget, r = el.getBoundingClientRect();
      const gone = () => !el.isConnected || !el.getClientRects().length;
      this._tcTimer = setTimeout(() => {
        if (gone()) return;
        const W = 340, H = 330, vw = document.documentElement.clientWidth, vh = window.innerHeight;
        let x = r.left - W - 10; if (x < 8) x = Math.min(vw - W - 8, r.right + 10);
        let y = r.top - 12; if (y + H > vh - 8) y = Math.max(8, vh - H - 8);
        this.tcard = { v: v, x: Math.round(x), y: Math.round(y) };
        // A cell redrawn away under the pointer never says the pointer left.
        clearInterval(this._tcWatch);
        this._tcWatch = setInterval(() => { if (gone()) this.tcHide(); }, 400);
      }, 180);
    },
    // Left alone while it is hidden already. Hiding it a second time is what
    // left the empty white box in the top-left corner of the page (16/11 to
    // 24/11/2026): a pointer that crossed a Tests cell faster than the card
    // opens called this with no card up, the card's position was written
    // again, and with it went the display:none that x-show had set (see
    // tests/smoke.py, "x-show with a style string").
    tcHide() {
      clearTimeout(this._tcTimer); clearInterval(this._tcWatch);
      if (this.tcard.v) this.tcard = { v: null, x: 0, y: 0 };
    },
    tcData(v) {
      if (!v) return null;
      const p = this.vmtProfile(), o = this.vmtOverrides(v), g = this.vmGroupTests(v), noNet = this.vmtNoNet(v), roles = this.vmRoles(v);
      const rows = this.vmtSlotDefs.map(d => {
        let on, src, kind;
        if (!d.k) { on = roles.length > 0; src = on ? roles.map(r => this.roleLabel(r)).join(', ') : 'no role set'; kind = on ? 'own' : 'profile'; }
        else if (o[d.k] !== undefined) { on = !!o[d.k]; src = 'this machine'; kind = 'own'; }
        else if (d.k in g.values) { on = !!g.values[d.k]; src = g.from[d.k]; kind = 'rule'; }
        else { on = !!p[d.k]; src = 'Test Profile'; kind = 'profile'; }
        if (noNet && (d.L === 'P' || d.L === 'A')) { on = false; src = 'skipped: powered off'; kind = 'skip'; }
        if (noNet && d.L === 'H') { on = true; src = 'the only test while powered off'; kind = 'skip'; }
        return { L: d.L, name: d.name, on, src, kind };
      });
      const extra = [];
      for (const k of ['test.maxBootTimeSec', 'test.appInitTimeoutSec', 'test.allocatedMemoryPct', 'test.disableWindowsFirewall', 'verify.yaraRule', 'test.appCredential']) {
        if (o[k] !== undefined) extra.push({ t: this.vmTestChipStatic(k, o[k]), src: 'this machine', kind: 'own' });
        else if (k in g.values) extra.push({ t: this.vmTestChipStatic(k, g.values[k]), src: g.from[k], kind: 'rule' });
      }
      const tv = this.vmTestVc(v);
      const place = tv.from ? { t: this.placeText(tv.vc, v), src: tv.from === 'machine' ? 'this machine' : tv.from === 'tag' ? 'tag ' + tv.tag : tv.from === 'folder' ? 'folder ' + tv.folder : 'Settings', kind: tv.from === 'machine' ? 'own' : 'rule' } : null;
      const fk = this.fqOf(v), fs = this.fqSrc(v);
      const fq = { t: this.fqName(fk) + (fk === 'paused' ? '' : ', ' + this.fqEvery(fk)), src: fs, kind: fs === 'this machine' ? 'own' : fs === 'default' ? 'profile' : 'rule' };
      return { name: v.name, rows, extra, place, noNet, fq };
    },
    vmtTitle(v) {
      const o = this.vmtOverrides(v);
      const lines = this.vmtSlots(v).map(s => s.t);
      const more = this.vmtMore(v);
      if (more.length) lines.push('Also its own: ' + more.map(k => this.vmTestChipStatic(k, o[k])).join(', '));
      if (v.test_vcenter) lines.push('Verified in ' + this.placeText(v.test_vcenter, v) + ' (its own choice)');
      lines.push(this.fqBtnTip(v));
      lines.push('', this.canEdit ? 'Click to change this machine’s test settings' : 'Click to see this machine’s test settings');
      return lines.join('\n');
    },
    async loadOverrideList() { this.overrideList = await this.api('/api/tests/overrides', { quiet: true }).catch(() => []) || []; },
    async openVmById(id) {
      this.go('vms');
      await this.$nextTick();
      for (let i = 0; i < 40 && !this.vms.length; i++) await new Promise(r => setTimeout(r, 100));
      const v = this.vms.find(x => x.id === id);
      if (v) this.openVm(v);
    },

    // The same chip without the open machine's key list (Test Profile page).
    vmTestChipStatic(k, v) {
      const unit = { 'test.maxBootTimeSec': ' s', 'test.appInitTimeoutSec': ' s', 'test.allocatedMemoryPct': '%' }[k];
      const short = { 'test.maxBootTimeSec': 'Max boot', 'test.appInitTimeoutSec': 'App init', 'test.allocatedMemoryPct': 'Memory',
        'test.heartbeat': 'Heartbeat', 'test.ping': 'Ping', 'verify.diskContentValidation': 'Disk integrity',
        'verify.malwareScan': 'Malware scan', 'verify.yaraScan': 'YARA', 'verify.yaraRule': 'YARA rule' }[k] || k;
      if (k === 'test.disableWindowsFirewall') return v ? 'Firewall off in lab' : 'Firewall on in lab';
      if (k === 'test.appCredential') return 'App test as ' + this.vbrCredName(v);
      if (typeof v === 'boolean') return short + ' ' + (v ? 'on' : 'off');
      return short + ' ' + v + (unit || '');
    },
    vmIsOpen(v) { return !!(this.vmDetail && v && this.vmDetail.vm.id === v.id); },

    // The last verification in the tool's own terms. "Verified" is what the
    // tool exists to establish -- booted from its backup and answered -- so
    // it is the word, rather than Veeam's Success / Failed. A failure says
    // "Failed" rather than "failed to boot" because it may have been the
    // application test, or the lab, that did not pass.
    vmVerdict(v) {
      const I = {
        ok:    '<svg viewBox="0 0 16 16" width="13" height="13"><path d="M3.5 8.4l2.9 2.9 6.1-6.3" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"/></svg>',
        warn:  '<svg viewBox="0 0 16 16" width="13" height="13"><path d="M8 4v5" stroke="currentColor" stroke-width="2.1" stroke-linecap="round"/><circle cx="8" cy="12" r="1.2" fill="currentColor"/></svg>',
        crit:  '<svg viewBox="0 0 16 16" width="13" height="13"><path d="M4.6 4.6l6.8 6.8M11.4 4.6l-6.8 6.8" stroke="currentColor" stroke-width="2.1" stroke-linecap="round"/></svg>',
        never: '<svg viewBox="0 0 16 16" width="13" height="13"><circle cx="8" cy="8" r="5.2" fill="none" stroke="currentColor" stroke-width="1.6" stroke-dasharray="2.4 2.2"/></svg>'
      };
      switch (v && v.last_result) {
        case 'Success': return { k: 'ok',    label: +v.last_boot_only ? 'Booted only' : 'Verified', icon: I.ok };
        case 'Warning': return { k: 'warn',  label: 'Warning',        icon: I.warn };
        case 'Failed':  return { k: 'crit',  label: 'Failed',         icon: I.crit };
        default:        return { k: 'never', label: 'Never verified', icon: I.never };
      }
    },
    // The Status cell as one sentence. Recent dates read as "today" or
    // "3 days ago"; anything older than a week is the date itself.
    vmStatusText(v) {
      const d = v && v.last_verified_date;
      if (!v || !v.last_result || !d) return v && v.blocked_reason ? 'Not verified yet \u2014 infrastructure problem' : 'Never verified';
      const days = Math.floor((Date.now() - new Date(d + 'T12:00:00').getTime()) / 86400000);
      const when = days <= 0 ? 'today' : days === 1 ? 'yesterday' : days <= 7 ? days + ' days ago' : 'on ' + this.fmtDay(d);
      if (+v.last_boot_only) return 'Booted only, ' + when;
      if (v.last_result === 'Success') return 'Verified ' + when;
      if (v.last_result === 'Warning') return 'Verified with a warning ' + when;
      const n = this.vmFailRun(v);
      const nth = n % 100 >= 11 && n % 100 <= 13 ? n + 'th' : n + ({ 1: 'st', 2: 'nd', 3: 'rd' }[n % 10] || 'th');
      return 'Failed ' + when + (n > 1 ? ' — ' + nth + ' time' : '');
    },
    // Oldest to newest, as short keys for the strip.
    vmRecent(v) {
      const k = { Success: 'ok', Warning: 'warn', Failed: 'crit' };
      return String((v && v.recent_results) || '').split(',').filter(Boolean).map(r => k[r] || 'idle').reverse();
    },
    // Failures in a row, counting back from the newest.
    vmFailRun(v) {
      const r = String((v && v.recent_results) || '').split(',').filter(Boolean);
      let n = 0; for (const x of r) { if (x === 'Failed') n++; else break; }
      return n;
    },
    vmVerdictTitle(v) {
      const w = { ok: 'passed', warn: 'warning', crit: 'failed', idle: '?' };
      const rec = this.vmRecent(v);
      const head = +v.last_boot_only ? 'Booted from its backup; every test is off, so nothing more was checked'
                 : v.last_result === 'Success' ? 'Booted from its backup and passed every test'
                 : v.last_result === 'Warning' ? 'Booted and answered, with a warning worth reading'
                 : v.last_result === 'Failed'  ? 'The last verification did not pass'
                 : 'Never verified by this tool yet';
      const fr = this.vmFailRun(v);
      return head + (fr > 1 ? ' — ' + fr + ' times in a row' : '') + (rec.length > 1 ? '\nLast ' + rec.length + ', oldest first: ' + rec.map(x => w[x]).join(', ') : '') +
             (v.blocked_reason ? '\n\nThe latest try was not a verdict \u2014 an infrastructure problem, not the machine. It is tried again on the next run.\n' + v.blocked_reason : '');
    },

    // The drawer walks the list as it is shown -- filters, search and sort
    // included -- skipping machines with no record to open.
    vmNeighbour(dir) {
      if (!this.vmDetail) return null;
      const rows = this.vmOrdered();
      let i = rows.findIndex(r => r.id === this.vmDetail.vm.id);
      if (i < 0) return null;
      for (i += dir; i >= 0 && i < rows.length; i += dir) if (this.vmCanOpen(rows[i])) return rows[i];
      return null;
    },
    vmStep(dir) {
      const n = this.vmNeighbour(dir);
      if (!n) return;
      if (this.vmTree()) {
        // Open the folders it is in, so its row is there to scroll to.
        const next = Object.assign({}, this.vmFolderOpen);
        for (const k of (this.vmTreeOf().anc.get(n.id) || [])) next[k] = true;
        this.vmFolderOpen = next;
      } else {
        const rows = this.vmRows(), i = rows.indexOf(n);
        this.vmPg = Math.floor(i / this.vmPgSize) + 1;          // turn the page with it
      }
      this.openVm(n);
      this.$nextTick(() => {
        const tr = document.querySelector('tr[data-vmid="' + n.id + '"]');
        if (tr) tr.scrollIntoView({ block: 'nearest' });
      });
    },
    vmPosText() {
      if (!this.vmDetail) return '';
      const rows = this.vmOrdered(), i = rows.findIndex(r => r.id === this.vmDetail.vm.id);
      return i < 0 ? '' : (i + 1) + ' of ' + rows.length;
    },
    vmDrawerKey(e) {
      if (!this.vmDetail || this.page !== 'vms' || this.mailDlg.open || this.vmTestsOpen) return;
      const t = e.target && e.target.tagName;
      if (t === 'INPUT' || t === 'TEXTAREA' || t === 'SELECT') return;
      if (e.key === 'ArrowDown') { e.preventDefault(); this.vmStep(1); }
      else if (e.key === 'ArrowUp') { e.preventDefault(); this.vmStep(-1); }
    },

    // Is there a record to open at all? A machine nothing backs up has no
    // restore point, no verification and no history, so the panel was a
    // heading over an empty table. Stale machines (gone from vCenter but with
    // backups) DO have a history worth reading, so they stay openable.
    // Role and Exclude only mean something for a machine the rotation can
    // draw. On Unprotected (no backup at all), Infrastructure (lab proxies and
    // vCLS agents) and Stale (gone from vCenter) they were two dead controls
    // on every row: a role nothing will ever test with, and an exclusion from
    // a pool the machine is not in.
    vmShowRotationCols() {
      return ['unprotected', 'infrastructure', 'stale'].indexOf(this.vmScope) === -1;
    },

    vmColSpan() {
      return (this.vmShowRotationCols() ? 8 : 6) +
             (this.canEdit ? 1 : 0) +
             (this.vmScope === 'stale' ? 2 : 0);
    },

    // ---- verify these machines now ---------------------------------------
    //
    // The rotation answers "what should be proven next"; this answers "prove
    // this one, now" -- after a restore, before a migration, or when somebody
    // asks whether a particular backup is any good. Same engine, same history,
    // and the result counts towards coverage exactly like a scheduled run,
    // because a verification is a verification whoever asked for it.

    vmPicked(v) { return !!(v && this.vmPick[v.id]); },

    togglePick(v) {
      if (!v) return;
      if (this.vmPick[v.id]) { delete this.vmPick[v.id]; } else { this.vmPick[v.id] = true; }
      // Alpine tracks the object, not its keys: reassign so the count updates.
      this.vmPick = Object.assign({}, this.vmPick);
    },

    pickedIds() { return Object.keys(this.vmPick).map(Number).filter(n => n > 0); },
    pickedCount() { return this.pickedIds().length; },
    clearPick() { this.vmPick = {}; },

    // ---- the same selection, used for exclusion --------------------------
    //
    // Exclusion is a decision about a population -- a whole test environment,
    // everything belonging to a retired application, an entire backup job on
    // its way out -- and it could only be expressed one row at a time, with a
    // confirm and a round trip each. The checkboxes for "Verify now" were
    // already here; they just did not drive anything else.
    //
    // The two counts are kept apart on purpose. A selection can hold both
    // states at once, and a single "Toggle" button would then silently invert
    // some machines out of the rotation while pulling others in. Each button
    // acts only on the machines it can actually change, and hides when there
    // are none, so the number on it is always the number that will move.
    pickedVms() { return this.vms.filter(v => this.vmPick[v.id]); },
    pickedExcludable() { return this.pickedVms().filter(v => !v.is_excluded).length; },
    // Only those that land in the In rotation list, as the button says: one
    // gone from vCenter or with nothing to boot would not.
    pickedIncludable() { return this.pickedVms().filter(v => this.canRejoin(v)).length; },
    canRejoin(v) { return !!(v.is_excluded && v.is_present && v.restorable); },

    async bulkExclude(excluded) {
      const targets = this.pickedVms().filter(v => excluded ? !v.is_excluded : this.canRejoin(v));
      if (!targets.length) return;
      const ids = targets.map(v => v.id);
      const names = targets.map(v => v.name);
      const shown = names.slice(0, 8).join(', ') + (names.length > 8 ? ' and ' + (names.length - 8) + ' more' : '');
      let reason = '';
      const a = await this.askExclusion(excluded ? 'exclude' : 'include', targets);
      if (!a) return;                         // cancelled: nothing is sent
      reason = excluded ? a.reason : '';
      this.busy = true;
      try {
        const r = await this.api('/api/vms/exclude', {
          method: 'POST',
          body: JSON.stringify({ vmIds: ids, excluded: excluded, reason: reason })
        });
        this.clearPick();
        this.dropVmCache();
        await this.loadVms();
        this.loadSummary(true);
        this.loadRotation();
        const n = (r && typeof r.changed === 'number') ? r.changed : ids.length;
        this.notify(this.plural(n, 'machine') + ' ' + (excluded ? ': set to Don\'t verify.' : ': back in the rotation from the next run.'));
      } finally { this.busy = false; }
    },

    // The visible rows only: "select all" that quietly picks machines behind a
    // filter is how people boot things they never saw.
    visibleRows() {
      return this.vmRows().filter(v => this.vmCanVerify(v));
    },
    allVisiblePicked() {
      const rows = this.visibleRows();
      return rows.length > 0 && rows.every(v => this.vmPick[v.id]);
    },
    toggleAllVisible() {
      const rows = this.visibleRows();
      const next = Object.assign({}, this.vmPick);
      if (this.allVisiblePicked()) { for (const v of rows) delete next[v.id]; }
      else { for (const v of rows) next[v.id] = true; }
      this.vmPick = next;
    },

    // A machine with no restore point has nothing to boot. Everything else is
    // fair game, including excluded machines and ones that have left vCenter:
    // "does this decommissioned server's backup still start?" is exactly the
    // question this feature exists for.
    vmCanVerify(v) { return !!(v && ((v.restore_points || 0) > 0 || v.latest_rp_utc)); },

    // Opens the confirmation with the placement the run would use. The run
    // itself starts only from confirmVerify().
    // ---- sandboxes (05/10/2026) ---------------------------------------------
    // Machines booted from their backups in a virtual lab and left running for
    // somebody to work in. Picked on the Virtual machines page, watched and
    // stopped on the Virtual Labs page, where the lab is marked as taken.
    async loadScanLicense() {
      try { this.scanLic = await this.api('/api/license', { quiet: true }); } catch (_) { this.scanLic = null; }
    },
    // The accounts in Veeam's Credentials Manager (1.7.0), for the account an
    // application test runs as. null = not read yet; [] = none or unreadable.
    vbrCreds: null,
    vbrCredsBusy: false,
    async loadVbrCreds(fresh) {
      if (this.vbrCredsBusy || (this.vbrCreds && !fresh)) return;
      this.vbrCredsBusy = true;
      try { this.vbrCreds = await this.api('/api/veeam/credentials' + (fresh ? '?fresh=1' : ''), { quiet: true }) || []; }
      catch (_) { this.vbrCreds = this.vbrCreds || []; }
      finally { this.vbrCredsBusy = false; }
    },
    // An account id as the operator knows it: its user name, or a note when
    // it has gone from VBR. '' is Veeam's own service account.
    vbrCredName(id) {
      if (!id) return 'Veeam service account';
      const c = (this.vbrCreds || []).find(x => String(x.id).toLowerCase() === String(id).toLowerCase());
      return c ? c.name : (this.vbrCreds ? 'An account no longer in VBR' : 'Reading…');
    },
    // <option>s for a credential select, as HTML (an x-for inside a select in
    // an x-if threw on close; see vmtTvcOptionsHtml). The current value is
    // kept even when VBR no longer has it, so it shows and can be changed.
    // Windows and domain accounts first, the rest (root, SSH keys) apart. Two
    // accounts with one name are told apart by their description, else by
    // when they were added.
    vbrCredOptionsHtml(cur, inheritText) {
      const esc = s => String(s).replace(/[&<>"]/g, ch => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[ch]);
      const list = (this.vbrCreds || []).slice();
      const curL = String(cur == null ? '' : cur).toLowerCase();
      const opt = (v, t) => '<option value="' + esc(v) + '"' + (String(v).toLowerCase() === curL ? ' selected' : '') + '>' + esc(t) + '</option>';
      const label = c => this.vbrCredLabel(c, list);
      let html = '';
      if (inheritText !== undefined) html += opt('__inherit', inheritText);
      html += opt('', 'Veeam service account (no account given)');
      const win = list.filter(c => c.windows), other = list.filter(c => !c.windows);
      if (win.length) html += '<optgroup label="Windows and domain accounts">' + win.map(c => opt(c.id, label(c))).join('') + '</optgroup>';
      if (other.length) html += '<optgroup label="Other accounts">' + other.map(c => opt(c.id, label(c))).join('') + '</optgroup>';
      if (cur && cur !== '__inherit' && !list.some(c => String(c.id).toLowerCase() === curL)) html += opt(cur, 'An account no longer in VBR');
      return html;
    },
    vbrCredLabel(c, list) {
      const same = (list || this.vbrCreds || []).filter(x => String(x.name).toLowerCase() === String(c.name).toLowerCase()).length > 1;
      const d = String(c.description || '').trim();
      const useful = d && d.toLowerCase() !== String(c.name).toLowerCase();
      if (useful) return c.name + ' — ' + d;
      if (same && c.changed) return c.name + ' — added ' + this.fmtDay(c.changed);
      return c.name;
    },
    // The account that plainly belongs to this machine: MACHINE\user, or
    // one whose description names the machine. Offered with one click.
    vbrCredFor(v) {
      if (!v || !this.vbrCreds) return null;
      const n = String(v.name || '').toLowerCase(); if (!n) return null;
      const win = this.vbrCreds.filter(c => c.windows);
      return win.find(c => String(c.name).toLowerCase().startsWith(n + '\\') && /\\administrator$/i.test(c.name))
          || win.find(c => String(c.name).toLowerCase().startsWith(n + '\\'))
          || win.find(c => String(c.description || '').toLowerCase().includes(n))
          || null;
    },
    scanLicTone() {
      const a = this.scanLic && this.scanLic.Allowed;
      return a === true ? 'ok' : (a === false ? 'warn' : 'info');
    },
    async openWhatsNew() {
      this.whatsNew = { open: true, data: this.whatsNew.data, loading: !this.whatsNew.data };
      this.wnSel = 0; this.wnOpen = ''; this.wnKind = 'all'; this.wnArea = '';
      if (!this.whatsNew.data) {
        try {
          const d = await this.api('/api/whatsnew', { quiet: true });
          if (d) { d.Releases = this.tlList(d.Releases); for (const r of d.Releases) { r.Groups = this.tlList(r.Groups); for (const g of r.Groups) g.Items = this.tlList(g.Items); } }
          this.whatsNew = Object.assign({}, this.whatsNew, { data: d, loading: false });
        } catch (e) { this.whatsNew = Object.assign({}, this.whatsNew, { loading: false }); this.notify('The release notes could not be read: ' + e.message, 'warn'); }
      }
    },
    // A release note's own light markup: **bold** and `code`, after escaping.
    // [text](#settings/labs) is a link into the console: the page it names,
    // reached by a click that closes this window (wnLinkClick).
    wnHtml(t) {
      return this.tlEsc(t)
        .replace(/\[([^\]]+)\]\(#([a-z0-9/_-]+)\)/g, '<a class="wn-link" href="#$2" data-wn-go="$2">$1</a>')
        .replace(/\*\*(.+?)\*\*/g, '<strong>$1</strong>').replace(/`([^`]+)`/g, '<code>$1</code>');
    },
    wnLinkClick(ev) {
      const a = ev.target && ev.target.closest ? ev.target.closest('a[data-wn-go]') : null;
      if (!a) return;
      // Before the row it sits in can fold or unfold.
      ev.preventDefault(); ev.stopPropagation();
      const to = a.dataset.wnGo;
      this.whatsNew = Object.assign({}, this.whatsNew, { open: false });
      this.$nextTick(() => this.go(to));
    },
    // What's new, third design (08/11/2026). Each note is sorted into the
    // part of the console it touches (Machines, Virtual labs, Runs, ...) and
    // marked New / Improved / Fixed from its own wording; its first sentence
    // is the headline, the rest opens as a list of short lines.
    wnSel: 0,
    wnOpen: '',
    wnKind: 'all',
    wnArea: '',
    wnRel() { const d = this.whatsNew.data; return d && d.Releases && d.Releases.length ? d.Releases[Math.min(this.wnSel, d.Releases.length - 1)] : null; },
    wnPickRel(i) { this.wnSel = i; this.wnOpen = ''; this.wnKind = 'all'; this.wnArea = ''; if (this.$refs.wnList) this.$refs.wnList.scrollTop = 0; },
    wnParse(raw, group) {
      let t = String(raw).trim();
      const fixPrefix = /^fix(ed)?\s*:\s*/i.test(t);
      t = t.replace(/^fix(ed)?\s*:\s*/i, '');
      // Sentences: a stop, a space, then a capital, a quote or a bracket --
      // so 1.5.22, 12/11/2026 and "e.g. a lab" stay whole.
      const sent = t.split(/(?<=[.!?])\s+(?=[A-Z"“(])/).map(s => s.trim()).filter(Boolean);
      let head = sent.shift() || t;
      // A long first sentence gives up its tail after a colon or semicolon.
      const cut = head.length > 100 ? head.search(/[:;] /) : -1;
      if (cut > 20 && cut < 100) {
        const after = head.slice(cut + 2);
        sent.unshift(after.charAt(0).toUpperCase() + after.slice(1));
        head = head.slice(0, cut) + '.';
      }
      head = head.charAt(0).toUpperCase() + head.slice(1);
      const g = String(group || '');
      const kind = fixPrefix || /fix/i.test(g) ||
          /\b(crash\w*|could not|did not|didn't|was cut|was never|were never|wrongly|broke|broken|counted .{1,60} as)\b/i.test(head) ||
          /\b(said|showed|read) .{1,80}; it now\b/i.test(head) ? 'fixed'
        : /\b(redesign\w*|no longer|is now|are now|now (sits?|says?|uses?|shows?|reads?|opens?)|instead of|again|gone|shorter|moved|renamed|follow one system|simplified)\b/i.test(head) ? 'improved'
        : 'new';
      // The CHANGELOG's own group heading wins, then the headline, then the
      // whole note; a note that names no area is about the console itself.
      const pick = s => WN_AREAS.find(a => a.re.test(s));
      const area = (g && !/^(changes|fixed|fixes)$/i.test(g) && pick(g)) || pick(head) || pick(t);
      return { head: head, rest: sent, kind: kind, area: area ? area.key : 'console' };
    },
    wnItems() {
      const r = this.wnRel();
      if (!r) return [];
      // Parsed once per release, cached outside Alpine's proxies.
      const key = window.Alpine && Alpine.raw ? Alpine.raw(r) : r;
      let out = WN_PARSED.get(key);
      if (!out) {
        out = [];
        for (const g of r.Groups || []) for (const raw of g.Items || []) out.push(Object.assign({ id: out.length }, this.wnParse(raw, g.Title)));
        WN_PARSED.set(key, out);
      }
      return out;
    },
    wnCount(kind) { const all = this.wnItems(); return kind === 'all' ? all.length : all.filter(i => i.kind === kind).length; },
    wnSections() {
      const items = this.wnItems().filter(i => this.wnKind === 'all' || i.kind === this.wnKind);
      const order = { fixed: 2, improved: 1, new: 0 };
      return WN_ORDER.map(k => WN_AREAS.find(a => a.key === k)).map(a => ({ key: a.key, name: a.name, icon: a.icon,
        items: items.filter(i => i.area === a.key).sort((x, y) => order[x.kind] - order[y.kind] || x.id - y.id) }))
        .filter(s => s.items.length);
    },
    wnGo(key) {
      const box = this.$refs.wnList, el = box && box.querySelector('[data-wn-area="' + key + '"]');
      if (!el) return;
      this.wnArea = key;
      box.scrollTo({ top: el.offsetTop, behavior: 'smooth' });
    },
    wnSpy() {
      const box = this.$refs.wnList;
      if (!box) return;
      let cur = '';
      for (const el of box.querySelectorAll('[data-wn-area]')) if (el.offsetTop <= box.scrollTop + 24) cur = el.dataset.wnArea;
      if (box.scrollTop + box.clientHeight >= box.scrollHeight - 2) { const all = box.querySelectorAll('[data-wn-area]'); if (all.length) cur = all[all.length - 1].dataset.wnArea; }
      this.wnArea = cur;
    },
    wnKindLabel(k) { return k === 'fixed' ? 'Fixed' : (k === 'improved' ? 'Improved' : 'New'); },
    wnDate(r) {
      const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(r.Date || '');
      return m ? m[3] + '/' + m[2] + '/' + m[1] : (r.Date || '');
    },
    async sandboxPicked(only) {
      const ids = Array.isArray(only) ? only : this.pickedIds();
      if (!ids.length) return;
      if (ids.length > 9) { this.notify('A sandbox holds at most 9 machines.', 'warn'); return; }
      this.sbAsk = { open: true, loading: true, busy: false, error: '', opts: null, labId: null, ids: ids, access: {}, noAcc: false };
      try {
        const o = await this.api('/api/sandboxes/options?ids=' + ids.join(','), { quiet: true });
        if (!this.sbAsk.open) return;
        o.Machines = this.tlList(o.Machines); o.Labs = this.tlList(o.Labs);
        for (const l of o.Labs) { l.Notes = this.tlList(l.Notes); l.Networks = this.tlList(l.Networks); }
        const first = o.Labs.find(l => l.Selectable);
        this.sbAsk = Object.assign({}, this.sbAsk, { opts: o, loading: false, labId: first ? first.Id : null });
      } catch (e) {
        this.sbAsk = Object.assign({}, this.sbAsk, { loading: false, error: 'The labs could not be read: ' + (e.message || e) });
      }
    },
    // Access addresses typed in the dialog, trimmed; only the filled ones.
    sbAccessMap() {
      const out = {};
      for (const k of Object.keys(this.sbAsk.access || {})) { const v = String(this.sbAsk.access[k] || '').trim(); if (v) out[k] = v; }
      return out;
    },
    sbAccessBad() {
      const vals = Object.values(this.sbAccessMap());
      const bad = vals.filter(v => !/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.test(v) || v.split('.').some(n => +n > 255));
      if (bad.length) return 'Not an IPv4 address: ' + bad.join(', ');
      if (new Set(vals).size !== vals.length) return 'Each machine needs its own access address.';
      return '';
    },
    closeSbAsk() { if (!this.sbAsk.busy) this.sbAsk = Object.assign({}, this.sbAsk, { open: false }); },
    sbAskLab() { const o = this.sbAsk.opts; return o ? o.Labs.find(l => l.Id === this.sbAsk.labId) : null; },
    sbAskProblems() { const o = this.sbAsk.opts; return o ? o.Machines.filter(m => m.Problem) : []; },
    sbLabTag(l) {
      switch (l.State) {
        case 'free':        return { text: 'Free', cls: 'ok' };
        case 'sandbox':     return { text: 'Running a sandbox', cls: 'accent' };
        case 'run':         return { text: 'Verifying now', cls: 'live' };
        case 'off':         return { text: 'Out of service', cls: 'off' };
        default:            return { text: 'Not usable', cls: 'off' };
      }
    },
    sbMem(mib) { return mib ? (Math.round(mib / 102.4) / 10) + ' GB' : '—'; },
    // The machines left without an access address (20/11/2026): before the
    // sandbox is created the dialog says what that means, and asks.
    sbNoAccess() {
      const o = this.sbAsk.opts, m = this.sbAccessMap();
      return o ? o.Machines.filter(x => !m[x.VmId]) : [];
    },
    sbNoAccessAdd() {
      this.sbAsk = Object.assign({}, this.sbAsk, { noAcc: false });
      this.$nextTick(() => {
        const box = [...document.querySelectorAll('.sbx .sbx-acc')].find(e => !String(e.value || '').trim());
        if (box) { box.scrollIntoView({ block: 'center', behavior: 'smooth' }); box.focus(); }
      });
    },
    async confirmSandbox(withoutAccess) {
      const o = this.sbAsk.opts, lab = this.sbAskLab();
      if (!o || !lab || !lab.Selectable || this.sbAskProblems().length) return;
      const accBad = this.sbAccessBad();
      if (accBad) { this.sbAsk = Object.assign({}, this.sbAsk, { error: accBad }); return; }
      if (!withoutAccess && this.sbNoAccess().length) {
        this.sbAsk = Object.assign({}, this.sbAsk, { noAcc: true });
        this.$nextTick(() => { const el = document.querySelector('.sbx-noacc'); if (el) el.scrollIntoView({ block: 'end', behavior: 'smooth' }); });
        return;
      }
      this.sbAsk = Object.assign({}, this.sbAsk, { busy: true });
      try {
        const r = await fetch('/api/sandboxes', {
          method: 'POST', headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ vmIds: o.Machines.map(m => m.VmId), labId: lab.Id, accessIps: this.sbAccessMap() })
        });
        const j = await r.json().catch(() => ({}));
        if (!r.ok) { this.sbAsk = Object.assign({}, this.sbAsk, { busy: false, error: j.error || 'The sandbox could not be created.' }); return; }
        this.sbAsk = Object.assign({}, this.sbAsk, { busy: false, open: false });
        this.clearPick();
        this.sbDockOpen(j.Id, false);
        await this.loadSandboxes();
      } catch (e) {
        this.sbAsk = Object.assign({}, this.sbAsk, { busy: false, error: 'The sandbox could not be created: ' + (e.message || e) });
      }
    },
    async loadSandboxes() {
      let d;
      try { d = await this.api('/api/sandboxes', { quiet: true }); } catch (_) { return; }
      if (!d) return;
      const act = this.tlList(d.Active).map(s => {
        s.Machines = this.tlList(s.Machines); s.Steps = this.tlList(s.Steps); s.Networks = this.tlList(s.Networks);
        for (const m of s.Machines) m.Addresses = this.tlList(m.Addresses);
        return s;
      });
      // A sandbox that just came up: say so wherever the operator is.
      for (const s of act) {
        const was = (this.sandboxes.Active || []).find(x => x.Id === s.Id);
        if (was && was.Status === 'starting' && s.Status === 'ready') this.notify('Sandbox ready in ' + s.LabName + '.');
      }
      for (const s of (this.sandboxes.Active || [])) {
        if (!act.find(x => x.Id === s.Id) && s.Status !== 'starting') this.notify('Sandbox in ' + s.LabName + ' stopped.');
      }
      // History's Sandboxes tab follows a sandbox that started, came up or ended.
      const sig = l => (l || []).map(s => s.Id + ':' + s.Status).join(',');
      const changed = sig(this.sandboxes.Active) !== sig(act);
      this.sandboxes = { Active: act, Recent: this.tlList(d.Recent), loaded: true };
      this.sbDockSync(act);
      if (changed && this.sbHist.loaded && this.page === 'history') this.loadSbHistory();
    },
    // ---- sandbox dock (08/10/2026) -------------------------------------------
    // The sandbox's steps stream in the corner, as a run's do, on every page.
    sbDockOpen(id, mini) {
      this.sbDockSeen[id] = true;
      const d = this.sbDocks.find(x => x.id === id);
      if (d) { d.mini = mini; return; }
      this.sbDocks = this.sbDocks.concat([{ id: id, mini: mini, sb: null }]);
    },
    sbDockClose(d) { this.sbDocks = this.sbDocks.filter(x => x !== d); },
    async sbDockSync(act) {
      // One being built or stopped from elsewhere is picked up, folded.
      for (const s of act) {
        if ((s.Status === 'starting' || s.Status === 'stopping') && !this.sbDockSeen[s.Id]) this.sbDockOpen(s.Id, true);
      }
      for (const d of this.sbDocks) {
        const a = act.find(s => s.Id === d.id);
        if (a) { d.sb = a; continue; }
        // Gone from the active list: stopped, or failed to start. Read once
        // more for how it ended.
        if (d.sb && d.sb.Active === false) continue;
        try {
          const one = await this.api('/api/sandboxes/' + d.id, { quiet: true });
          if (one) {
            one.Machines = this.tlList(one.Machines); one.Steps = this.tlList(one.Steps); one.Networks = this.tlList(one.Networks);
            for (const m of one.Machines) m.Addresses = this.tlList(m.Addresses);
            d.sb = one;
          }
        } catch (_) {}
      }
      this.sbDocks = this.sbDocks.slice();
    },
    // A stop asked for but not yet taken up still reads 'ready' for a while:
    // shown as stopping from the moment it is asked.
    sbDockStatus(s) { return s.Status === 'ready' && s.StopRequestedUtc ? 'stopping' : s.Status; },
    sbDockLive(s) { const st = this.sbDockStatus(s); return st === 'starting' || st === 'stopping'; },
    sbDockPip(s) {
      if (!s) return 'live';
      if (s.Status === 'failed') return 'crit';
      const st = this.sbDockStatus(s);
      if (st === 'ready' || st === 'stopped') return 'ok';
      return 'live';
    },
    sbDockTitle(s) {
      if (!s) return 'Sandbox';
      const lab = s.LabName ? ' in ' + s.LabName : '';
      switch (this.sbDockStatus(s)) {
        case 'starting': return 'Building the sandbox' + lab;
        case 'ready':    return 'Sandbox ready' + lab;
        case 'stopping': return 'Stopping the sandbox' + lab;
        case 'stopped':  return 'Sandbox stopped' + lab;
        case 'failed':   return 'Sandbox not started' + lab;
      }
      return 'Sandbox' + lab;
    },
    // One line: the step it is on, or how it ended.
    sbDockSub(s) {
      if (!s) return 'Starting';
      if (s.Status === 'failed') return s.Error || 'Could not be started';
      const now = this.tlNow(s.Steps);
      if (now) return now.Label;
      if (this.sbDockStatus(s) === 'stopping') return 'Stop asked for; waiting for Veeam';
      if (s.Status === 'ready') return this.plural(s.Machines.length, 'machine') + ' running';
      if (s.Status === 'stopped') return 'Machines powered off, changes discarded';
      const last = s.Steps.length ? s.Steps[s.Steps.length - 1] : null;
      return last ? last.Label : 'Waiting for Veeam';
    },
    sbDockElapsed(s) {
      if (!s) return '';
      if (this.sbDockLive(s)) return this.fmtElapsed(this.tlSecs(this.sbDockStatus(s) === 'stopping' && s.StopRequestedUtc ? s.StopRequestedUtc : s.CreatedUtc));
      if (s.Status === 'ready') return 'up ' + this.sbSince(s);
      return '';
    },
    // The step it is on, with its clock: the same panel as a run's machine.
    sbDockNowHtml(s) {
      const esc = x => this.tlEsc(x);
      const now = this.tlNow(s.Steps);
      if (!now) return '';
      const el = this.tlSecs(now.StartUtc);
      const exp = this.tlExpected(now);
      const pct = exp ? Math.min(100, Math.round(el / exp * 100)) : 0;
      return '<div class="tl-now">' +
        '<div class="tl-now-top"><span class="tl-now-vm">' + esc(s.Machines.map(m => m.Name).join(', ')) + '</span><span class="tl-now-lab">' + esc(s.LabName || '') + '</span></div>' +
        '<div class="tl-now-row"><div class="tl-now-text">' +
          '<div class="tl-now-label">' + (now.Vm ? '<span class="tl-vm">' + esc(now.Vm) + '</span>' : '') + esc(now.Label) + '</div>' +
          (now.Detail ? '<div class="tl-now-detail">' + esc(now.Detail) + '</div>' : '') +
        '</div><div class="tl-now-clock">' + this.fmtElapsed(el) + '</div></div>' +
        (exp ? '<div class="tl-now-est"><div class="tl-now-bar"><i style="width:' + pct + '%"></i></div><span>' +
               (el > exp ? 'Longer than last time (' + this.tlDur(exp) + ')' : 'Last time ' + this.tlDur(exp)) + '</span></div>' : '') +
        '</div>';
    },
    async sbDockGoTo(s) {
      await this.go('labs');
      this.sbScrollTo(s.Id);
    },
    sbBusy() { return (this.sandboxes.Active || []).some(s => this.sbDockLive(s)); },
    sbStatusText(s) {
      if (s.Status === 'starting') return 'Starting';
      if (s.Status === 'ready')    return 'Running';
      if (s.Status === 'stopping') return 'Stopping';
      return s.Status;
    },
    sbSince(s) {
      const from = s.Status === 'ready' && s.ReadyUtc ? s.ReadyUtc : s.CreatedUtc;
      return this.tlDur(this.tlSecs(from));
    },
    // A sandbox up past sandbox.warnHours (20/11/2026): said on its card, with
    // when it stops by itself if sandbox.autoStopHours is set.
    sbAge(s) {
      if (!s || s.Status !== 'ready' || !s.ReadyUtc) return null;
      const h = (Date.now() - new Date(s.ReadyUtc).getTime()) / 3600000;
      const warn = Number(this.settings['sandbox.warnHours'] ?? 8), stop = Number(this.settings['sandbox.autoStopHours'] ?? 0);
      if (!(warn > 0 && h >= warn)) return null;
      const at = stop > 0 ? new Date(new Date(s.ReadyUtc).getTime() + stop * 3600000) : null;
      return { text: 'Up for ' + this.tlDur(Math.round(h * 3600)) + ': no verification run can use this lab meanwhile.' + (at ? ' It stops by itself at ' + this.fmtDate(at) + '.' : ' Stop it when you are done.') };
    },
    // The card's step list is opened by hand once the sandbox is ready; while
    // it starts or stops the corner dock shows the steps (20/11/2026).
    sbOpenSteps(s) { return s.Status === 'ready' && !!this.sbStepsOpen[s.Id]; },
    sbToggleSteps(s) { this.sbStepsOpen = Object.assign({}, this.sbStepsOpen, { [s.Id]: !this.sbStepsOpen[s.Id] }); },
    sbHb(m) {
      const v = m.Heartbeat || '';
      if (v === 'Success') return { cls: 'ok', text: 'Up' };
      if (v === 'Failed') return { cls: 'crit', text: 'No heartbeat' };
      if (m.State === 'Starting' || m.State === 'Planned' || v === 'InProgress' || v === 'Pending' || !v) return { cls: 'live', text: 'Booting' };
      return { cls: 'idle', text: v };
    },
    async sbCopy(text) {
      try { await navigator.clipboard.writeText(text); this.notify('Copied.'); }
      catch (_) { this.notify('Copy failed; select the text instead.', 'warn'); }
    },
    async stopSandbox(s) {
      if (!await this.ask({ title: 'Stop this sandbox?', danger: true, confirmText: 'Stop the sandbox',
            body: 'Veeam powers off ' + this.plural(s.Machines.length, 'machine') + ' in ' + s.LabName +
                  ' and discards every change made in ' + (s.Machines.length === 1 ? 'it' : 'them') +
                  '. The backups themselves were never written to.\n\nThe lab is free for verification runs again afterwards.' })) return;
      try {
        const r = await fetch('/api/sandboxes/' + s.Id + '/stop', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' });
        const j = await r.json().catch(() => ({}));
        if (!r.ok) { this.notify(j.error || 'The sandbox could not be stopped.', 'warn'); return; }
        this.sbDockOpen(s.Id, false);
        await this.loadSandboxes();
      } catch (e) { this.notify('The sandbox could not be stopped: ' + e.message, 'crit'); }
    },
    sbConsoleText(s) {
      return 'Or open their consoles in vCenter: they run on ' + (s.LabHost || 'the lab’s host') +
             ', beside the lab’s proxy appliance' + (s.ProxyAppliance ? ' ' + s.ProxyAppliance : '') + '.';
    },
    sbScrollTo(id) {
      this.$nextTick(() => { const el = document.getElementById('sandbox-' + id); if (el) el.scrollIntoView({ behavior: 'smooth', block: 'start' }); });
    },

    async verifyPicked(only) {
      const ids = Array.isArray(only) ? only : this.pickedIds();
      if (!ids.length) return;
      this.verifyAsk = { open: true, loading: true, busy: false, error: '', plan: null, ids: ids };
      try {
        const p = await this.api('/api/verify/preview?ids=' + ids.join(','), { quiet: true });
        if (this.verifyAsk.open) this.verifyAsk = Object.assign({}, this.verifyAsk, { plan: p, loading: false });
      } catch (e) {
        this.verifyAsk = Object.assign({}, this.verifyAsk, { loading: false, error: 'The plan could not be worked out: ' + (e.message || e) });
      }
    },

    closeVerifyAsk() { if (!this.verifyAsk.busy) this.verifyAsk = Object.assign({}, this.verifyAsk, { open: false }); },

    // The run is as long as its busiest lab, since labs work in parallel and
    // each verifies one machine at a time.
    verifyMinutes() {
      const labs = (this.verifyAsk.plan && this.verifyAsk.plan.Labs) || [];
      return labs.reduce((m, l) => Math.max(m, l.EstimatedMinutes || 0), 0);
    },

    async confirmVerify() {
      const plan = this.verifyAsk.plan;
      if (!plan || !plan.Assignments.length) return;
      // Only the machines that can be verified are sent; the others were
      // shown with their reason and would only be recorded as skipped.
      const ids = plan.Assignments.map(a => a.VmId);
      this.verifyAsk = Object.assign({}, this.verifyAsk, { busy: true });
      this.busy = true;
      try {
        const r = await fetch('/api/verify', {
          method: 'POST', headers: { 'Content-Type': 'application/json' },
          // With the lab the window showed for each: the run keeps to it.
          body: JSON.stringify({ vmIds: ids, labs: plan.Assignments.map(a => ({ vmId: a.VmId, labId: a.LabId })) })
        });
        const j = await r.json().catch(() => ({}));
        if (r.status === 409) { this.notify(j.error || 'A run is already in progress.', 'warn'); this.watchRun(); return; }
        if (!r.ok) { this.notify(j.error || 'Verification could not be started.', 'crit'); return; }
        this.clearPick();
        this.notify('Verifying ' + this.plural(ids.length, 'machine') + '.');
        this.live.onDemand = true;
        this.watchRun();
      } catch (e) {
        this.notify('Verification could not be started: ' + e.message, 'crit');
      } finally {
        this.busy = false;
        this.verifyAsk = Object.assign({}, this.verifyAsk, { busy: false, open: false });
      }
    },

    vmCanOpen(v) {
      if (!v) return false;
      return !!(v.last_verified_date || v.last_result || (v.restore_points || 0) > 0);
    },

    vmNoOpenReason(v) {
      if (!v) return '';
      if (!(v.restore_points || 0)) {
        return v.backup_job_name
          ? 'No restore point yet, so there is nothing to verify or show.'
          : 'No backup job protects this machine, so there is nothing to verify or show.';
      }
      return 'This machine has never been verified, so there is no history to show.';
    },

    async loadVmLog(v) {
      this.vmLogName = v.vm_name;
      this.vmLogVm = v;
      this.vmVlog = null;
      this.vmLog = this.tlList(await this.api('/api/runvm/' + v.id + '/log'));
      if (this.vmLogRaw) this.loadVmVlog();
      this.$nextTick(() => { const el = document.getElementById('vm-steps'); if (el) el.scrollIntoView({ behavior: 'smooth', block: 'start' }); });
    },

    async loadVmVlog() {
      const v = this.vmLogVm;
      if (!v || (this.vmVlog && this.vmVlog.id === v.id)) return;
      this.vmVlog = { id: v.id, loading: true, data: null };
      let data = null;
      try { data = await this.api('/api/runvm/' + v.id + '/veeamlog', { quiet: true }); }
      catch (e) { data = { Found: false, Why: 'The job log could not be read: ' + (e.message || e) }; }
      if (this.vmVlog && this.vmVlog.id === v.id) this.vmVlog = { id: v.id, loading: false, data };
    },
    // The job log's block for a step of Veeam's ("dc1 - Publishing" ->
    // Begin 'Publishing'); of several (a retry), the one nearest in time.
    tlVlogBlock(vlog, s) {
      if (!vlog || !vlog.Found || s.Source !== 'veeam' || !s.Raw) return null;
      const label = String(s.Raw).replace(/^.+? - /, '').trim().toLowerCase();
      const at = new Date(s.StartUtc).getTime();
      let best = null, bd = Infinity;
      for (const b of this.tlList(vlog.Blocks)) {
        if (String(b.Label).trim().toLowerCase() !== label) continue;
        const d = Math.abs(new Date(b.StartUtc).getTime() - at);
        if (isNaN(at) || d < bd) { best = b; bd = isNaN(at) ? 0 : d; }
      }
      return best;
    },
    // The log's trace beside its heading: up to 22 strokes, each as long as
    // the longest of the lines it stands for, an error or a warning in colour.
    tlVlogTrace(lines) {
      const n = Math.min(22, lines.length);
      let h = '';
      for (let i = 0; i < n; i++) {
        const part = lines.slice(Math.floor(i * lines.length / n), Math.floor((i + 1) * lines.length / n));
        const len = Math.max(...part.map(l => String(l.X || '').length));
        h += '<i' + (part.some(l => l.L === 'Error') ? ' class="is-err"' : part.some(l => l.L === 'Warning') ? ' class="is-warn"' : '') +
          ' style="height:' + Math.round(3 + 11 * Math.min(1, len / 70)) + 'px;--k:' + i + '"></i>';
      }
      return '<span class="vtr" aria-hidden="true">' + h + '</span>';
    },
    // A block as Veeam wrote it: "> Key = value" lines as pairs, its result
    // tables as tables, warnings and errors in their colours.
    // Copy, on an opened log: its lines as Veeam wrote them, with their time.
    async tlVlogCopy(e) {
      const btn = e.target.closest && e.target.closest('.vl-copy');
      if (!btn) return;
      const b = this.tlList(this.vmVlog && this.vmVlog.data && this.vmVlog.data.Blocks)[+btn.dataset.b];
      if (!b) return;
      const text = this.tlList(b.Lines).map(l => (l.T || '') + '  ' + '  '.repeat(Math.min(8, l.D || 0)) + String(l.X || '')).join('\r\n') + (b.More ? '\r\n(' + b.More + ' more lines in the file)' : '') + '\r\n';
      if (!await this.toClipboard(text)) { this.notify('Copy failed; select the text instead.', 'warn'); return; }
      btn.classList.add('is-done');
      clearTimeout(btn._t);
      btn._t = setTimeout(() => btn.classList.remove('is-done'), 1800);
    },
    tlVlogHtml(b, open, at) {
      const esc = x => this.tlEsc(x), lines = this.tlList(b.Lines);
      const bad = lines.some(l => l.L === 'Error'), warn = lines.some(l => l.L === 'Warning');
      let rows = '';
      for (const l of lines) {
        const x = String(l.X || ''), cls = 'vl d' + Math.min(4, l.D || 0) + (l.L === 'Error' ? ' is-err' : l.L === 'Warning' ? ' is-warn' : '');
        const kv = /^>\s*([^=]+?)\s*=\s?(.*)$/.exec(x);
        let body;
        if (kv) body = '<span class="vl-k">' + esc(kv[1]) + '</span><span class="vl-v">' + (kv[2] ? esc(kv[2]) : '<i>empty</i>') + '</span>';
        else if (/^\|.*\|$/.test(x)) body = '<span class="vl-tab">' + esc(x) + '</span>';
        else if (/^(Begin|End) '/.test(x)) body = '<span class="vl-be">' + esc(x.replace(/^(Begin|End) '(.*)'$/, '$1 · $2')) + '</span>';
        else if (/^(Results|Summary):/.test(x)) body = '<b>' + esc(x) + '</b>';
        else body = esc(x);
        rows += '<div class="' + cls + (kv ? ' is-kv' : '') + '"><time>' + esc(l.T) + '</time><span class="vl-x">' + body + '</span></div>';
      }
      if (b.More) rows += '<div class="vl vl-more">' + b.More + ' more lines in the file</div>';
      const n = lines.length + (b.More || 0);
      return '<details class="tl-vlog' + (bad ? ' has-err' : warn ? ' has-warn' : '') + '"' + (open || bad ? ' open' : '') + '><summary>' +
        '<svg viewBox="0 0 16 16" width="11" height="11" aria-hidden="true"><path d="M6 4l4 4-4 4" fill="none" stroke="currentColor" stroke-width="1.8"/></svg>' +
        'Veeam log' + this.tlVlogTrace(lines) + '<em>' + n + (n === 1 ? ' line' : ' lines') + (bad ? ' · errors' : warn ? ' · warnings' : '') + '</em></summary>' +
        '<div class="vl-box"><button type="button" class="vl-copy" data-noicon data-b="' + at + '" aria-label="Copy this log">' +
        '<svg class="vl-c1" viewBox="0 0 16 16" width="13" height="13" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.5"><path d="M5.5 5.5h8v8h-8z"/><path d="M10.5 5.5V2.5h-8v8h3"/></svg>' +
        '<svg class="vl-c2" viewBox="0 0 16 16" width="13" height="13" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="2"><path d="M3 8.5l3.5 3.5L13 4.5"/></svg>' +
        '<span class="vl-c1">Copy</span><span class="vl-c2">Copied</span></button>' +
        '<div class="tl-vlog-body">' + rows + '</div></div></details>';
    },

    async sendDigest(id) {
      const ok = await this.ask({ title: 'Send the digest again?', body: 'This run’s e-mail goes to the digest recipients set in Settings > Notifications.', confirmText: 'Send' });
      if (!ok) return;
      await this.api('/api/digest/' + id + '/send', { method: 'POST', body: '{}' });
      this.notify('Digest sent.');
    },

    previewDigest() {
      const last = (this.summary && this.summary.runs && this.summary.runs[0]) || this.runs[0];
      if (!last) { this.notify('No run to preview yet.', 'crit'); return; }
      // A window of its own, sized like an e-mail client's reading pane and
      // centred on the console -- not another tab to find and close.
      const w = 820, h = Math.min(960, screen.availHeight - 80);
      const left = Math.round((window.screenX || 0) + (window.outerWidth - w) / 2);
      const top  = Math.round((window.screenY || 0) + Math.max(20, (window.outerHeight - h) / 2));
      const win = window.open('/api/digest/' + last.id, 'sbaDigestPreview',
        'popup=yes,width=' + w + ',height=' + h + ',left=' + left + ',top=' + top + ',resizable=yes,scrollbars=yes');
      if (win) win.focus(); else this.notify('The browser blocked the preview window. Allow pop-ups for this console.', 'warn');
    },

    async saveSmtp() {
      await this.api('/api/smtp', {
        method: 'PUT',
        body: JSON.stringify({
          host: this.smtp.Host, port: this.smtp.Port, useSsl: this.smtp.UseSsl,
          authRequired: this.smtp.AuthRequired, username: this.smtp.Username,
          from: this.smtp.From,
          to: Array.isArray(this.smtp.To) ? this.smtp.To.join(',') : this.smtp.To,
          cc: Array.isArray(this.smtp.Cc) ? this.smtp.Cc.join(',') : this.smtp.Cc
        })
      });
      await this.loadSmtp();
      this.notify('SMTP settings saved.');
    },

    async importSmtp() {
      this.busy = true;
      try {
        await this.api('/api/smtp/import-vbr', { method: 'POST', body: '{}' });
        await this.loadSmtp();
        this.notify('Imported from VBR.');
      } finally { this.busy = false; }
    },

    async testSmtp() {
      this.busy = true;
      try {
        await this.api('/api/smtp/test', { method: 'POST', body: '{}' });
        this.notify('Test message sent.');
      } finally { this.busy = false; }
    },


    // ---- the first-time schedule guide (17/11/2026) -----------------------
    swSeen() { try { return localStorage.getItem('sba.schedWizSeen') === '1'; } catch (_) { return false; } },
    swMarkSeen() { try { localStorage.setItem('sba.schedWizSeen', '1'); } catch (_) {} },
    maybeOpenSchedWizard() {
      if (this.sw.open || this.swSeen() || !this.canEdit) return;
      if (this.page !== 'settings' || this.setSec !== 'schedule') return;
      if (!this.schedule || this.schedule.task || this.wiz.open) return;
      this.$nextTick(() => { if (!this.sw.open && this.schedule && !this.schedule.task) this.openSchedWizard(); });
    },
    openSchedWizard() {
      const run = (this.config && this.config.run) || {};
      const rolling = this.settings['rotation.cycleMode'] === 'rollingDays';
      this.sw = { open: true, step: 1, busy: false, error: '',
                  time: this.runTimeDraft || '22:00', stop: Number(run.maxDurationMinutes) > 0 ? Number(run.maxDurationMinutes) : 240,
                  mode: rolling ? 'rollingDays' : 'calendarMonth', days: Number(this.settings['rotation.rollingDays']) > 0 ? Number(this.settings['rotation.rollingDays']) : 30,
                  quota: 1, quotaTouched: false, acct: 'system', user: '', pass: '' };
      this.sw.quota = this.swRecommended();
    },
    // The password lives only in the open dialog: closing drops it.
    swClose() { this.swMarkSeen(); this.sw = Object.assign({}, this.sw, { open: false, pass: '' }); },
    // Days in the period the choice makes: this calendar month, or N days.
    swPeriodDays() {
      if (this.sw.mode === 'rollingDays') return Math.max(1, Math.floor(Number(this.sw.days) || 1));
      const n = new Date(); return new Date(n.getFullYear(), n.getMonth() + 1, 0).getDate();
    },
    swUniverse() { return (this.rotation && this.rotation.Universe) || 0; },
    // Test frequencies in use (22/11/2026): the rotation then counts tests
    // (a More often machine is two a cycle), and so does the wizard.
    swMixed() { const t = this.rotation && this.rotation.Tests; return !!(t && t.Often); },
    swUnit() { return this.swMixed() ? 'test' : 'machine'; },
    // Runs still ahead in the period, counted the way the plan counts them:
    // today only while the run time is still to come, and not the days a
    // maintenance window takes. The schedule does not exist yet, so the run
    // time typed here stands in for the task's.
    swSameCycle() {
      return (this.settings['rotation.cycleMode'] === 'rollingDays') === (this.sw.mode === 'rollingDays') &&
        (this.sw.mode !== 'rollingDays' || Number(this.settings['rotation.rollingDays']) === this.swPeriodDays());
    },
    swRunsAhead() {
      const pad = n => String(n).padStart(2, '0');
      const ymd = d => d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate());
      const now = new Date(), today = new Date(now.getFullYear(), now.getMonth(), now.getDate());
      const m = /^\s*([01]?\d|2[0-3])[:.]?([0-5]\d)\s*$/.exec(this.sw.time || '');
      const passed = m ? (now.getHours() * 60 + now.getMinutes() >= (+m[1]) * 60 + (+m[2])) : false;
      const r = this.rotation || {};
      const sameCycle = this.swSameCycle();
      let end;
      if (sameCycle && r.CycleEnd) end = new Date(r.CycleEnd + 'T00:00:00');
      else if (this.sw.mode === 'rollingDays') end = new Date(today.getFullYear(), today.getMonth(), today.getDate() + this.swPeriodDays() - 1);
      else end = new Date(today.getFullYear(), today.getMonth() + 1, 0);
      const off = new Set((r.Nights || []).filter(n => n.Blocked).map(n => n.Date));
      let n = 0;
      for (let d = new Date(today); d <= end; d = new Date(d.getFullYear(), d.getMonth(), d.getDate() + 1)) {
        if (d.getTime() === today.getTime() && passed) continue;
        if (!off.has(ymd(d))) n++;
      }
      return n;
    },
    // What is left to verify: the whole estate, or what this cycle still owes.
    swPool() { const r = this.rotation || {}; return typeof r.PoolRemaining === 'number' ? r.PoolRemaining : this.swUniverse(); },
    swRecommended() {
      const runs = this.swRunsAhead();
      // No run left in the period: the advice is for the next one, whole estate.
      const own = runs > 0 ? Math.max(1, Math.ceil(this.swPool() / runs)) : Math.max(1, Math.ceil(this.swUniverse() / this.swPeriodDays()));
      // With More often machines the tightest deadline may be a part of the
      // cycle, which the server's advice knows: never suggest below it while
      // the period chosen is the one in force.
      const r = this.rotation || {};
      if (this.swMixed() && runs > 0 && this.swSameCycle() && r.RecommendedQuota) return Math.max(own, r.RecommendedQuota);
      return own;
    },
    // What one run can verify: the window over the minutes a machine takes,
    // for every lab that can be used, held to the labs' own limits.
    swRoom() {
      const per = Math.max(1, Number(this.settings['placement.minutesPerMachine']) || 20);
      const labs = this.placeLabs().filter(l => l.IsEnabled !== false).length;
      let room = Math.floor((Number(this.sw.stop) || 0) / per) * Math.max(1, labs);
      const cap = this.rotation && this.rotation.PlaceablePerRun;
      if (cap !== undefined && cap !== null) room = Math.min(room, cap);
      return Math.max(0, room);
    },
    swTimeOk() { return /^\s*([01]?\d|2[0-3])[:.]?([0-5]\d)\s*$/.test(this.sw.time || ''); },
    swStopOk() { const n = Number(this.sw.stop); return Number.isInteger(n) && n >= 10 && n <= 1440; },
    swEnd() {
      const m = /^\s*([01]?\d|2[0-3])[:.]?([0-5]\d)\s*$/.exec(this.sw.time || '');
      if (!m || !this.swStopOk()) return '';
      const e = ((+m[1]) * 60 + (+m[2]) + Number(this.sw.stop)) % 1440;
      return String(Math.floor(e / 60)).padStart(2, '0') + ':' + String(e % 60).padStart(2, '0');
    },
    swCanNext() {
      if (this.sw.step === 1) return this.swTimeOk() && this.swStopOk();
      if (this.sw.step === 2) return this.sw.mode !== 'rollingDays' || (Number(this.sw.days) >= 1 && Number(this.sw.days) <= 365);
      if (this.sw.step === 3) return Number(this.sw.quota) >= 1 && Number(this.sw.quota) <= 9999;
      if (this.sw.step === 4) return this.sw.acct !== 'account' || (!!String(this.sw.user || '').trim() && !!this.sw.pass);
      return true;
    },
    swNext() {
      if (!this.swCanNext()) return;
      // The time as the task will keep it, so the summary says 22:00, not 2200.
      if (this.sw.step === 1) {
        const m = /^\s*([01]?\d|2[0-3])[:.]?([0-5]\d)\s*$/.exec(this.sw.time || '');
        if (m) this.sw.time = m[1].padStart(2, '0') + ':' + m[2];
      }
      // The suggestion follows the choice made before it, until it is typed over.
      if (this.sw.step === 2 && !this.sw.quotaTouched) this.sw.quota = this.swRecommended();
      this.sw.step = Math.min(5, this.sw.step + 1);
    },
    swBack() { this.sw.step = Math.max(1, this.sw.step - 1); },
    // The run's window on a 24-hour line, in percent: two pieces when it
    // crosses midnight.
    swDayBar() {
      const m = /^\s*([01]?\d|2[0-3])[:.]?([0-5]\d)\s*$/.exec(this.sw.time || '');
      if (!m || !this.swStopOk()) return [];
      const a = (+m[1]) * 60 + (+m[2]), len = Math.min(1440, Number(this.sw.stop)), pc = x => Math.round(x / 14.4 * 10) / 10;
      if (a + len <= 1440) return [{ left: pc(a), width: Math.max(1, pc(len)) }];
      return [{ left: pc(a), width: pc(1440 - a) }, { left: 0, width: pc(a + len - 1440) }];
    },
    // How much of what is left the chosen quota reaches before the period ends.
    swReachPct() {
      const P = this.swPool(), runs = this.swRunsAhead(), q = Math.max(1, Number(this.sw.quota) || 1);
      if (!P) return 100;
      return Math.max(0, Math.min(100, Math.round(q * Math.max(0, runs) / P * 100)));
    },
    swQuotaLine() {
      const U = this.swUniverse(), P = this.swPool(), runs = this.swRunsAhead(), q = Math.max(1, Number(this.sw.quota) || 1), rec = this.swRecommended();
      if (!U) return 'No machines are known yet; the suggestion follows once the inventory is read.';
      const u = this.swUnit();
      if (runs <= 0) return this.plural(U, u) + ' over ' + this.plural(this.swPeriodDays(), 'day') + ' in the next period.';
      const need = Math.ceil(P / q);
      if (u === 'test') {
        return this.plural(P, 'test') + ' to do over ' + this.plural(runs, 'run') + ' left: ' +
          (q >= rec ? 'at ' + q + ' a run, every one is done in time.'
                    : 'at ' + q + ' a run, some would not be done in time.');
      }
      return this.plural(P, 'machine') + ' to verify over ' + this.plural(runs, 'run') + ' left: ' +
        (q >= rec ? 'at ' + q + ' a run, every machine is verified in ' + this.plural(need, 'run') + '.'
                  : 'at ' + q + ' a run, ' + this.plural(P - q * runs, 'machine') + ' would not be reached in time.');
    },
    // The account the task runs as, in the words of the summary.
    swAcctText() { return this.sw.acct === 'account' ? String(this.sw.user || '').trim() : 'SYSTEM'; },
    swCoverageText() {
      return this.sw.mode === 'rollingDays' ? 'every ' + this.plural(this.swPeriodDays(), 'day') : 'every calendar month';
    },
    async swCreate() {
      if (this.sw.busy) return;
      this.sw.busy = true; this.sw.error = '';
      try {
        const keys = { 'rotation.cycleMode': this.sw.mode };
        if (this.sw.mode === 'rollingDays') keys['rotation.rollingDays'] = this.swPeriodDays();
        const fresh = await this.api('/api/settings', { method: 'PUT', quiet: true, body: JSON.stringify(keys) });
        this.settingsSynced(Object.assign({}, keys, fresh ? { 'rotation.cycleMode': fresh['rotation.cycleMode'], 'rotation.rollingDays': fresh['rotation.rollingDays'] } : {}));
        if (!this.config.run) this.config.run = {};
        this.config.run.maxDurationMinutes = Number(this.sw.stop);
        await this.saveConfig();
        await this.api('/api/rotation/quota', { method: 'POST', quiet: true, body: JSON.stringify({ quota: Number(this.sw.quota) }) });
        this.runTimeDraft = this.sw.time;
        this.runAsDraft = this.sw.acct === 'account' ? String(this.sw.user || '').trim() : 'SYSTEM';
        this.runAsPassword = this.sw.acct === 'account' ? this.sw.pass : '';
        await this.saveSchedule();
        if (!(this.schedule && this.schedule.task)) throw new Error('The schedule was not created. Check the run time and the account.');
        this.swMarkSeen();
        this.sw = Object.assign({}, this.sw, { open: false, busy: false, pass: '' });
        await this.refreshPlanning();
      } catch (e) {
        this.runAsPassword = '';
        this.sw = Object.assign({}, this.sw, { busy: false, error: (e && e.message) || 'Could not create the schedule.' });
      }
    },

    async saveSchedule() {
      const m = /^\s*([01]?\d|2[0-3])[:.]?([0-5]\d)\s*$/.exec(this.runTimeDraft || '');
      if (!m) {
        this.notify('Enter the run time as HH:MM, 24-hour, such as 22:00.', 'warn');
        if (this.schedule && this.schedule.task && this.schedule.task.TimeOfDay) this.runTimeDraft = this.schedule.task.TimeOfDay;
        return;
      }
      this.runTimeDraft = m[1].padStart(2, '0') + ':' + m[2];
      if (this.schedule && this.schedule.task && this.schedule.task.TimeOfDay === this.runTimeDraft &&
          (this.schedule.task.RunAsUser || 'SYSTEM').toUpperCase() === ((this.runAsDraft || '').trim() || 'SYSTEM').toUpperCase() && !this.runAsPassword) return;
      this.busy = true;
      try {
        const body = { timeOfDay: this.runTimeDraft, runAsUser: this.runAsDraft };
        if (this.runAsPassword) body.password = this.runAsPassword;
        await this.api('/api/schedule', { method: 'POST', body: JSON.stringify(body) });
        this.runAsPassword = '';
        await this.loadSchedule();
        this.refreshPlanning();
        this.loadHealth();
        this.loadSetup(true);
        this.notify(this.schedule && this.schedule.task && this.schedule.task.State === 'Disabled'
          ? 'Schedule saved: ' + this.runTimeDraft + ', still paused.'
          : 'Schedule saved: runs every day at ' + this.runTimeDraft + '.');
      } finally { this.busy = false; }
    },

    async removeSchedule() {
      if (!await this.ask({ title: 'Remove the scheduled task?', danger: true, confirmText: 'Remove task',
            body: 'The run will stop firing on its own. This also discards the run time and the account it runs as. ' +
                  'To stop it temporarily and keep both, use Pause instead.' })) return;
      await this.api('/api/schedule', { method: 'DELETE', body: '{}' });
      await this.loadSchedule();
      this.refreshPlanning();
      this.loadHealth();
      this.loadSetup(true);
      this.notify('Task removed.');
    },

    // ---- the schedule, as one status line --------------------------------
    schedTone() {
      const t = this.schedule && this.schedule.task;
      if (!this.schedule) return 'idle';
      if (!t) return 'crit';
      if (this.schedule.today) return 'warn';
      return this.schedulePaused() ? 'warn' : 'ok';
    },
    // ---- the nightly run card (08/11/2026) --------------------------------
    // The run time as it is being typed, as minutes after midnight, or null.
    schedMin() {
      const m = /^\s*([01]?\d|2[0-3])[:.]?([0-5]\d)\s*$/.exec(this.runTimeDraft || '');
      return m ? (+m[1]) * 60 + (+m[2]) : null;
    },
    // When the stop time falls: start plus the run's time limit.
    schedEnd() {
      const s = this.schedMin(), d = Number(this.config && this.config.run && this.config.run.maxDurationMinutes);
      if (s === null || !(d > 0)) return '';
      const e = (s + d) % 1440;
      return String(Math.floor(e / 60)).padStart(2, '0') + ':' + String(e % 60).padStart(2, '0');
    },
    schedState() {
      if (!this.schedule) return 'Reading…';
      if (!this.schedule.task) return 'Not scheduled';
      if (this.schedulePaused()) return 'Paused';
      return 'Scheduled';
    },
    schedIso(d) { return d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0'); },
    schedWinOn(iso) { return (this.windows || []).find(w => w.start_date <= iso && iso <= w.end_date) || null; },
    // The next night a scheduled run will really start: maintenance windows
    // skip a night, which the task's own "next run time" does not know.
    schedNextAt() {
      const t = this.schedule && this.schedule.task, s = this.schedMin();
      if (!t || this.schedulePaused() || s === null) return null;
      const now = new Date();
      for (let i = 0; i < 400; i++) {
        const d = new Date(now.getFullYear(), now.getMonth(), now.getDate() + i, Math.floor(s / 60), s % 60);
        if (d <= now) continue;
        if (this.schedWinOn(this.schedIso(d))) continue;
        return d;
      }
      return null;
    },
    schedNextLine() {
      const t = this.schedule && this.schedule.task;
      if (!this.schedule) return '';
      if (!t) return 'Nothing is verified on its own until the schedule is created.';
      if (this.schedulePaused()) return 'Nothing starts on its own until you resume it.';
      const d = this.schedNextAt();
      if (!d) return '';
      const now = new Date(), days = Math.round((new Date(d.getFullYear(), d.getMonth(), d.getDate()) - new Date(now.getFullYear(), now.getMonth(), now.getDate())) / 86400000);
      const ms = d - now, m = Math.round(ms / 60000), h = Math.floor(m / 60);
      // The scheduled time is arbitrary, so only call it "night" when it is one.
      const eve = d.getHours() >= 18;
      const when = days === 0 ? (eve ? 'tonight' : 'today') : days === 1 ? (eve ? 'tomorrow night' : 'tomorrow') : 'on ' + this.fmtDay(d);
      const inTxt = ms < 36 * 3600000 ? ', in ' + (h ? h + ' h ' : '') + (m % 60) + ' min' : '';
      // Later than the first night it could have run: a window is in the way.
      const c0 = now.getHours() * 60 + now.getMinutes() < this.schedMin() ? 0 : 1, skipped = days > c0;
      return 'Next run ' + when + inTxt + (skipped ? ', after the maintenance window' : '');
    },
    schedSubLine() {
      const t = this.schedule && this.schedule.task;
      if (!t) return '';
      return [this.rotation ? this.plural(this.rotation.CurrentQuota, 'machine') + ' per run' : '', 'runs as ' + t.RunAsUser].filter(Boolean).join(' · ');
    },

    // Under Run now: the time it saves waiting for (07/11/2026). Nothing
    // when there is no schedule or it is paused.
    runNowWait() {
      const t = (this.schedule && this.schedule.task) || (this.summary && this.summary.task);
      if (!t || t.Enabled === false) return '';
      const at = t.NextRunTime ? this.fmtTime(t.NextRunTime) : (t.TimeOfDay || '');
      return at && at !== '-' ? at : '';
    },
    runNowTip() { const at = this.runNowWait(); return at ? 'Starts the next run now instead of at ' + at : 'Starts the next run now'; },
    schedulePaused() {
      const t = this.schedule && this.schedule.task;
      return !!(t && t.Enabled === false);
    },

    // Pause is the third thing you need to do to a schedule, next to creating
    // and changing it, and removing was the only way to stop it -- which threw
    // away the run time and the account, so coming back meant setting it up
    // again from memory. Disabled is a real Task Scheduler state; this is what
    // the Windows console does.
    async toggleSchedulePaused() {
      const t = this.schedule && this.schedule.task;
      if (!t) return;
      const resume = this.schedulePaused();
      if (!resume && !await this.ask({ title: 'Pause the schedule?', confirmText: 'Pause',
            body: 'The task keeps its run time and the account it runs as, but no run will fire until you resume it. ' +
                  'A run already in progress is not affected — use Stop on the dashboard for that.' })) return;
      this.busy = true;
      try {
        this.schedule = await this.api('/api/schedule', {
          method: 'PATCH', body: JSON.stringify({ enabled: resume })
        });
        this.refreshPlanning();
        this.loadHealth();
        this.loadSetup(true);
        this.notify(resume ? 'Schedule resumed.'
                           : 'Schedule paused. No run will fire until you resume it.');
      } finally { this.busy = false; }
    },

    async cleanup(dry) {
      if (!dry && !await this.ask({ title: 'Delete old log files now?', danger: true, confirmText: 'Clean up',
            body: 'Log and run-log files past the retention you set are deleted, and verification history older than two years.' })) return;
      this.cleanupResult = await this.api('/api/maintenance/cleanup', {
        method: 'POST', body: JSON.stringify({ dryRun: !!dry })
      });
      if (!dry) this.loadMaint();
    },

    saveBundleAgain() {
      const b = this.lastBundle; if (!b || !b.url) return;
      const a = document.createElement('a');
      a.href = b.url; a.download = b.name;
      document.body.appendChild(a); a.click(); a.remove();
    },
    async exportBundle() {
      this.bundling = true;
      try {
        const r = await fetch('/api/maintenance/export', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(this.bundleOpts)
        });
        if (!r.ok) {
          let msg = r.status + ' ' + r.statusText;
          try { const j = await r.json(); if (j && j.error) msg = j.error; } catch (_) {}
          throw new Error(msg);
        }
        const blob = await r.blob();
        // Filename comes from Content-Disposition so the download matches the
        // name the server logged for it.
        let name = 'sba-diag.zip';
        const cd = r.headers.get('content-disposition');
        if (cd) { const m = /filename="?([^"]+)"?/.exec(cd); if (m) name = m[1]; }
        // Kept for "Download again": a bundle takes a while to build and the
        // first save is easy to lose in a Downloads folder.
        if (this.lastBundle && this.lastBundle.url) URL.revokeObjectURL(this.lastBundle.url);
        const url = URL.createObjectURL(blob);
        this.lastBundle = { name, size: blob.size, at: new Date(), url };
        this.saveBundleAgain();
      } catch (e) {
        this.notify(e.message || String(e), 'crit');
      } finally { this.bundling = false; }
    },

    // ---- calendar ----------------------------------------------------
    shiftMonth(n) {
      const [y, m] = this.calMonth.split('-').map(Number);
      const d = new Date(y, m - 1 + n, 1);
      this.calMonth = d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0');
      this.loadCalendar();
    },

    calMonthLabel() {
      const [y, m] = this.calMonth.split('-').map(Number);
      return new Date(y, m - 1, 1).toLocaleString('en-GB', { month: 'long', year: 'numeric' });
    },

    calCells() {
      const [y, m] = this.calMonth.split('-').map(Number);
      const first = new Date(y, m - 1, 1);
      const days = new Date(y, m, 0).getDate();
      // Monday-first: JS getDay() is Sunday-first, so Sunday maps to 6.
      const lead = (first.getDay() + 6) % 7;
      // Local, not UTC: from midnight to 03:00 here toISOString() is still
      // yesterday, and the calendar marked the wrong day as today.
      const now = new Date();
      const today = now.getFullYear() + '-' + String(now.getMonth() + 1).padStart(2, '0') + '-' + String(now.getDate()).padStart(2, '0');
      const cells = [];
      for (let i = 0; i < lead; i++) cells.push({ key: 'e' + i, empty: true });
      for (let d = 1; d <= days; d++) {
        const iso = this.calMonth + '-' + String(d).padStart(2, '0');
        // Every run that day, not the first one found. A day with a manual
        // re-run on it used to show one of them and silently hide the rest,
        // which is worse than showing nothing: the cell looked authoritative.
        cells.push({
          key: iso, day: d, empty: false, today: iso === today, future: iso > today,
          runs: this.calRuns.filter(r => r.run_date === iso)
        });
      }
      // To the end of the last week, so its row is whole.
      for (let i = 0; cells.length % 7; i++) cells.push({ key: 'z' + i, empty: true });
      return cells;
    },

    // The day's whole verification record, summed across its runs. "3
    // machines verified today" is the answer somebody wants; "the first of
    // today's four runs verified 3" is not an answer at all.
    calDay(c) {
      const t = { runs: (c.runs || []).length, selected: 0, passed: 0, warned: 0, failed: 0, skipped: 0,
                  completed: 0, aborted: 0, scheduled: 0, manual: 0, ondemand: 0, first: '', last: '' };
      for (const r of (c.runs || [])) {
        t.selected += r.selected || 0;
        t.passed   += r.passed   || 0;
        t.warned   += r.warned   || 0;
        t.failed   += r.failed   || 0;
        t.skipped  += r.skipped  || 0;
        // How the DAY went, not just how its machines did: a run that was
        // stopped or hit its deadline verified fewer machines than it drew,
        // and that is the difference between "16 skipped" and "something
        // interrupted us".
        if (r.status === 'aborted') t.aborted++; else if (r.status === 'completed') t.completed++;
        if (r.trigger === 'schedule') t.scheduled++;
        else if (r.trigger === 'ondemand') t.ondemand++;
        else t.manual++;
        const st = r.started_utc || '';
        if (st) {
          if (!t.first || st < t.first) t.first = st;
          if (!t.last  || st > t.last)  t.last  = st;
        }
      }
      return t;
    },

    calPopDate(c) {
      if (!c || !c.key) return '';
      const d = new Date(c.key + 'T12:00:00');
      if (isNaN(d)) return c.key;
      return d.toLocaleDateString('en-GB', { weekday: 'long', day: 'numeric', month: 'long' });
    },

    // What the day verified, split by whether it counts toward the cycle in
    // progress: { now, before }. "Before" is a run of an earlier cycle, or of
    // the round before a Start over.
    calSplit(runs) {
      const o = { now: 0, before: 0 };
      for (const r of (runs || [])) {
        const n = (r.passed || 0) + (r.warned || 0) + (r.failed || 0);
        if (r.current === undefined || r.current === null || Number(r.current) === 1 || r.current === true) o.now += n; else o.before += n;
      }
      return o;
    },
    // The same, as the lines of a tooltip, for a day that has runs.
    calSplitTip(runs, when) {
      const sp = this.calSplit(runs), all = sp.now + sp.before, NL = String.fromCharCode(10);
      if (!all) return '';
      const head = all + ' verified ' + when;
      if (!sp.before) return head + NL + 'All ' + (all === 1 ? 'of it counts' : 'count') + ' toward this cycle';
      return head + NL + sp.now + ' in this cycle' + NL + sp.before + ' from before (an earlier cycle, or before a Start over)';
    },
    // Machines that were actually verified: passed, warned or failed. The
    // cell used to show every machine drawn, so a week of skipped nights read
    // "6" in every square.
    calVerified(t) { return (t.passed || 0) + (t.warned || 0) + (t.failed || 0); },
    // The worst outcome of the day decides its mark and its colour.
    calTone(t) {
      if (t.failed) return 'crit';
      if (t.warned) return 'warn';
      if (this.calVerified(t)) return 'ok';
      return 'idle';
    },
    // The marks used for a result, everywhere in the calendar.
    calSvg: {
      ok:   '<svg viewBox="0 0 12 12" width="11" height="11" aria-hidden="true"><path d="M2.2 6.3l2.4 2.4 5.2-5.4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="square"/></svg>',
      warn: '<svg viewBox="0 0 12 12" width="10" height="10" aria-hidden="true"><path d="M6 1.5l5 9H1z" fill="currentColor"/></svg>',
      crit: '<svg viewBox="0 0 12 12" width="9" height="9" aria-hidden="true"><rect x="1.5" y="1.5" width="9" height="9" fill="currentColor"/></svg>',
      idle: '<svg viewBox="0 0 12 12" width="9" height="9" aria-hidden="true"><circle cx="6" cy="6" r="3.6" fill="none" stroke="currentColor" stroke-width="1.6"/></svg>'
    },
    calMonthLine() {
      const m = this.calMonthSum();
      if (!m.days) return '<span class="t-faint">No run this month.</span>';
      const link = (go, tip, html) => '<button type="button" class="calx-link" data-go="' + go + '" data-tip="' + tip + '">' + html + '</button>';
      const parts = [link('all', 'Open the runs\nEvery run of this month, in the run list.',
        '<b>' + m.verified + '</b> ' + (m.verified === 1 ? 'machine' : 'machines') + ' tested on <b>' + m.days + '</b> ' + (m.days === 1 ? 'day' : 'days'))];
      if (m.rate !== null) parts.push(link('clean', 'Open the runs that passed\nThis month\'s runs where everything passed.', '<b>' + m.rate + '%</b> passed'));
      if (m.failed) parts.push(link('failed', 'Open the runs with failures\nThis month\'s runs where a machine failed.', '<b class="t-crit">' + m.failed + ' failed</b>'));
      return parts.join(' <span class="t-faint">·</span> ');
    },
    // A figure in the month line: the run list, filtered to the month (and
    // to the outcome the figure counts).
    calSumClick(ev) {
      const b = ev.target && ev.target.closest ? ev.target.closest('.calx-link') : null;
      if (!b) return;
      const [y, mo] = this.calMonth.split('-').map(Number);
      const last = new Date(y, mo, 0).getDate();
      const go = b.dataset.go;
      this.hist = Object.assign({}, this.hist, { q: '', trigger: '', status: '', outcome: go === 'all' ? '' : go,
        from: this.calMonth + '-01', to: this.calMonth + '-' + String(last).padStart(2, '0'), page: 1 });
      this.showHistoryView('runs');
    },
    calLegend() {
      return [{ k: 'ok', label: 'passed' }, { k: 'warn', label: 'passed with a warning' }, { k: 'crit', label: 'failed' },
              { k: 'idle', label: 'not reached', tip: 'Drawn, but the run stopped or ran out of time before it had a verdict' }];
    },
    // The monthly report for the month shown: it is e-mailed on the chosen day
    // of the next month (Invoke-SbaMonthlyReportIfDue, retried until that
    // month ends).
    calReport() {
      const m = this.calMonth, [y, mo] = m.split('-').map(Number), S = this.rpSend();
      const due = new Date(y, mo, S.day, S.h, S.mi), last = new Date(y, mo + 1, 0, 23, 59);
      const name = this.calMonthLabel();
      const dueText = this.fmtDay(due) + ' at ' + String(S.h).padStart(2, '0') + ':' + String(S.mi).padStart(2, '0');
      const to = (this.reportAuto.recipients || []).join(', ');
      if (!this.reportAuto.enabled) return { state: 'off', text: 'Monthly report e-mail is off', title: 'Turn it on on the Reports page.' };
      const sent = String(this.settings['report.lastSentMonth'] || '');
      const now = new Date();
      // A month still running cannot have had its report yet, whatever an
      // older version recorded after a report sent by hand.
      if (sent && sent >= m && now >= due) return { state: 'sent', text: 'Report for ' + name + ' sent', title: 'E-mailed to ' + to };
      if (now < due) return { state: 'due', text: 'The ' + name + ' report goes out by e-mail on ' + dueText, title: 'To ' + to };
      if (now <= last) return { state: 'due', text: 'Report for ' + name + ' is being sent', title: 'Tried every few minutes until the month ends; needs the SMTP server.' };
      return { state: 'miss', text: 'Report for ' + name + ' was not e-mailed automatically', title: 'It can still be sent or saved from the Reports page.' };
    },
    calRepTitle(c) {
      const [y, mo] = c.key.split('-').map(Number);
      const prev = new Date(y, mo - 2, 1).toLocaleString('en-GB', { month: 'long', year: 'numeric' });
      return 'The monthly report for ' + prev + ' is e-mailed on this day';
    },
    calIsThisMonth() {
      const n = new Date();
      return this.calMonth === n.getFullYear() + '-' + String(n.getMonth() + 1).padStart(2, '0');
    },
    calThisMonth() {
      const n = new Date();
      this.calMonth = n.getFullYear() + '-' + String(n.getMonth() + 1).padStart(2, '0');
      this.loadCalendar();
    },
    // The month in a few numbers, from the same runs the cells are drawn from.
    calMonthSum() {
      const t = { passed: 0, warned: 0, failed: 0, skipped: 0 }, days = new Set();
      for (const r of this.calRuns || []) {
        if (!String(r.run_date || '').startsWith(this.calMonth)) continue;
        days.add(r.run_date);
        t.passed += r.passed || 0; t.warned += r.warned || 0; t.failed += r.failed || 0; t.skipped += r.skipped || 0;
      }
      const [y, m] = this.calMonth.split('-').map(Number);
      t.verified = t.passed + t.warned + t.failed;
      t.rate = t.verified ? Math.round((t.passed + t.warned) * 100 / t.verified) : null;
      t.days = days.size;
      return t;
    },
    // ---- the day chosen (24/11/2026) ---------------------------------------
    calSel: '',
    calKind(r) { return r === 'Success' || r === 'BootOnly' ? 'ok' : r === 'Warning' ? 'warn' : r === 'Failed' ? 'crit' : 'idle'; },
    calWord(r) { return ({ Success: 'passed', BootOnly: 'booted only', Warning: 'passed with a warning', Failed: 'failed', NotRunning: 'not finished', '': 'not finished' })[r] || 'not reached'; },
    calVms(runs) { return (runs || []).reduce((a, r) => a.concat(this.tlList(r.vms)), []); },
    calOrder(l) { const o = { ok: 0, warn: 1, crit: 2, idle: 3 }; return l.slice().sort((a, b) => o[this.calKind(a.r)] - o[this.calKind(b.r)]); },
    // A day's machines as squares; smaller the more there are, and beyond what
    // a cell can hold, one bar in their proportions.
    calSqHtml(c) {
      const l = this.calOrder(this.calVms(c.runs)), n = l.length;
      if (!n) { const t = this.calAhead(c); return t ? '<span class="calz-a' + (t.off ? ' off' : '') + '">' + this.tlEsc(t.text) + '</span>' : ''; }
      if (n > 120) {
        const k = { ok: 0, warn: 0, crit: 0, idle: 0 };
        for (const v of l) k[this.calKind(v.r)]++;
        return '<span class="calz-many"><b>' + (n - k.idle) + '</b><span class="calz-bar">' + Object.keys(k).filter(x => k[x]).map(x => '<i class="r-' + x + '" style="flex:' + k[x] + '"></i>').join('') + '</span></span>';
      }
      return '<span class="calz-q ' + (n > 60 ? 's3' : n > 24 ? 's2' : '') + '">' + l.map(v => '<i class="r-' + this.calKind(v.r) + '" title="' + this.tlEsc(v.n + ': ' + this.calWord(v.r)) + '"></i>').join('') + '</span>';
    },
    // A day to come: the scheduled run's time, or the maintenance window over it.
    calAhead(c) {
      const t = this.summary && this.summary.task;
      if (!t || !t.Enabled || !t.NextRunTime || !c || c.empty) return null;
      const nx = new Date(t.NextRunTime); if (isNaN(nx) || c.key < this.isoDate(nx)) return null;
      const w = (this.windows || []).find(x => x.start_date <= c.key && c.key <= x.end_date);
      return w ? { off: true, text: 'Maintenance', why: w.reason || '' } : { text: this.fmtTime(nx) };
    },
    calSelCell() {
      const key = this.calSel || '';
      const now = this.isoDate(new Date());
      return { key, day: +key.slice(8), empty: !key, today: key === now, future: key > now, runs: (this.calRuns || []).filter(r => r.run_date === key) };
    },
    // Today when it is in the month shown, else the month's last day with a run.
    calPickDefault() {
      const now = this.isoDate(new Date());
      if (this.calSel && this.calSel.startsWith(this.calMonth)) return;
      const days = (this.calRuns || []).map(r => r.run_date).filter(d => d.startsWith(this.calMonth)).sort();
      this.calSel = now.startsWith(this.calMonth) ? now : (days.length ? days[days.length - 1] : this.calMonth + '-01');
    },
    // Arrow keys: a day or a week on, within the month.
    calMove(n) {
      const d = this.toDate(this.calSel); if (isNaN(d)) return;
      d.setDate(d.getDate() + n);
      const k = this.isoDate(d); if (!k.startsWith(this.calMonth)) return;
      this.calSel = k;
      this.$nextTick(() => { const e = document.getElementById('cal-' + k); if (e) e.focus(); });
    },
    calOpenFirst(c) { this.calSel = c.key; if (c.runs.length === 1) this.openRun(c.runs[0].id); },
    calSelLine() {
      const c = this.calSelCell(); if (!c.runs.length) return '';
      const k = { ok: 0, warn: 0, crit: 0, idle: 0 };
      for (const v of this.calVms(c.runs)) k[this.calKind(v.r)]++;
      const p = [];
      if (k.ok) p.push(k.ok + ' passed');
      if (k.warn) p.push(k.warn + (k.warn === 1 ? ' warning' : ' warnings'));
      if (k.crit) p.push(k.crit + ' failed');
      if (k.idle) p.push(k.idle + ' not reached');
      return this.plural(c.runs.length, 'run') + (p.length ? ': ' + p.join(', ') : '');
    },
    calRunLine(r) {
      const st = r.status === 'running' ? 'running' : r.ended_utc ? this.runDuration(r) : '';
      return [this.triggerLabel(r.trigger), st, r.status === 'aborted' ? 'stopped' : ''].filter(Boolean).join(', ');
    },
    // A run's machines, what went wrong first; a long run's are cut short.
    calVmsHtml(r) {
      const o = { crit: 0, warn: 1, idle: 2, ok: 3 }, l = this.tlList(r.vms).slice().sort((a, b) => o[this.calKind(a.r)] - o[this.calKind(b.r)]), max = 24;
      if (!l.length) return '<span class="calz-v r-idle">No machine</span>';
      return l.slice(0, max).map(v => '<span class="calz-v r-' + this.calKind(v.r) + '" title="' + this.tlEsc(this.calWord(v.r)) + '">' + this.tlEsc(v.n) + '</span>').join('') +
        (l.length > max ? '<span class="calz-more">+' + (l.length - max) + ' more</span>' : '');
    },
    calNoneText(c) {
      const a = this.calAhead(c);
      if (a) return a.off ? 'Maintenance window' + (a.why ? ' (' + a.why + ')' : '') + ': no scheduled run on this day.' : 'A scheduled run starts at ' + a.text + '.';
      return c.future ? 'No run is scheduled.' : 'No run on this day.';
    },

    // A day's runs in the run list. One run that day opens straight into its
    // detail; several, and the run
    // list filtered to that date is the honest answer -- which is also what
    // makes the two tabs one feature instead of two parallel screens.
    openCalDay(c) {
      const runs = c.runs || [];
      if (!runs.length) return;
      if (runs.length === 1) { this.openRun(runs[0].id); return; }
      this.hist.from = c.key;
      this.hist.to   = c.key;
      this.histPeriod = 'custom';
      this.showHistoryView('runs');
    },

    // The native tooltip is left in place as well: it is what a keyboard user
    // and a screen reader get, and it survives a browser that will not paint
    // the hover card.
    calDayTitle(c) {
      const t = this.calDay(c);
      if (!t.runs) return '';
      const bits = [this.fmtDay(c.key), this.plural(t.runs, 'run'), this.plural(t.selected, 'machine')];
      if (t.passed)  bits.push(t.passed + ' passed');
      if (t.warned)  bits.push(t.warned + ' warning');
      if (t.failed)  bits.push(t.failed + ' failed');
      if (t.skipped) bits.push(t.skipped + ' not verified');
      if (t.aborted) bits.push(this.plural(t.aborted, 'run') + ' did not finish');
      return bits.join(' · ');
    }
  };
}

// A date field that reads and writes DD/MM/YYYY whatever the browser's
// language. <input type="date"> takes its format from Windows, so on an
// English (US) server it showed mm/dd/yyyy beside dates printed 28/09/2026
// everywhere else. The model stays ISO (yyyy-MM-dd) -- the API is unchanged.
//
//   <div x-data="ddDate({ min: () => winForm.start })" x-modelable="value" x-model="winForm.end" @dd-change="…">
//
// Typing is forgiving (1/3/27 -> 01/03/2027 on leaving the field); a date
// that does not exist (31/02) is refused, shown red, and not stored.
window.ddDate = function (opts) {
  opts = opts || {};
  const pad = n => String(n).padStart(2, '0');
  const iso = (y, m, d) => y + '-' + pad(m) + '-' + pad(d);
  const fromIso = s => { const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(s || ''); return m ? { y: +m[1], m: +m[2], d: +m[3] } : null; };
  const valid = (y, m, d) => { const t = new Date(y, m - 1, d); return t.getFullYear() === y && t.getMonth() === m - 1 && t.getDate() === d; };
  return {
    value: '',
    text: '',
    bad: false,
    open: false,
    viewY: 0, viewM: 0,
    init() {
      this.$watch('value', v => { if (!this.focused) this.text = this.show(v); });
      this.text = this.show(this.value);
    },
    focused: false,
    show(v) { const p = fromIso(v); return p ? pad(p.d) + '/' + pad(p.m) + '/' + p.y : ''; },
    minIso() { try { return typeof opts.min === 'function' ? (opts.min() || '') : (opts.min || ''); } catch (_) { return ''; } },
    // While typing: digits only, slashes put in for the operator.
    typed(e) {
      // Rebuilt character by character: a part that is full (day 2, month
      // 2, year 4 digits) rolls on to the next with the slash put in, and a
      // slash the operator types ends the part early -- so "31022026",
      // "31/02/2026" and "1/3/27" all read as meant.
      const raw = e.target.value.replace(/[^\d/]/g, '');
      const max = [2, 2, 4];
      let out = '', seg = 0, len = 0;
      for (const ch of raw) {
        if (ch === '/') { if (seg < 2 && len > 0) { out += '/'; seg++; len = 0; } continue; }
        if (len === max[seg]) { if (seg < 2) { out += '/'; seg++; len = 0; } else continue; }
        out += ch; len++;
      }
      this.text = out;
      e.target.value = out;
      this.bad = false;
    },
    // Leaving the field (or Enter): parse, complete, check, store.
    commit() {
      this.focused = false;
      const s = this.text.trim();
      if (!s) { this.set(''); return; }
      const m = /^(\d{1,2})\/(\d{1,2})\/(\d{2}|\d{4})$/.exec(s);
      if (!m) { this.bad = true; return; }
      let y = +m[3]; if (y < 100) y += 2000;
      const mo = +m[2], d = +m[1];
      if (!valid(y, mo, d)) { this.bad = true; return; }
      const v = iso(y, mo, d);
      const min = this.minIso();
      if (min && v < min) { this.bad = true; return; }
      this.set(v);
    },
    set(v) {
      this.bad = false;
      const changed = v !== this.value;
      this.value = v;
      this.text = this.show(v);
      if (changed) this.$dispatch('dd-change', v);
    },
    // The calendar.
    toggle() {
      if (this.open) { this.open = false; return; }
      const p = fromIso(this.value) || fromIso(this.minIso()) || (() => { const t = new Date(); return { y: t.getFullYear(), m: t.getMonth() + 1 }; })();
      this.viewY = p.y; this.viewM = p.m;
      this.open = true;
    },
    step(n) { let m = this.viewM + n, y = this.viewY; if (m < 1) { m = 12; y--; } if (m > 12) { m = 1; y++; } this.viewM = m; this.viewY = y; },
    title() { return new Date(this.viewY, this.viewM - 1, 1).toLocaleString('en-GB', { month: 'long', year: 'numeric' }); },
    // Weeks start on Monday; leading blanks for the days before the 1st.
    cells() {
      const first = new Date(this.viewY, this.viewM - 1, 1);
      const lead = (first.getDay() + 6) % 7;
      const days = new Date(this.viewY, this.viewM, 0).getDate();
      const t = new Date(), today = iso(t.getFullYear(), t.getMonth() + 1, t.getDate());
      const min = this.minIso();
      const out = [];
      for (let i = 0; i < lead; i++) out.push({ k: 'b' + i, blank: true });
      for (let d = 1; d <= days; d++) {
        const v = iso(this.viewY, this.viewM, d);
        out.push({ k: v, d, v, today: v === today, on: v === this.value, off: !!(min && v < min) });
      }
      return out;
    },
    pick(c) { if (c.blank || c.off) return; this.set(c.v); this.open = false; },
    pickToday() { const t = new Date(); const v = iso(t.getFullYear(), t.getMonth() + 1, t.getDate()); const min = this.minIso(); if (min && v < min) return; this.set(v); this.open = false; },
    clear() { this.set(''); this.open = false; }
  };
};

// x-opts (19/11/2026): a select's options as an HTML string, like x-html, but
// written only when the string changes and never while the select has focus.
// x-html rewrote the options on every redraw of anything it read, and the
// console redraws every few seconds; replacing the options under an open list
// is the other way Windows Chrome leaves its pop-up behind as an empty white
// box in the top-left corner (see "No native tooltips" below). A change that
// arrives while the list is in use is written when the select loses focus.
document.addEventListener('alpine:init', () => {
  window.Alpine.directive('opts', (el, { expression }, { effect, evaluateLater, cleanup }) => {
    const get = evaluateLater(expression);
    let want = null, have = null;
    const put = () => {
      if (want === null || want === have || document.activeElement === el) return;
      have = want;
      el.innerHTML = want;
    };
    effect(() => get(v => { want = v == null ? '' : String(v); put(); }));
    el.addEventListener('blur', put);
    cleanup(() => el.removeEventListener('blur', put));
  });
});

// Help tips (31/10/2026): one tooltip for every info icon in the console. An
// .info-tip holds its text in a hidden .tip-body; one box, fixed to the page
// so no card's overflow or filter cuts it, shows a copy below the icon, or
// above it when there is no room. Hover (after a short pause) or keyboard
// focus opens it; leaving, Escape, a scroll or a resize close it. A click on
// the icon does nothing, so one inside a checkbox label does not tick it.
// Any other element can carry a short tip as data-tip (31/10/2026): plain
// text, its first line the title -- the dashboard's squares and bars, which
// are too many to give each a hidden body.
(() => {
  let box = null, cur = null, timer = 0;
  // An element the page can still see (20/11/2026). The console redraws all
  // the time, and a tip shown for an element that was redrawn away in the
  // 120 ms before it opened measured an empty rectangle at 0,0: the box opened
  // in the top-left corner of the page and stayed there, since no mouseout
  // ever comes from an element that is gone. Reproduced, and the reason the
  // "box in the top-left corner" outlived the 18/11 and 19/11 fixes.
  const seen = (el) => {
    if (!el || !el.isConnected) return false;
    const r = el.getBoundingClientRect();
    return r.width > 0 || r.height > 0;
  };
  const show = (el) => {
    if (!seen(el)) { if (cur === el) hide(); return; }
    const src = el.classList.contains('info-tip') ? el.querySelector('.tip-body') : null;
    const text = src ? '' : (el.getAttribute('data-tip') || '');
    if (!src && !text) return;
    if (!box) {
      box = document.createElement('div');
      box.id = 'sba-tip'; box.className = 'tip'; box.setAttribute('role', 'tooltip');
      document.body.appendChild(box);
    }
    cur = el;
    if (src) box.innerHTML = src.innerHTML;
    else {
      const esc = s => s.replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
      const lines = text.split('\n');
      box.innerHTML = (lines.length > 1 ? '<span class="tip-h">' + esc(lines[0]) + '</span>' : '') +
        lines.slice(lines.length > 1 ? 1 : 0).map(l => '<span class="tip-l">' + esc(l) + '</span>').join('');
    }
    const r = el.getBoundingClientRect(), gap = 12, w = box.offsetWidth, h = box.offsetHeight;
    const vw = document.documentElement.clientWidth, vh = window.innerHeight;
    const mid = r.left + r.width / 2;
    const left = Math.max(gap, Math.min(mid - w / 2, vw - w - gap));
    const below = r.bottom + 9 + h <= vh - gap || r.top - 9 - h < gap;
    box.classList.toggle('is-above', !below);
    box.style.left = left + 'px';
    box.style.top = (below ? r.bottom + 9 : r.top - 9 - h) + 'px';
    box.style.setProperty('--tip-x', Math.max(10, Math.min(mid - left, w - 10)) + 'px');
    box.classList.add('is-on');
    el.setAttribute('aria-describedby', 'sba-tip');
  };
  function hide() {
    clearTimeout(timer);
    if (!cur) return;
    cur.removeAttribute('aria-describedby');
    cur = null;
    box.classList.remove('is-on');
  }
  // And one that is up closes the moment its element is redrawn away or
  // hidden: on every change to the page, and every half second as a backstop.
  const stale = () => { if (cur && !seen(cur)) hide(); };
  new MutationObserver(stale).observe(document.documentElement, { subtree: true, childList: true });
  setInterval(stale, 500);
  const tipOf = (n) => (n && n.closest) ? n.closest('.info-tip, [data-tip]') : null;
  document.addEventListener('mouseover', (e) => {
    const el = tipOf(e.target);
    if (!el || el === cur) return;
    clearTimeout(timer);
    timer = setTimeout(() => show(el), cur ? 0 : 120);
  });
  document.addEventListener('mouseout', (e) => {
    const el = tipOf(e.target);
    if (!el || el.contains(e.relatedTarget)) return;
    clearTimeout(timer);
    if (el === cur && document.activeElement !== el) hide();
  });
  document.addEventListener('focusin', (e) => { const el = tipOf(e.target); if (el) { clearTimeout(timer); show(el); } });
  document.addEventListener('focusout', (e) => { if (tipOf(e.target) === cur) hide(); });
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape') hide(); });
  document.addEventListener('click', (e) => {
    const el = tipOf(e.target);
    if (el && el.classList.contains('info-tip')) e.preventDefault();
    else if (el) hide();
  });
  window.addEventListener('scroll', hide, true);
  window.addEventListener('resize', hide);

  // No native tooltips (18/11/2026). A title attribute makes the browser draw its
  // own tooltip window, and when the element is redrawn while it is up -- this
  // console redraws all the time -- Windows Chrome can leave it behind as an empty
  // white box in the top-left corner of the page, which no inspector can select
  // because it is not part of the page. Every title is taken over by the tip above:
  // the text moves to data-tip, and an icon-only control keeps its name as aria-label.
  const adopt = (el) => {
    if (!el || el.nodeType !== 1 || !el.hasAttribute('title') || el.tagName === 'IFRAME') return;
    const t = el.getAttribute('title');
    el.removeAttribute('title');
    if (!t) return;
    // A bound :title sets the attribute again on every change; the tip follows
    // it. A data-tip written in the markup itself is left alone.
    if (!el.hasAttribute('data-tip') || el.hasAttribute('data-tip-from-title')) {
      el.setAttribute('data-tip', t); el.setAttribute('data-tip-from-title', '');
    }
    if (!el.hasAttribute('aria-label') && !(el.textContent || '').trim()) el.setAttribute('aria-label', t.split('\n')[0]);
  };
  // Writing assistants (Grammarly and the like) draw their own buttons and pop-ups
  // over text fields; this console has nothing to proofread, so they are asked to
  // keep out of its fields.
  //
  // Nor does the browser get to offer what was typed before (20/11/2026). Its
  // suggestion list is a window of its own, like a native tooltip, and Windows
  // Chrome leaves it behind as a white box in the top-left corner when the page
  // redraws under it -- which a live run does every second (picking a running
  // run's machines from the search box, then Verify). A field that says what it
  // wants (the sign-in form's username and password) is left as it is.
  //
  // Nor its own validation tips (23/11/2026). A field the browser finds wrong
  // -- a number under its min or over its max, a step it does not fit, an empty
  // required field -- gets a native hover tip ("Value must be greater than or
  // equal to 1"), and Chrome now also shows it when the field is reached with
  // the keyboard, anchored to the field. Once the field is hidden or redrawn,
  // that window is anchored to nothing and stays in the top-left corner of the
  // page: the 22 px white box with a thin border seen there. Chrome gives no
  // such tip to a field whose form says novalidate, so every field without a
  // form of its own is given one empty novalidate form (it is never sent:
  // with so many fields Enter cannot submit it, and a submit is refused).
  let nv = null;
  const noValidate = (el) => {
    if (el.form || el.closest('form') || el.hasAttribute('form')) return;
    if (!nv) {
      nv = document.createElement('form');
      nv.id = 'sba-nv'; nv.noValidate = true; nv.hidden = true;
      nv.setAttribute('aria-hidden', 'true');
      nv.addEventListener('submit', (e) => e.preventDefault());
      document.body.appendChild(nv);
    }
    el.setAttribute('form', 'sba-nv');
  };
  const quiet = (el) => {
    noValidate(el);
    if (el.hasAttribute('data-gramm')) return;
    el.setAttribute('data-gramm', 'false'); el.setAttribute('data-gramm_editor', 'false'); el.setAttribute('data-enable-grammarly', 'false');
    if (!el.hasAttribute('spellcheck')) el.setAttribute('spellcheck', 'false');
    if (!el.hasAttribute('autocomplete') && !el.hasAttribute(':autocomplete') && !el.hasAttribute('x-bind:autocomplete'))
      el.setAttribute('autocomplete', el.type === 'password' ? 'new-password' : 'off');
  };
  const adoptTree = (root) => {
    if (!root || root.nodeType !== 1) return;
    adopt(root);
    for (const el of root.querySelectorAll('[title]')) adopt(el);
    if (root.matches && root.matches('input, textarea')) quiet(root);
    for (const el of root.querySelectorAll('input:not([type=checkbox]):not([type=radio]), textarea')) quiet(el);
  };
  document.body.setAttribute('data-gramm', 'false'); document.body.setAttribute('data-gramm_editor', 'false'); document.body.setAttribute('data-enable-grammarly', 'false');
  adoptTree(document.body);
  new MutationObserver((list) => {
    for (const m of list) {
      if (m.type === 'attributes') adopt(m.target);
      else for (const n of m.addedNodes) adoptTree(n);
    }
  }).observe(document.body, { subtree: true, childList: true, attributes: true, attributeFilter: ['title'] });
})();

// The corner docks can be moved (31/10/2026): drag a dock by its head and
// the whole stack follows; a click without movement still folds and opens
// it. Where it was left is kept for this browser, and it is held inside
// the window when the window shrinks. Double-click the grip to send it back
// to the corner.
(() => {
  const KEY = 'sba.dockPos';
  const stack = () => document.querySelector('.dockstack');
  const clamp = (el, r, b) => {
    const w = el.offsetWidth || 0, h = el.offsetHeight || 0;
    const vw = document.documentElement.clientWidth, vh = window.innerHeight;
    return [Math.max(8, Math.min(r, vw - w - 8)), Math.max(8, Math.min(b, vh - h - 8))];
  };
  const place = (el, r, b, save) => {
    [r, b] = clamp(el, r, b);
    el.style.right = r + 'px'; el.style.bottom = b + 'px';
    if (save) { try { localStorage.setItem(KEY, JSON.stringify({ r: r, b: b })); } catch (_) {} }
  };
  const saved = () => { try { const p = JSON.parse(localStorage.getItem(KEY) || 'null'); return p && isFinite(p.r) && isFinite(p.b) ? p : null; } catch (_) { return null; } };
  let drag = null, eat = false;
  document.addEventListener('pointerdown', (e) => {
    const head = e.target.closest && e.target.closest('.dockstack .rundock-head');
    if (!head || e.button !== 0 || e.target.closest('button, a, input, .rundock-actions')) return;
    const el = stack(); if (!el) return;
    const cs = getComputedStyle(el);
    drag = { el: el, x: e.clientX, y: e.clientY, r: parseFloat(cs.right) || 0, b: parseFloat(cs.bottom) || 0, moved: false, id: e.pointerId, head: head };
  });
  document.addEventListener('pointermove', (e) => {
    if (!drag || e.pointerId !== drag.id) return;
    const dx = e.clientX - drag.x, dy = e.clientY - drag.y;
    if (!drag.moved && Math.abs(dx) + Math.abs(dy) < 5) return;
    if (!drag.moved) { drag.moved = true; drag.el.classList.add('is-dragging'); try { drag.head.setPointerCapture(drag.id); } catch (_) {} }
    place(drag.el, drag.r - dx, drag.b - dy, false);
    e.preventDefault();
  });
  const end = (e) => {
    if (!drag || (e.pointerId !== undefined && e.pointerId !== drag.id)) return;
    if (drag.moved) {
      eat = true; setTimeout(() => { eat = false; }, 0);
      drag.el.classList.remove('is-dragging');
      const cs = getComputedStyle(drag.el);
      place(drag.el, parseFloat(cs.right) || 0, parseFloat(cs.bottom) || 0, true);
    }
    drag = null;
  };
  document.addEventListener('pointerup', end);
  document.addEventListener('pointercancel', end);
  // The click that ends a drag is not a click on the head.
  document.addEventListener('click', (e) => { if (eat && e.target.closest && e.target.closest('.dockstack')) { e.stopPropagation(); e.preventDefault(); eat = false; } }, true);
  document.addEventListener('dblclick', (e) => {
    if (!(e.target.closest && e.target.closest('.dockstack .dock-grip'))) return;
    const el = stack(); if (!el) return;
    el.style.right = ''; el.style.bottom = '';
    try { localStorage.removeItem(KEY); } catch (_) {}
  });
  const restore = () => { const el = stack(), p = saved(); if (el && p) place(el, p.r, p.b, false); };
  window.addEventListener('resize', restore);
  // The stack changes size as a dock opens, folds or grows wide: keep it in
  // the window then too.
  const watch = () => {
    const el = stack();
    if (!el) { setTimeout(watch, 500); return; }
    restore();
    new ResizeObserver(restore).observe(el);
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', watch); else watch();
})();

// A dialog with a [data-drag-handle] can be moved by it (31/10/2026): the
// inventory refresh window, dragged by its head. It stays inside the window
// and keeps its place while open; a click without moving is a click.
(() => {
  let d = null;
  document.addEventListener('pointerdown', (e) => {
    const hd = e.target.closest && e.target.closest('[data-drag-handle]');
    if (!hd || e.button !== 0 || e.target.closest('button, a, input, select, textarea')) return;
    const m = hd.closest('.modal'); if (!m) return;
    d = { m: m, x: e.clientX, y: e.clientY, ox: parseFloat(m.dataset.dx || '0'), oy: parseFloat(m.dataset.dy || '0'), id: e.pointerId, moved: false, hd: hd };
  });
  document.addEventListener('pointermove', (e) => {
    if (!d || e.pointerId !== d.id) return;
    const dx = e.clientX - d.x, dy = e.clientY - d.y;
    if (!d.moved && Math.abs(dx) + Math.abs(dy) < 4) return;
    if (!d.moved) { d.moved = true; d.m.classList.add('is-dragging'); try { d.hd.setPointerCapture(d.id); } catch (_) {} }
    // Held inside the window by what is left of the dialog's box.
    const r = d.m.getBoundingClientRect();
    const baseL = r.left - d.ox, baseT = r.top - d.oy;
    const vw = document.documentElement.clientWidth, vh = window.innerHeight;
    const nx = Math.max(8 - baseL, Math.min(d.ox + dx, vw - 8 - baseL - r.width));
    const ny = Math.max(8 - baseT, Math.min(d.oy + dy, vh - 8 - baseT - r.height));
    d.m.style.translate = nx + 'px ' + ny + 'px';
    d.m.dataset.liveDx = nx; d.m.dataset.liveDy = ny;
    e.preventDefault();
  });
  const end = (e) => {
    if (!d || (e.pointerId !== undefined && e.pointerId !== d.id)) return;
    if (d.moved) { d.m.dataset.dx = d.m.dataset.liveDx || d.ox; d.m.dataset.dy = d.m.dataset.liveDy || d.oy; d.m.classList.remove('is-dragging'); }
    d = null;
  };
  document.addEventListener('pointerup', end);
  document.addEventListener('pointercancel', end);
})();

// Every button says what it does with a small icon as well as its words
// (31/10/2026). Picked from the label, so the hundred-odd buttons need no
// markup of their own, and re-picked when a label changes ("Save" to
// "Saving..."). A button that brings its own icon keeps it; the ones that
// only step back (Cancel, Back, the pager's arrows) stay plain.
(() => {
  const P = {
    refresh: '<path d="M13.2 8a5.2 5.2 0 0 1-9 3.6M2.8 8a5.2 5.2 0 0 1 9-3.6"/><path d="M12 1.9v2.6H9.4M4 14.1v-2.6h2.6"/>',
    check: '<path d="M3 8.4l3.2 3.2L13 4.8"/>',
    plus: '<path d="M8 3v10M3 8h10"/>',
    trash: '<path d="M2.8 4.4h10.4M6.2 4.4V2.8h3.6v1.6M4.2 4.4l.6 8.8h6.4l.6-8.8"/><path d="M6.6 7v3.8M9.4 7v3.8"/>',
    clear: '<path d="M4.2 4.2l7.6 7.6M11.8 4.2l-7.6 7.6"/>',
    edit: '<path d="M10.4 2.8l2.8 2.8-7.4 7.4H3v-2.8z"/><path d="M8.8 4.4l2.8 2.8"/>',
    download: '<path d="M8 2.5v7.6M4.9 7.3L8 10.4l3.1-3.1"/><path d="M2.8 13.2h10.4"/>',
    import: '<path d="M8 2.5v7.6M4.9 7.3L8 10.4l3.1-3.1"/><path d="M2.8 9.6v3.6h10.4V9.6"/>',
    mail: '<path d="M2.2 3.8h11.6v8.4H2.2z"/><path d="M2.6 4.3L8 8.4l5.4-4.1"/>',
    test: '<path d="M8.9 1.8L3.6 9h4l-.9 5.2L12.4 7h-4z"/>',
    eye: '<path d="M1.6 8s2.4-4.4 6.4-4.4S14.4 8 14.4 8 12 12.4 8 12.4 1.6 8 1.6 8z"/><circle cx="8" cy="8" r="1.9"/>',
    open: '<path d="M9.4 2.6h4v4M13.4 2.6L7.6 8.4"/><path d="M12 9.6v3.8H2.6V4h3.8"/>',
    play: '<path d="M4.6 2.8v10.4L12.8 8z" fill="currentColor" stroke="none"/>',
    stop: '<rect x="3.6" y="3.6" width="8.8" height="8.8" fill="currentColor" stroke="none"/>',
    pause: '<path d="M5.4 3.4v9.2M10.6 3.4v9.2"/>',
    copy: '<rect x="5.4" y="5.4" width="7.8" height="7.8"/><path d="M10.6 5.4V2.8H2.8v7.8h2.6"/>',
    out: '<path d="M6.2 2.8H2.8v10.4h3.4"/><path d="M10 5l3 3-3 3M13 8H6"/>',
    key: '<circle cx="5.4" cy="8" r="2.6"/><path d="M8 8h5.4M11.6 8v2.4M13.4 8v1.6"/>',
    undo: '<path d="M5.4 5.2H10a3.4 3.4 0 0 1 0 6.8H6.4"/><path d="M7.6 2.8L5.2 5.2l2.4 2.4"/>',
    guide: '<circle cx="8" cy="8" r="5.6"/><path d="M10.4 5.6L9 9 5.6 10.4 7 7z"/>',
    list: '<path d="M5.4 4h7.8M5.4 8h7.8M5.4 12h7.8M2.6 4h.1M2.6 8h.1M2.6 12h.1"/>',
    folder: '<path d="M2.2 3.6h4.2l1.4 1.6h6v7.2H2.2z"/><path d="M2.2 7h11.6"/>'
  };
  // First match wins; checked against the label in lower case.
  const RULES = [
    [/^(cancel|back|skip|no e-?mail|finish without|«|»|‹|›|←|→|&larr;|&rarr;)/, null],
    [/^(sign out)/, 'out'],
    [/(file explorer|job logs|log folder)/, 'folder'],
    [/(refresh|discover|check again|re-?check|ask vbr again|test all|read now|reconnect)/, 'refresh'],
    [/^(preview|watch|view|show)/, 'eye'],
    [/(test)/, 'test'],
    [/^(save|done|turn on|apply|stay signed in|mark (all )?as read|confirm|yes|ok$|keep)/, 'check'],
    [/^(add|new|create)/, 'plus'],
    [/^(remove|delete|clean)/, 'trash'],
    [/^(clear|discard|dismiss|suppress)/, 'clear'],
    [/^(edit|change|rename|set )/, 'edit'],
    [/^(download|export|save as)/, 'download'],
    [/^(import|restore|upload)/, 'import'],
    [/(e-?mail|send)/, 'mail'],
    [/^(open|full detail|how to reach|go to)/, 'open'],
    [/^(run|verify|start|resume|try)/, 'play'],
    [/^(stop|end )/, 'stop'],
    [/^(pause)/, 'pause'],
    [/^(copy)/, 'copy'],
    [/(password|reset)/, 'key'],
    [/^(undo)/, 'undo'],
    [/^(guide)/, 'guide'],
    [/^(steps|log)/, 'list']
  ];
  const pick = (label) => {
    const t = label.trim().toLowerCase();
    if (!t) return null;
    for (const [re, k] of RULES) if (re.test(t)) return k;
    return null;
  };
  const svg = (k) => '<svg class="btn-auto-ic" data-k="' + k + '" viewBox="0 0 16 16" width="14" height="14" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="square" stroke-linejoin="miter">' + P[k] + '</svg>';
  const deco = (b) => {
    const mine = b.querySelector(':scope > svg.btn-auto-ic');
    const own = [...b.querySelectorAll('svg')].some(s => !s.classList.contains('btn-auto-ic'));
    // data-noicon: a button that draws its own mark another way (Run now's pulse).
    if (own || b.hasAttribute('data-noicon')) { if (mine) mine.remove(); return; }
    const k = pick(b.textContent || '');
    if (!k) { if (mine) mine.remove(); return; }
    if (mine && mine.dataset.k === k) return;
    if (mine) mine.remove();
    b.insertAdjacentHTML('afterbegin', svg(k));
  };
  let queued = false;
  const sweep = () => { queued = false; document.querySelectorAll('.btn').forEach(deco); };
  const later = () => { if (!queued) { queued = true; setTimeout(sweep, 60); } };
  const start = () => { sweep(); new MutationObserver(later).observe(document.body, { childList: true, subtree: true, characterData: true }); };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start); else start();
})();
