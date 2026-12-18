import { t, locale } from "./locale.js";
import { API, RefreshLoop } from "./api.js";
import { element, button, Widget, Drawer, pagination, timestamp } from "./widgets.js";

document.documentElement.lang = locale;
document.querySelector('.skip-link').textContent = t('Skip to content');
document.querySelector('.initial p').textContent = t('Opening your local dashboard…');

function languageSwitch() {
  const target = locale === 'ru' ? 'en' : 'ru';
  const control = button(target === 'ru' ? 'Русский' : 'English', () => {
    history.replaceState({ locale: target }, '');
    location.reload();
  }, 'text-button language-switch');
  control.lang = target;
  control.title = t('Language');
  return control;
}

const PAGES = {
  '/': [t('Home'), t('Your knowledge, in view.'), t('Browse what is recorded. Keep the wider picture clear.')],
  '/search': [t('Search'), t('Find a record.'), t('Search by exact name, alias or immutable ID.')],
  '/agenda': [t('Agenda'), t('Make room for what matters.'), t('Calendar, reminders and automation, with their sources kept distinct.')],
  '/finance': [t('Finance'), t('See the financial picture.'), t('Owner-scoped investment reports, with exact values and clear coverage.')],
  '/medical': [t('Medical'), t('Keep the history together.'), t('Laboratory observations and their original context.')],
  '/contacts': [t('Contacts'), t('Stay close to your network.'), t('People, relationships and the evidence behind them.')],
  '/memory': [t('Memory & lifestyle'), t('Keep the useful things.'), t('Captures and knowledge changes, without confusing them with personal events.')],
  '/learning': [t('Learning & research'), t('Follow your questions.'), t('Existing topics and resources, with progress grounded in recorded milestones.')]
};
const NAV = [['/', t('Home'), '⌂'], ['/agenda', t('Agenda'), '01'], ['/finance', t('Finance'), '02'], ['/medical', t('Medical'), '03'],
  ['/contacts', t('Contacts'), '04'], ['/memory', t('Memory & lifestyle'), '05'], ['/learning', t('Learning & research'), '06']];
const PLACEHOLDERS = {
  '/agenda': [[t('Calendar & reminders'), t('No calendar or reminder service is connected.')], [t('KG automation'), t('Schedule and run summaries are not available yet. Configured schedules will not be presented as proof that a worker is running.')]],
  '/medical': [[t('Laboratory history'), t('Laboratory rows and analyte trends are not available yet.')], [t('Diagnoses'), t('Diagnosis management is not connected. Laboratory flags will not be treated as diagnoses.')]],
  '/contacts': [[t('Contact summaries'), t('Contact ranking, profiles and relationship views are not available yet. You can search existing graph identities.')]],
  '/memory': [[t('Capture inbox'), t('Capture lists and detail views are not available yet.')], [t('Knowledge activity'), t('The knowledge-change timeline is not available yet. Capture creation time is not a personal occurrence date.')]],
  '/learning': [[t('Topics & resources'), t('Use identity search to find existing records when your Vault has matching metadata.')], [t('Learning progress'), t('Milestones and assessments are not connected. Activity alone does not establish mastery.')]]
};
const root = document.querySelector('#app');
const drawer = new Drawer();
let context = null;
let epoch = 0;
let expiryTimer = null;
let expiresAt = null;
let lastInput = '';
let main = null;
const api = new API({ onExpired: () => lock(t('Your session expired. Sign in again to continue.')), onExpiry: scheduleExpiry });
const refresh = new RefreshLoop(api, { active: () => Boolean(context), changed: sourceChanged, delayed: refreshDelayed });

function message(error) {
  return ({ authentication_required: t('The secret was not accepted. Please try again.'), rate_limited: t('Too many requests. Wait a minute and try again.'),
    request_forbidden: t('The request could not be verified. Reload this page and try again.'), timeout: t('This view took too long to respond. Try again.'),
    network_error: t('The local host could not be reached. Check that it is running, then try again.'),
    context_changed: t('The source or page context changed. Start this query again.'), not_found: t('This record is not available.'),
    invalid_arguments: t('Check your search text and filters, then try again.') })[error?.code] || t('This view could not be loaded. Try again.');
}
function scheduleExpiry(value) {
  clearTimeout(expiryTimer); expiresAt = Date.parse(value);
  if (!Number.isFinite(expiresAt)) return;
  expiryTimer = setTimeout(async () => {
    if (!context) return;
    try { const session = await api.session(); if (!session.authenticated) lock(t('Your session expired. Sign in again to continue.')); }
    catch (error) { if (error.name !== 'AbortError') lock(t('Sign in again to verify your session.')); }
  }, expiresAt <= Date.now() ? 30000 : expiresAt - Date.now() + 100);
}
function link(path, label, className = '') {
  const node = element('a', className, label); node.href = path;
  node.addEventListener('click', event => {
    if (event.button || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault(); navigate(path);
  });
  return node;
}
function lock(notice = '') {
  refresh.stop();
  epoch += 1; context = null; lastInput = ''; main = null;
  clearTimeout(expiryTimer); expiresAt = null; drawer.close(); api.clear();
  root.replaceChildren(); root.setAttribute('aria-busy', 'false');
  document.title = t('Knowledge dashboard');
  const page = element('main', 'auth-page'); page.id = 'main';
  const frame = element('div', 'auth-frame');
  const story = element('section', 'auth-story');
  story.append(element('div', 'wordmark', 'KNOWLEDGE'), element('p', 'auth-eyebrow', t('A LOCAL VIEW')),
    element('h1', '', t('Keep the picture clear.')), element('p', '', t('A quiet place to browse the knowledge in your Vault.')),
    element('p', 'auth-trust', t('Read only · One Vault · On your device')));
  const panel = element('section', 'auth-panel'); panel.setAttribute('aria-labelledby', 'login-title');
  const heading = element('h2', '', t('Open your dashboard')); heading.id = 'login-title';
  panel.append(languageSwitch(), element('span', 'eyebrow', t('WELCOME BACK')), heading, element('p', 'muted', t('Enter the local access secret configured for this host.')));
  const alert = element('p', 'form-notice', notice); alert.setAttribute('role', 'status');
  const form = element('form', 'auth-form'); form.method = 'post'; form.action = '/api/v1/session/login';
  const label = element('label', '', t('Access secret')); label.htmlFor = 'access-secret';
  const input = element('input'); input.id = 'access-secret'; input.type = 'password'; input.name = 'secret';
  input.required = true; input.maxLength = 128; input.autocomplete = 'off'; input.spellcheck = false;
  input.setAttribute('aria-describedby', 'secret-help');
  const help = element('p', 'small muted', t('The secret stays out of URLs and browser storage.')); help.id = 'secret-help';
  const submit = element('button', 'button primary', t('Sign in')); submit.type = 'submit'; submit.disabled = true;
  form.append(label, input, help, submit); panel.append(alert, form, element('p', 'auth-footer', t('Browsing does not change your Vault or initialize Dataset storage.')));
  frame.append(story, panel); page.append(frame); root.append(page);
  const generation = epoch;
  api.session().then(session => {
    if (generation !== epoch) return;
    if (session.authenticated) { context = session; renderPage(); return; }
    submit.disabled = false;
  }).catch(error => {
    if (generation !== epoch || error.name === 'AbortError') return;
    alert.textContent = message(error); panel.append(button(t('Reconnect'), () => lock(notice)));
  });
  form.addEventListener('submit', async event => {
    event.preventDefault(); if (submit.disabled) return;
    const secret = input.value; input.value = ''; submit.disabled = true; alert.textContent = t('Verifying your session…');
    try {
      const session = await api.login(secret);
      if (generation !== epoch) return;
      context = session; alert.textContent = ''; renderPage();
    } catch (error) {
      if (generation !== epoch || error.name === 'AbortError') return;
      alert.textContent = message(error); input.focus();
    } finally { if (generation === epoch) submit.disabled = false; }
  });
}
function navigate(path, replace = false) {
  if (!PAGES[path]) path = '/';
  if (replace) history.replaceState({ locale }, '', path); else if (location.pathname !== path) history.pushState({ locale }, '', path);
  if (context) renderPage();
}
function renderPage() {
  refresh.stop();
  api.cancelAll(); drawer.close(); epoch += 1;
  const path = PAGES[location.pathname] ? location.pathname : '/';
  if (location.pathname !== path || location.search || location.hash) history.replaceState({ locale }, '', path);
  document.title = `${PAGES[path][0]} · Knowledge`;
  root.replaceChildren(); root.setAttribute('aria-busy', 'false');
  const shell = element('div', 'app-shell');
  const aside = element('aside', 'sidebar');
  const brand = link('/', '', 'brand');
  const mark = element('span', 'brand-mark', 'K'); mark.setAttribute('aria-hidden', 'true');
  const brandText = element('span'); brandText.append(element('strong', '', 'Knowledge'), element('small', '', t('Your local workspace')));
  brand.append(mark, brandText); aside.append(brand);
  const nav = element('nav', 'navigation'); nav.setAttribute('aria-label', t('Main navigation'));
  for (const [href, label, icon] of NAV) {
    const item = link(href, '', 'nav-link');
    const symbol = element('span', 'nav-symbol', icon); symbol.setAttribute('aria-hidden', 'true');
    item.append(symbol, element('span', '', label)); if (path === href) item.setAttribute('aria-current', 'page'); nav.append(item);
  }
  aside.append(nav);
  const foot = element('div', 'sidebar-foot'); foot.append(element('span', 'connection-dot'), element('span', '', t('Local connection')), element('p', '', t('Your records stay in your Vault.')));
  aside.append(foot);
  const content = element('div', 'workspace');
  const top = element('header', 'topbar');
  const label = element('div', 'context-label'); label.append(element('span', 'eyebrow', t('WORKSPACE')), element('span', '', context.display_label));
  const controls = element('div', 'topbar-controls');
  controls.append(languageSwitch(), element('span', 'read-only', t('Read only')), link('/search', t('Search'), 'text-button'), button(t('Sign out'), signOut, 'text-button'));
  top.append(label, controls); content.append(top);
  main = element('main', 'page'); main.id = 'main';
  const intro = element('header', 'page-intro');
  const heading = element('h1', '', PAGES[path][1]); heading.tabIndex = -1;
  intro.append(element('p', 'eyebrow', PAGES[path][0]), heading, element('p', 'intro-copy', PAGES[path][2])); main.append(intro);
  if (path === '/') home();
  else if (path === '/search') {
    searchPanel(main);
    main.append(element('p', 'scope-notice', t('Each source reports its own state. Counts are not combined across graph identities, Contacts, Captures and change history.')));
    domainList(main, { id: 'search-contacts', title: t('Contact matches'), path: '/api/v1/contacts', fields: [t('Contact'), t('Status')], open: item => contactDetail(item, displayDate()), initial: false, shared: true });
    captureList(main, false);
    activityList(main, false, true);
  }
  else if (path === '/agenda') agendaPage();
  else if (path === '/contacts') contactsPage();
  else if (path === '/finance') financePage();
  else if (path === '/medical') medicalPage();
  else if (path === '/memory') memoryPage();
  else if (path === '/learning') learningPage();
  else {
    const cards = element('div', 'widget-grid');
    for (const [title, copy] of PLACEHOLDERS[path]) {
      const widget = new Widget(title); widget.render({ status: 'unavailable' }, { message: copy }); cards.append(widget.node);
    }
    main.append(cards, link('/search', t('Search existing records →'), 'inline-link'));
  }
  content.append(main);
  const footer = element('footer', 'page-footer'); footer.append(element('span', '', 'KNOWLEDGE SDK'), element('span', '', `${t('Display timezone: ')}${context.timezone}`)); content.append(footer);
  shell.append(aside, content); root.append(shell); heading.focus({ preventScroll: true }); refresh.start();
}
async function signOut() {
  refresh.stop();
  const generation = ++epoch;
  context = null; clearTimeout(expiryTimer); expiresAt = null;
  api.cancelAll(); drawer.close(); root.setAttribute('aria-busy', 'true');
  // Remove private DOM immediately, even when the network is slow.
  root.replaceChildren(element('main', 'initial', t('Signing out…'))); lastInput = '';
  try { await api.logout(); if (generation === epoch) lock(t('You have signed out.')); }
  catch (error) {
    if (generation !== epoch || error.name === 'AbortError') return;
    // Do not silently sign in again while the server cookie may still be valid.
    context = null; api.clear(); clearTimeout(expiryTimer); epoch += 1;
    root.replaceChildren();
    const panel = element('main', 'initial'); panel.id = 'main';
    panel.append(element('h1', '', t('Your local view is cleared.')), element('p', 'muted', t('Sign-out could not be confirmed. Keep this page open and retry to end the server session.')),
      button(t('Retry sign out'), async () => {
        try { await api.session(); await api.logout(); lock(t('You have signed out.')); }
        catch (retryError) { panel.querySelector('p').textContent = message(retryError); }
      })); root.append(panel); root.setAttribute('aria-busy', 'false');
  }
}
function home() {
  const strip = element('div', 'trust-strip');
  for (const [label, copy] of [[t('A read-only view'), t('Browse without changing records')], [t('Local by default'), t('No external fetching or model calls')], [t('Evidence in context'), t('Unknown values stay unknown')]]) {
    const item = element('div'); item.append(element('strong', '', label), element('span', '', copy)); strip.append(item);
  }
  main.append(strip);
  const grid = element('div', 'home-grid'); main.append(grid);
  searchPanel(grid);
  const available = new Widget(t('Available views'), t('What this host can show right now.')); grid.append(available.node);
  const generation = epoch;
  async function load() {
    available.render({ status: 'loading' }, { message: t('Checking available reads…') });
    try {
      const result = await api.get('/api/v1/dashboard/availability', {}, 'availability');
      if (generation !== epoch) return;
      const list = element('ul', 'feature-list');
      const labels = { search: t('Identity search'), contacts: t('Contact summaries'), memory: t('Captures & activity'), finance: t('Finance reports'), medical: t('Laboratory history'), automation: t('KG automation'), calendar: t('Calendar'), learning: t('Learning progress'), hermes: t('Hermes jobs'), os: t('System jobs') };
      for (const feature of (result.data?.features || []).slice(0, 10)) {
        const row = element('li');
        row.append(element('span', '', labels[feature.feature] || t('Other read')), element('span', feature.state === 'available' || feature.state === 'empty' ? 'feature-ready' : 'muted', feature.state === 'available' ? t('Ready') : feature.state === 'empty' ? t('Ready · empty') : feature.reason === 'not_connected' ? t('Not connected') : t('Not available yet'))); list.append(row);
      }
      available.render(result, { content: list, timezone: context.timezone, message: result.status === 'unavailable' ? t('This view is not available with the current access permissions.') : null });
    } catch (error) { if (generation === epoch && error.name !== 'AbortError') available.render({ status: 'error' }, { message: message(error), retry: load }); }
  }
  load();
  const overview = element('div', 'widget-grid home-overview'); main.append(overview);
  const tasks = [];
  const calendar = new Widget(t('Calendar')); calendar.render({ status: 'unavailable' }, { message: t('Calendar integration is not connected. Recorded Capture and change-history dates are not upcoming appointments.') }); overview.append(calendar.node);
  tasks.push(homeSummary(overview, { id: 'home-contacts', title: t('Recorded contact signals'), path: '/api/v1/contacts/top', params: { as_of: displayDate() }, target: '/contacts', label: item => item.name, detail: item => contactDetail(item, displayDate()) }));
  tasks.push(homeSummary(overview, { id: 'home-captures', title: t('Recent Captures'), path: '/api/v1/captures', params: { limit: 5 }, target: '/memory', label: item => `${item.title} · ${t('Captured ')}${timestamp(item.captured_at, context.timezone)} ${t('(recorded time)')}`, detail: captureDetail }));
  tasks.push(homeSummary(overview, { id: 'home-activity', title: t('Recent knowledge changes'), path: '/api/v1/activity', params: { limit: 5 }, target: '/memory', label: item => `${activitySummary(item)} · ${timestamp(item.created_at, context.timezone)} ${t('(recorded time)')}` }));
  tasks.push(operationalPanel(overview, { id: 'home-notifications', title: t('Recent KG notifications'), path: '/api/v1/notifications', compact: true }));
  const worker = async () => { while (tasks.length && generation === epoch) await tasks.shift()(); };
  Promise.all([worker(), worker()]);
  const scopes = new Widget(t('Finance & laboratory views')); const choices = element('div'); choices.append(element('p', 'muted', t('Select an explicit owner or subject in the category before reading reports.')), link('/finance', t('Choose a financial owner →'), 'inline-link'), element('br'), link('/medical', t('Choose a laboratory subject →'), 'inline-link'), element('br'), link('/agenda', t('Browse KG automation →'), 'inline-link')); scopes.render({ status: 'ok' }, { content: choices }); overview.append(scopes.node);
}
function searchPanel(parent) {
  const area = element('div', 'search-area');
  const form = element('form', 'search-form'); form.method = 'post'; form.action = '/';
  const label = element('label', '', t('Search records')); label.htmlFor = 'record-query';
  const input = element('input'); input.id = 'record-query'; input.type = 'search'; input.name = 'q'; input.required = true; input.maxLength = 200; input.value = lastInput;
  input.placeholder = t('Exact name, alias or ID'); input.autocomplete = 'off'; input.spellcheck = false;
  const row = element('div', 'search-input-row');
  const submit = element('button', 'button primary', t('Search')); submit.type = 'submit'; row.append(input, submit);
  const filters = element('div', 'search-filters');
  function select(id, title, options) {
    const field = element('div'); const caption = element('label', 'small', title); caption.htmlFor = id;
    const menu = element('select'); menu.id = id;
    for (const [value, name] of options) { const item = element('option', '', name); item.value = value; menu.append(item); }
    field.append(caption, menu); filters.append(field); return menu;
  }
  const type = select('record-type', t('Record type'), [['', t('All types')], ['person', t('People')], ['organization', t('Organizations')], ['project', t('Projects')]]);
  const limit = select('record-limit', t('Result limit'), [['25', '25 records'], ['50', '50 records'], ['100', '100 records']]);
  form.append(label, row, filters, element('p', 'small muted', t('Exact identity matches only. This does not search Capture bodies or Dataset rows.')));
  const results = new Widget(t('Identity search'), t('Policy-visible records from the current Vault.'));
  results.render({ status: 'empty' }, { message: t('Enter a name, alias or ID to begin.') });
  area.append(form, results.node); parent.append(area);
  const generation = epoch;
  let requestGeneration = 0;
  async function run() {
    const query = input.value.trim();
    if (!query || query.length > 200 || new TextEncoder().encode(query).length > 800) { input.setCustomValidity(t('Use 1–200 characters and at most 800 UTF-8 bytes.')); input.reportValidity(); return; }
    input.setCustomValidity(''); lastInput = query;
    const current = ++requestGeneration;
    results.render({ status: 'loading' }, { message: t('Looking for permitted identity matches…') });
    const params = { q: query, limit: limit.value }; if (type.value) params.entity_type = type.value;
    try {
      const result = await api.get('/api/v1/search', params, 'search');
      if (generation !== epoch || current !== requestGeneration) return;
      const records = result.data?.items || [];
      const body = element('div');
      if (records.length) {
        const scroll = element('div', 'table-scroll');
        const table = element('table', 'results-table');
        const caption = element('caption', 'sr-only', t('Permitted identity search results')); table.append(caption);
        const head = element('thead'); const tr = element('tr');
        for (const title of [t('Record'), t('Type'), t('Matched by')]) { const th = element('th', '', title); th.scope = 'col'; tr.append(th); } head.append(tr); table.append(head);
        const rows = element('tbody');
        for (const record of records.slice(0, 100)) {
          const recordRow = element('tr'); const name = element('td');
          name.append(button(record.name || record.id, () => drawer.show(record.name || t('Record'), [
            [t('Identity'), record.id], [t('Record type'), t(record.type)], [t('Status'), t(record.record_status)], [t('Aliases'), record.aliases || []], [t('Matched by'), (record.signals || []).map(t)]
          ], result.evidence || []), 'record-link'));
          name.append(element('span', 'record-id mono', record.id));
          recordRow.append(name, element('td', '', t(record.type)), element('td', '', (record.signals || []).map(t).join(', '))); rows.append(recordRow);
        }
        table.append(rows); scroll.append(table); body.append(scroll, pagination(result.data?.page));
      }
      const statusText = { empty: t('No permitted identity matches were found. Try an exact name or alias.'), unavailable: t('Search is not available with the current access permissions.'), partial: t('This is a partial result. Refine the filters if the result limit was reached.'), stale: t('The source has changed or is out of date. Refresh before relying on this view.'), error: t('The search could not be completed.') };
      results.render(result, { content: body, message: statusText[result.status], retry: result.status === 'error' || result.status === 'stale' ? run : undefined,
        timezone: context.timezone, openEvidence: refs => drawer.show(t('Source references'), [], refs) });
    } catch (error) { if (generation === epoch && current === requestGeneration && error.name !== 'AbortError') results.render({ status: 'error' }, { message: message(error), retry: run }); }
  }
  form.addEventListener('submit', event => { event.preventDefault(); run(); if (input.checkValidity()) main.dispatchEvent(new CustomEvent('search-sources', { detail: input.value.trim() })); });
  function changed() {
    input.setCustomValidity(''); requestGeneration += 1; api.cancel('search');
    main.dispatchEvent(new CustomEvent('search-sources-reset'));
    results.render({ status: 'empty' }, { message: t('Search again with the updated text and filters.') });
  }
  input.addEventListener('input', changed);
  for (const control of [type, limit]) control.addEventListener('change', changed);
}
// Domain reads share bounded controls, while each widget owns its request/state.
let detailGeneration = 0;
drawer.node.addEventListener('close', () => { if (!drawer.node.open) invalidateDetails(); });
function invalidateDetails() { detailGeneration += 1; api.cancel('domain-detail'); api.cancel('domain-relations'); drawer.close(); }
function queryForm(id, title, options = [], window = false) {
  const form = element('form', 'domain-filters'); form.method = 'post'; form.action = '/';
  const caption = element('label', '', title); caption.htmlFor = id;
  const input = element('input'); input.type = 'search'; input.id = id; input.maxLength = 200; input.autocomplete = 'off';
  const row = element('div', 'search-input-row'); const submit = element('button', 'button primary', t('Apply filters')); submit.type = 'submit';
  row.append(input, submit); form.append(caption, row);
  const controls = {};
  for (const [key, label, values] of options) {
    const field = element('div'); const name = element('label', 'small', label); name.htmlFor = id + '-' + key;
    const select = element('select'); select.id = name.htmlFor;
    for (const [value, text] of values) { const choice = element('option', '', text); choice.value = value; select.append(choice); }
    controls[key] = select; field.append(name, select); form.append(field);
  }
  if (window) {
    for (const [key, label] of [['from', t('From (include timezone offset)')], ['to', t('To (exclusive, include timezone offset)')]]) {
      const caption = element('label', 'small', label); caption.htmlFor = id + '-' + key;
      const value = element('input'); value.id = caption.htmlFor; value.type = 'text'; value.maxLength = 40; value.placeholder = '2026-10-01T00:00:00+03:00';
      controls[key] = value; form.append(caption, value);
    }
  }
  return { form, input, controls };
}
function domainList(parent, { id, title, description, path, options = [], extra = () => ({}), open, fields, initial = true, shared = false, window = false }) {
  const area = element('section', 'domain-list');
  const filter = queryForm(id, t('Search ') + title.toLowerCase(), options, window);
  const widget = new Widget(title, description); area.append(filter.form, widget.node); parent.append(area);
  let pageIndex = 0, cursors = [null], filters = {}, serial = 0;
  const generation = epoch;
  function reset() { pageIndex = 0; cursors = [null]; }
  async function load(restart = false) {
    if (restart) reset();
    const current = ++serial; invalidateDetails();
    widget.render({ status: 'loading' }, { message: t('Reading permitted records…') });
    try {
      const params = { ...filters, ...extra(), limit: '25' };
      if (cursors[pageIndex]) params.cursor = cursors[pageIndex];
      const result = await api.get(path, params, id);
      if (generation !== epoch || current !== serial) return;
      const items = result.data?.items || [];
      const body = element('div');
      if (items.length) {
        const scroll = element('div', 'table-scroll'); const table = element('table', 'results-table');
        table.append(element('caption', 'sr-only', title + t(' permitted records')));
        const head = element('thead'); const header = element('tr');
        for (const label of fields) { const cell = element('th', '', label); cell.scope = 'col'; header.append(cell); } head.append(header); table.append(head);
        const rows = element('tbody');
        for (const item of items) {
          const row = element('tr'); const name = element('td');
          name.append(button(item.name || item.title || activitySummary(item), () => open(item), 'record-link'));
          const values = path.includes('captures') ? [t(item.kind), t(item.status), timestamp(item.captured_at, context.timezone)]
            : path.includes('activity') ? [t(item.type.replaceAll('_', ' ')), timestamp(item.created_at, context.timezone)] : [t(item.record_status)];
          row.append(name, ...values.map(value => element('td', '', value))); rows.append(row);
        }
        table.append(rows); scroll.append(table); body.append(scroll);
      }
      const pager = pagination(result.data?.page, { index: pageIndex + 1,
        back: pageIndex > 0 ? () => { pageIndex -= 1; load(); } : null,
        next: cursor => { if (pageIndex >= 4) return; cursors[++pageIndex] = cursor; load(); } });
      body.append(pager);
      if (pageIndex >= 4 && result.data?.page?.next_cursor) body.append(element('p', 'muted', t('Five-page browsing limit reached. Refine the filters to continue.')));
      widget.render(result, { content: body, timezone: context.timezone,
        message: result.status === 'empty' ? t('No permitted records match these filters.') : result.status === 'unavailable' ? t('This source is not available with the current permissions or schema.') : null,
        openEvidence: refs => drawer.show(t('Source references'), [], refs) });
    } catch (error) {
      if (generation === epoch && current === serial && error.name !== 'AbortError') widget.render({ status: 'error' }, { message: message(error), retry: () => load(true) });
    }
  }
  function changed() { serial += 1; api.cancel(id); invalidateDetails(); reset(); widget.render({ status: 'empty' }, { message: t('Apply the updated filters to read this source.') }); }
  filter.input.addEventListener('input', changed);
  Object.values(filter.controls).forEach(control => control.addEventListener('change', changed));
  if (shared) {
    parent.addEventListener('search-sources', event => { filter.input.value = event.detail; filters = { q: event.detail }; for (const control of Object.values(filter.controls)) control.value = ''; load(true); });
    parent.addEventListener('search-sources-reset', changed);
  }
  filter.form.addEventListener('submit', event => {
    event.preventDefault(); filters = {};
    const query = filter.input.value.trim(); if (query) filters.q = query;
    for (const [key, control] of Object.entries(filter.controls)) if (control.value) filters[key] = control.value;
    load(true);
  });
  if (initial) load(); else widget.render({ status: 'empty' }, { message: t('Enter a query and apply filters to search this source.') });
  return () => load(true);
}
async function contactDetail(item, asOf) {
  const generation = epoch, current = ++detailGeneration;
  drawer.show(item.name, [[t('State'), t('Loading permitted profile and relations…')]]);
  const reads = await Promise.allSettled([
    api.get('/api/v1/contacts/' + item.id, {}, 'domain-detail'),
    api.get('/api/v1/contacts/' + item.id + '/relations', { depth: '2', as_of: asOf }, 'domain-relations')
  ]);
  if (generation !== epoch || current !== detailGeneration) return;
  const [profile, network] = reads;
  const fields = [];
  if (profile.status === 'fulfilled') {
    const record = profile.value.data?.item;
    if (record) {
      fields.push([t('Identity'), record.id], [t('Status'), t(record.record_status)], [t('Aliases'), record.aliases],
        [t('Emails'), record.emails || t('Private contact access not enabled')], [t('Phones'), record.phones || t('Private contact access not enabled')]);
      if (record.interaction) fields.push([t('Ranking formula'), record.interaction.formula], [t('Score'), record.interaction.score ?? t('Unknown')],
        [t('Recorded interactions'), record.interaction.interaction_count ?? t('Unknown')], [t('Latest substantive interaction'), record.interaction.latest_at ? timestamp(record.interaction.latest_at, context.timezone) : t('Unknown')],
        [t('Ranking reasons'), record.interaction.reasons.map(t)]);
      if (record.relationship_strength) fields.push([t('Relationship strength'), record.relationship_strength.score ?? t('Unknown')], [t('Strength calculation'), t(record.relationship_strength.explanation)]);
    } else fields.push([t('Profile'), t('Unavailable')]);
  } else fields.push([t('Profile'), message(profile.reason)]);
  if (network.status === 'fulfilled') {
    const data = network.value.data;
    if (data) {
      const labels = new Map(data.nodes.map(node => [node.id, node.name]));
      fields.push([t('Relationship scope'), t('Policy-visible recorded relationships · depth 2 · as of ') + asOf]);
      fields.push([t('Relationships'), data.edges.length ? data.edges.map(edge => `${labels.get(edge.source) || edge.source} → ${edge.predicate} → ${labels.get(edge.target) || edge.target}`).join('\n') : t('No permitted recorded relationships.')]);
      if (network.value.status === 'partial') fields.push([t('Coverage'), t('Traversal bound reached; this network is partial.')]);
    } else fields.push([t('Relationships'), t('Unavailable')]);
  } else fields.push([t('Relationships'), message(network.reason)]);
  drawer.show(item.name, fields, profile.status === 'fulfilled' ? profile.value.data?.item?.interaction?.evidence || [] : []);
}
function displayDate() {
  const parts = new Intl.DateTimeFormat('en-CA', { timeZone: context.timezone, year: 'numeric', month: '2-digit', day: '2-digit' }).formatToParts(new Date());
  const part = type => parts.find(item => item.type === type).value;
  return `${part('year')}-${part('month')}-${part('day')}`;
}
function contactsPage() {
  const dateForm = element('form', 'domain-filters'); const label = element('label', '', t('Ranking and relationship date')); label.htmlFor = 'contacts-date';
  const date = element('input'); date.id = 'contacts-date'; date.type = 'date'; date.required = true;
  date.value = displayDate();
  const apply = element('button', 'button secondary', t('Update ranking')); apply.type = 'submit'; dateForm.append(label, date, apply); main.append(dateForm);
  const top = new Widget(t('Top recorded contacts'), t('interaction-v1 · 60% recency + 40% interaction frequency. Signals use permitted recorded interactions only.')); main.append(top.node);
  const generation = epoch;
  let serial = 0;
  async function loadTop() {
    const current = ++serial; invalidateDetails(); top.render({ status: 'loading' }, { message: t('Computing visible interaction signals…') });
    try {
      const result = await api.get('/api/v1/contacts/top', { as_of: date.value }, 'top');
      if (generation !== epoch || current !== serial) return;
      const list = element('ol', 'ranking-list');
      for (const item of result.data?.items || []) {
        const row = element('li'); row.append(button(item.name, () => contactDetail(item, date.value), 'record-link'),
          element('span', 'rank-score', String(item.interaction.score)), element('p', 'muted small', item.interaction.reasons.map(t).join(' '))); list.append(row);
      }
      top.render(result, { content: list, timezone: context.timezone, message: result.status === 'unavailable' ? t('Ranking is unavailable without permitted recorded interaction signals and Intelligence access. Contacts remain browsable below.') : null });
    } catch (error) { if (generation === epoch && current === serial && error.name !== 'AbortError') top.render({ status: 'error' }, { message: message(error), retry: loadTop }); }
  }
  date.addEventListener('input', () => { serial += 1; api.cancel('top'); invalidateDetails(); top.render({ status: 'empty' }, { message: t('Update ranking for the selected date.') }); });
  dateForm.addEventListener('submit', event => { event.preventDefault(); loadTop(); }); loadTop();
  domainList(main, { id: 'contacts-list', title: t('Contacts'), description: t('Browse recorded people by name or alias.'), path: '/api/v1/contacts', fields: [t('Contact'), t('Status')], open: item => contactDetail(item, date.value) });
}
async function captureDetail(item) {
  const generation = epoch, current = ++detailGeneration;
  drawer.show(item.title, [[t('State'), t('Loading permitted Capture…')]]);
  try {
    const result = await api.get('/api/v1/captures/' + item.id, {}, 'domain-detail');
    if (generation !== epoch || current !== detailGeneration) return;
    const record = result.data?.item;
    if (!record) { drawer.show(item.title, [[t('State'), t('Capture unavailable')]]); return; }
    const fields = [[t('Kind'), t(record.kind)], [t('Status'), t(record.status)], [t('Captured at (recorded time)'), timestamp(record.captured_at, context.timezone)],
      [t('Text'), record.text], [t('Text coverage'), record.text_truncated ? t('Truncated to 10,000 characters') : t('Complete plain-text rendition')], [t('Topics'), record.topics], [t('Tags'), record.tags], [t('Permitted links'), record.links]];
    for (const [key, value] of Object.entries(record.bookmark || {})) fields.push([t(key.replaceAll('_', ' ')), value]);
    drawer.show(record.title, fields, result.evidence || []);
  } catch (error) { if (generation === epoch && current === detailGeneration && error.name !== 'AbortError') drawer.show(item.title, [[t('State'), message(error)]]); }
}
function captureList(parent, initial = true, bookmarks = false) {
  return domainList(parent, { id: bookmarks ? 'research-captures' : 'capture-list', shared: !initial, window: true, title: bookmarks ? t('Saved resources') : t('Captures'), path: '/api/v1/captures',
    description: t('Capture creation time is recorded time, not a personal occurrence. Search words are literal; filters select kind and lifecycle.'),
    options: [...(bookmarks ? [] : [['kind', t('Capture kind'), [['', t('All kinds')], ...['thought', 'idea', 'note', 'question', 'lesson', 'decision', 'observation', 'bookmark', 'reference', 'quote', 'hypothesis'].map(value => [value, t(value)])]]]),
      ['status', t('Lifecycle'), [['', t('All states')], ...['inbox', 'reviewed', 'linked', 'promoted', 'archived'].map(value => [value, t(value)])]]],
    extra: () => bookmarks ? { kind: 'bookmark' } : {}, fields: [t('Capture'), t('Kind'), t('Status'), t('Captured at')], open: captureDetail, initial });
}
function memoryPage() {
  main.append(element('p', 'scope-notice', t('Personal occurrences are not connected. The sources below describe saved knowledge and knowledge changes separately.')));
  captureList(main);
  activityList(main);
}
// Only localize the SDK-generated suffix. Keep names and truncated summaries intact.
function activitySummary(item) {
  if (locale !== 'ru' || !item.summary || !item.type) return item.summary;
  const type = item.type.replaceAll('_', ' ');
  const suffix = ` — ${type}.`;
  return item.summary.endsWith(suffix)
    ? `${item.summary.slice(0, -suffix.length)} — ${t(type)}.`
    : item.summary;
}

function activityList(parent, initial = true, shared = false) {
  domainList(parent, { id: 'activity-list', initial, shared, window: true, title: t('Knowledge activity'), description: t('Existing change-history projection. Last 30 calendar days through today, in your configured timezone.'),
    path: '/api/v1/activity', fields: [t('Change'), t('Type'), t('Recorded at')], open: item => drawer.show(t('Knowledge change'), [[t('Summary'), activitySummary(item)], [t('Type'), locale === 'ru' ? t(item.type.replaceAll('_', ' ')) : item.type], [t('Recorded at'), timestamp(item.created_at, context.timezone)], [t('Source'), t(item.source)], [t('Permitted objects'), item.objects.map(object => object.name)]], item.objects.map(object => ({ record_id: object.id, role: 'affected_record' }))) });
}
function learningPage() {
  const unavailable = new Widget(t('Learning progress')); unavailable.render({ status: 'unavailable' }, { message: t('Milestones and assessments are not connected. Recorded resources and activity do not establish mastery.') }); main.append(unavailable.node);
  main.append(element('p', 'scope-notice', t('Search graph names/aliases and saved bookmark metadata as separate sources. Their result counts are not combined into a unique total.')));
  searchPanel(main); captureList(main, true, true);
}

function financePage() {
  const generation = epoch;
  const scopes = new Widget(t('Finance scope'), t('Choose an explicit visible owner. Account filters apply to positions, transactions and investment P&L.'));
  main.append(scopes.node);
  let sequence = 0;
  async function loadScopes() {
    const current = ++sequence;
    scopes.render({ status: 'loading' }, { message: t('Reading permitted financial scopes…') });
    try {
      const result = await api.get('/api/v1/finance/scopes', {}, 'finance-scopes');
      if (generation !== epoch || current !== sequence) return;
      if (!result.data?.owners?.length) {
        scopes.render(result, { message: result.status === 'empty' ? t('No visible financial owners are recorded.') : t('Finance is unavailable. It requires an explicitly installed Finance plugin and Finance, graph and Dataset read access.'), retry: loadScopes });
        return;
      }
      financeControls(result, scopes, generation);
    } catch (error) {
      if (generation === epoch && current === sequence && error.name !== 'AbortError') scopes.render({ status: 'error' }, { message: message(error), retry: loadScopes });
    }
  }
  loadScopes();
}
function financeControls(scopeResult, scopeWidget, generation) {
  const catalog = scopeResult.data;
  const form = element('form', 'domain-filters finance-filters'); form.method = 'post'; form.action = '/';
  const fields = {};
  function menu(key, title, options) {
    const field = element('div'); const label = element('label', 'small', title); label.htmlFor = 'finance-' + key;
    const control = element('select'); control.id = label.htmlFor;
    field.append(label, control); form.append(field); fields[key] = control;
    setOptions(control, options); return control;
  }
  function setOptions(control, options) {
    control.replaceChildren();
    for (const [value, label] of options) { const option = element('option', '', label); option.value = value; control.append(option); }
  }
  menu('owner_id', t('Financial owner'), [['', t('Choose an owner')], ...catalog.owners.map(item => [item.id, item.name])]).required = true;
  menu('account_id', t('Financial account'), [['', t('All visible owner accounts')]]);
  menu('asset_id', t('Financial instrument'), [['', t('All visible owner instruments')]]);
  const today = displayDate();
  for (const [key, title, value] of [['as_of', t('Valuation date (UTC)'), today], ['from', t('Period from (UTC)'), today.slice(0, 8) + '01'], ['to', t('Period through (UTC)'), today]]) {
    const field = element('div'); const label = element('label', 'small', title); label.htmlFor = 'finance-' + key;
    const input = element('input'); input.type = 'date'; input.id = label.htmlFor; input.required = true; input.value = value;
    fields[key] = input; field.append(label, input); form.append(field);
  }
  menu('currency', t('Net worth reporting currency'), ['EUR', 'USD', 'GBP', ...catalog.assets.map(item => item.currency)].filter((value, index, all) => value && all.indexOf(value) === index).map(value => [value, t(value)]));
  menu('period', t('Investment P&L period'), [['total', t('Period total')], ['monthly', t('Monthly')]]);
  menu('direction', t('Debt direction'), [['', t('Receivables and payables')], ['payable', t('Payables')], ['receivable', t('Receivables')]]);
  const submit = element('button', 'button primary', t('Load financial reports')); submit.type = 'submit'; form.append(submit);
  form.append(element('p', 'small muted', t('Inclusive UTC accounting dates. Net worth and debts cover the selected owner across visible accounts. Native P&L currencies remain separate. No live prices or news are fetched.')));
  scopeWidget.render(scopeResult, { content: form, timezone: context.timezone });
  const grid = element('div', 'widget-grid finance-grid'); main.append(grid);
  let queryVersion = 0;
  const definitions = [
    ['net-worth', t('Owner net worth'), t('Recorded assets, cash and debt, with explicit FX coverage.'), [t('Kind'), t('Currency'), t('Native value'), t('Reporting value')], item => [t(item.kind), item.currency, item.value, item.reporting_value]],
    ['positions', t('Positions'), t('Complete owner replay before account selection and display paging.'), [t('Instrument'), t('Currency'), t('Quantity'), t('Unit'), t('FIFO basis'), t('Market value')], item => [item.instrument || item.asset_id, item.currency, item.quantity, item.unit, item.cost_basis, item.market_value]],
    ['liabilities', t('Receivables & liabilities'), t('Recorded principal and explicit accrued interest; no automatic accrual.'), [t('Counterparty'), t('Direction'), t('Currency'), t('Principal'), t('Interest'), t('Overdue')], item => [item.counterparty, item.direction, item.currency, item.outstanding_principal, item.accrued_interest, item.overdue_principal]],
    ['transactions', t('Immutable transactions'), t('The selected period limits display only. Reversals retain the original events.'), [t('Effective at (UTC)'), t('Operation'), t('Currency'), t('Quantity'), t('Price'), t('Amount'), t('Fees')], item => [item.effective_at, item.operation, item.currency, item.quantity, item.price, item.amount, item.fees]],
    ['pnl', t('Investment P&L'), t('FIFO gross gains and fees at event date. Household, business and tax P&L are unavailable.'), [t('Period'), t('Currency'), t('Realized'), t('Variation margin'), t('Income'), t('Expense'), t('Fees'), t('Unrealized change'), t('Net P&L')], item => [item.month || t('Total'), item.currency, item.realized, item.variation_margin, item.income, item.expense, item.fees, item.unrealized_change, item.net_pnl]]
  ];
  const views = definitions.map(([id, title, description, headings, cells]) => {
    const widget = new Widget(title, description); grid.append(widget.node);
    let history = [null], index = 0, args = null, requestSequence = 0;
    function reset() {
      requestSequence += 1; api.cancel('finance-' + id); args = null; history = [null]; index = 0;
      widget.render({ status: 'empty' }, { message: t('Select an owner and load reports for this scope.') });
    }
    async function load(cursor = history[index]) {
      if (!args) return;
      const version = queryVersion, serial = ++requestSequence;
      widget.render({ status: 'loading' }, { message: t('Reading permitted financial history…') });
      try {
        const result = await api.get('/api/v1/finance/' + id, { ...args, ...(cursor ? { cursor } : {}) }, 'finance-' + id);
        if (generation !== epoch || version !== queryVersion || serial !== requestSequence) return;
        const data = result.data;
        const body = element('div');
        if (data) {
          if (id === 'net-worth') {
            body.append(element('p', 'scope-notice', `${t('Net worth: ')}${data.net_worth ?? t('Unavailable')} ${data.currency} · ${t('Known subtotal: ')}${data.known_subtotal} ${data.currency}`), element('p', 'small muted', `${t('Valuation: ')}${t(data.valuation_status)}. ${t(data.coverage)}.`));
          }
          for (const limitation of data.limitations || []) body.append(element('p', 'warning', t(limitation)));
          const rows = data.items || data.debts || (id === 'net-worth' ? data.components : data.months ? data.months.flatMap(month => month.totals.map(total => ({ ...total, month: month.from.slice(0, 7) }))) : data.totals) || [];
          if (data.months) body.append(financeChart(rows));
          if (rows.length) {
            const scroll = element('div', 'table-scroll'), table = element('table', 'results-table');
            table.append(element('caption', 'sr-only', title + t(' — exact decimal values')));
            const head = element('thead'), tr = element('tr');
            for (const heading of [...headings, t('Details')]) { const th = element('th', '', heading); th.scope = 'col'; tr.append(th); }
            head.append(tr); table.append(head); const tbody = element('tbody');
            for (const item of rows) {
              const row = element('tr');
              for (const value of cells(item)) row.append(element('td', '', value ?? t('Unknown')));
              const detail = element('td'); detail.append(button(t('View details'), () => drawer.show(title, Object.entries(item).map(([key, value]) => [t(key.replaceAll('_', ' ')), value && typeof value === 'object' ? JSON.stringify(value) : value]), result.evidence || []), 'record-link'));
              row.append(detail); tbody.append(row);
            }
            table.append(tbody); scroll.append(table); body.append(scroll);
          } else body.append(element('p', 'muted', t('No permitted recorded items in this scope and period.')));
          if (data.page) body.append(pagination(data.page, { index: index + 1,
            next: next => { history = history.slice(0, index + 1); history.push(next); index += 1; load(next); },
            back: () => { index -= 1; load(); } }));
        }
        widget.render(result, { content: body, timezone: 'Etc/UTC', message: result.status === 'unavailable' ? t('This report is unavailable. Check its source limitations.') : null,
          openEvidence: refs => drawer.show(t('Finance source references'), [], refs) });
      } catch (error) {
        if (generation === epoch && version === queryVersion && serial === requestSequence && error.name !== 'AbortError') widget.render({ status: 'error' }, { message: message(error), retry: () => { history = [null]; index = 0; load(); } });
      }
    }
    reset();
    return { reset, run(parameters) {
      const keys = id === 'net-worth' ? ['owner_id', 'as_of', 'currency'] : id === 'liabilities' ? ['owner_id', 'as_of', 'direction'] : id === 'positions' ? ['owner_id', 'account_id', 'asset_id', 'as_of'] : id === 'transactions' ? ['owner_id', 'account_id', 'asset_id', 'from', 'to'] : ['owner_id', 'account_id', 'asset_id', 'from', 'to', 'period'];
      args = Object.fromEntries(keys.filter(key => parameters[key]).map(key => [key, parameters[key]]));
      if (id === 'positions' || id === 'transactions') args.limit = 25;
      return load();
    } };
  });
  function changed() {
    queryVersion += 1; drawer.close(); views.forEach(view => view.reset());
  }
  fields.owner_id.addEventListener('change', () => {
    for (const [key, collection, title] of [['account_id', catalog.accounts, t('All visible owner accounts')], ['asset_id', catalog.assets, t('All visible owner instruments')]]) {
      setOptions(fields[key], [['', title], ...collection.filter(item => item.owner_ids?.includes(fields.owner_id.value)).map(item => [item.id, item.name])]);
    }
  });
  for (const field of Object.values(fields)) { field.addEventListener('input', changed); field.addEventListener('change', changed); }
  form.addEventListener('submit', async event => {
    event.preventDefault(); if (!form.reportValidity()) return;
    changed(); const version = queryVersion;
    const parameters = Object.fromEntries(Object.entries(fields).map(([key, field]) => [key, field.value]));
    await Promise.all(views.slice(0, 3).map(view => view.run(parameters)));
    if (generation === epoch && version === queryVersion) await Promise.all(views.slice(3).map(view => view.run(parameters)));
  });
}
function financeChart(rows) {
  const figure = element('figure'); figure.append(element('figcaption', 'small muted', t('Monthly investment P&L by native currency. Bar lengths are approximate; the table retains exact values. Missing P&L has no bar.')));
  const ns = 'http://www.w3.org/2000/svg';
  for (const currency of [...new Set(rows.map(row => row.currency))]) {
    const group = rows.filter(row => row.currency === currency);
    const maximum = Math.max(...group.map(row => Math.abs(Number(row.net_pnl ?? 0))), 1);
    const svg = document.createElementNS(ns, 'svg'); svg.setAttribute('viewBox', `0 0 600 ${group.length * 35 + 35}`); svg.setAttribute('role', 'img'); svg.setAttribute('aria-label', t('Monthly investment P&L in ') + currency); svg.setAttribute('width', '100%');
    group.forEach((row, index) => {
      const y = index * 35 + 25;
      const label = document.createElementNS(ns, 'text'); label.setAttribute('x', '0'); label.setAttribute('y', String(y)); label.setAttribute('fill', '#3f514a'); label.setAttribute('font-size', '13'); label.textContent = `${row.month} · ${row.net_pnl ?? t('Unknown')} ${currency}`; svg.append(label);
      if (row.net_pnl !== null && Number.isFinite(Number(row.net_pnl))) {
        const bar = document.createElementNS(ns, 'rect'); bar.setAttribute('x', '300'); bar.setAttribute('y', String(y - 13)); bar.setAttribute('height', '17'); bar.setAttribute('width', String(Math.abs(Number(row.net_pnl)) / maximum * 280)); bar.setAttribute('fill', Number(row.net_pnl) < 0 ? '#d79778' : '#8fc1a7'); svg.append(bar);
      }
    });
    figure.append(svg);
  }
  return figure;
}
function medicalPage() {
  const generation = epoch;
  const scope = new Widget(t('Laboratory subject'), t('Choose a recorded subject explicitly. No ownership is inferred from filenames or the current user.')); main.append(scope.node);
  const diagnosis = new Widget(t('Diagnoses')); diagnosis.render({ status: 'unavailable' }, { message: t('Diagnosis and treatment recommendations are unavailable. Laboratory flags retain their report-supplied meaning.') }); main.append(diagnosis.node);
  async function loadScopes() {
    scope.render({ status: 'loading' }, { message: t('Reading permitted laboratory subjects…') });
    try {
      const result = await api.get('/api/v1/health/labs', { scopes: 'true' }, 'lab-scopes');
      if (generation !== epoch) return;
      if (!result.data?.subjects?.length) { scope.render(result, { message: t('No supported, explicitly scoped laboratory history is available with the current Health, Dataset and graph permissions.'), retry: loadScopes }); return; }
      medicalControls(result, scope, generation);
    } catch (error) { if (generation === epoch && error.name !== 'AbortError') scope.render({ status: 'error' }, { message: message(error), retry: loadScopes }); }
  }
  loadScopes();
}
function medicalControls(scopeResult, scope, generation) {
  const form = element('form', 'domain-filters medical-filters'); form.method = 'post'; form.action = '/';
  const controls = {};
  function field(key, title, type = 'text', value = '') {
    const group = element('div'), label = element('label', 'small', title); label.htmlFor = 'lab-' + key;
    const input = element(key === 'subject_id' ? 'select' : 'input'); input.id = label.htmlFor;
    if (key !== 'subject_id') { input.type = type; input.maxLength = 200; input.value = value; }
    group.append(label, input); form.append(group); controls[key] = input; return input;
  }
  const subject = field('subject_id', t('Laboratory subject')); subject.required = true;
  for (const item of [{ id: '', name: t('Choose a subject') }, ...scopeResult.data.subjects]) { const option = element('option', '', item.name); option.value = item.id; subject.append(option); }
  field('panel', t('Laboratory panel')); field('analyte', t('Analyte (exact recorded name)'));
  const today = displayDate(), start = new Date(today + 'T00:00:00Z'); start.setUTCDate(start.getUTCDate() - 29);
  field('from', t('Test date from'), 'date', start.toISOString().slice(0, 10)).required = true;
  field('to', t('Test date through'), 'date', today).required = true;
  for (const [key, title] of [['unit', t('Series unit')], ['method', t('Series method')], ['specimen', t('Series specimen')], ['laboratory', t('Series laboratory')]]) field(key, title);
  const submit = element('button', 'button primary', t('Load laboratory history')); submit.type = 'submit'; form.append(submit);
  form.append(element('p', 'small muted', t('Inclusive test dates. Enter an exact analyte to read trends. Series filters affect trends only; each unit, method, specimen and laboratory stays separate. Text results remain text.')));
  scope.render(scopeResult, { content: form, timezone: context.timezone });
  let version = 0;
  const historyWidget = new Widget(t('Laboratory history'), t('Original observations, report-supplied reference intervals and flags. No invented clinical ranges.'));
  const trendWidget = new Widget(t('Analyte trends'), t('Raw points with original units. Unknown method or specimen stays separate from known values.'));
  main.insertBefore(historyWidget.node, main.lastChild); main.insertBefore(trendWidget.node, main.lastChild);
  let history = [null], index = 0, args = null, listSerial = 0, seriesSerial = 0;
  function reset() {
    version += 1; listSerial += 1; seriesSerial += 1; args = null; history = [null]; index = 0; drawer.close(); api.cancel('lab-list'); api.cancel('lab-series');
    historyWidget.render({ status: 'empty' }, { message: t('Select a subject and load laboratory history.') });
    trendWidget.render({ status: 'empty' }, { message: t('Choose a subject and enter an analyte to view its trends.') });
  }
  async function loadList() {
    if (!args) return;
    const current = version, serial = ++listSerial;
    const params = Object.fromEntries(['subject_id', 'panel', 'analyte', 'from', 'to'].filter(key => args[key]).map(key => [key, args[key]]));
    if (history[index]) params.cursor = history[index]; params.limit = 25;
    historyWidget.render({ status: 'loading' }, { message: t('Reading permitted observations…') });
    try {
      const result = await api.get('/api/v1/health/labs', params, 'lab-list');
      if (generation !== epoch || current !== version || serial !== listSerial) return;
      const body = element('div'), rows = result.data?.items || [];
      if (rows.length) {
        body.append(labTable(rows));
        const timeline = element('details', 'lab-timeline'); timeline.append(element('summary', '', t('Timeline of this page')));
        const list = element('ol');
        for (const row of rows) list.append(element('li', '', `${row.test_date} · ${row.panel ?? t('Unknown panel')} · ${row.analyte}: ${row.value} ${row.unit ?? t('Unknown unit')} · ${t('Flag: ')}${row.flag ?? t('Unknown')}`));
        timeline.append(list); body.append(timeline);
      }
      body.append(pagination(result.data?.page, { index: index + 1, next: cursor => { history = history.slice(0, index + 1); history.push(cursor); index += 1; loadList(); }, back: () => { index -= 1; loadList(); } }));
      if (index >= 4 && result.data?.page?.next_cursor) body.append(element('p', 'muted', t('Five-page browsing limit reached. Refine the dates, panel or analyte.')));
      historyWidget.render(result, { content: body, timezone: context.timezone, message: result.status === 'empty' ? t('No permitted observations match these filters.') : result.status === 'unavailable' ? t('Laboratory history is unavailable. Check its source limitations.') : null, openEvidence: refs => drawer.show(t('Laboratory source references'), [], refs) });
    } catch (error) { if (generation === epoch && current === version && serial === listSerial && error.name !== 'AbortError') historyWidget.render({ status: 'error' }, { message: message(error), retry: () => { history = [null]; index = 0; loadList(); } }); }
  }
  async function loadSeries() {
    if (!args?.analyte) return;
    const current = version, serial = ++seriesSerial;
    trendWidget.render({ status: 'loading' }, { message: t('Reading separate raw analyte series…') });
    try {
      const result = await api.get('/api/v1/health/labs/series', args, 'lab-series');
      if (generation !== epoch || current !== version || serial !== seriesSerial) return;
      const body = element('div', 'lab-series');
      for (const group of result.data?.series || []) {
        const section = element('section');
        section.append(element('h3', '', [group.analyte, group.unit ?? t('Unknown unit'), group.method ?? t('Unknown method'), group.specimen ?? t('Unknown specimen'), group.laboratory ?? t('Unknown laboratory')].join(' · ')), labChart(group), labTable(group.points));
        if (group.bounded) section.append(element('p', 'warning', t('Only the first 1,000 raw observations are shown. Refine the dates; no aggregation or downsampling was performed.')));
        body.append(section);
      }
      trendWidget.render(result, { content: body, timezone: context.timezone, message: result.status === 'empty' ? t('No permitted series match these filters.') : result.status === 'unavailable' ? t('This series is unavailable. Check its source limitations.') : null });
    } catch (error) { if (generation === epoch && current === version && serial === seriesSerial && error.name !== 'AbortError') trendWidget.render({ status: 'error' }, { message: message(error), retry: loadSeries }); }
  }
  Object.values(controls).forEach(input => { input.addEventListener('input', reset); input.addEventListener('change', reset); });
  form.addEventListener('submit', event => { event.preventDefault(); if (!form.reportValidity()) return; reset(); args = Object.fromEntries(Object.entries(controls).filter(([, field]) => field.value).map(([key, field]) => [key, field.value])); loadList(); loadSeries(); });
  reset();
}
function labTable(rows) {
  const scroll = element('div', 'table-scroll lab-table'), table = element('table', 'results-table');
  table.append(element('caption', 'sr-only', t('Original laboratory results and reference intervals')));
  const head = element('thead'), header = element('tr');
  const keys = ['test_date', 'panel', 'analyte', 'value', 'unit', 'reference_low', 'reference_high', 'reference_text', 'flag', 'specimen', 'laboratory', 'method'];
  for (const title of [...keys, t('Details')]) { const th = element('th', '', t(title.replaceAll('_', ' '))); th.scope = 'col'; header.append(th); } head.append(header); table.append(head);
  const tbody = element('tbody');
  for (const row of rows) {
    const tr = element('tr'); for (const key of keys) tr.append(element('td', '', row[key] ?? t('Unknown')));
    const details = element('td'); details.append(button(t('View observation'), () => drawer.show(t('Laboratory observation'), Object.entries(row).filter(([key]) => key !== 'evidence').map(([key, value]) => [t(key.replaceAll('_', ' ')), value]), row.evidence || []), 'record-link')); tr.append(details); tbody.append(tr);
  }
  table.append(tbody); scroll.append(table); return scroll;
}
function labChart(group) {
  const figure = element('figure');
  figure.append(element('figcaption', 'small muted', t('Original numeric observations by test date; individual report intervals appear as vertical lines when both bounds are recorded. Text results have no plotted point. Exact values and all results remain in the table.')));
  const numeric = group.points.filter(row => typeof row.value === 'number' && Number.isFinite(row.value));
  if (!numeric.length) { figure.append(element('p', 'muted', t('This group contains text results only.'))); return figure; }
  const ns = 'http://www.w3.org/2000/svg', svg = document.createElementNS(ns, 'svg'); svg.setAttribute('viewBox', '0 0 640 250'); svg.setAttribute('width', '100%'); svg.setAttribute('role', 'img'); svg.setAttribute('aria-label', t('Laboratory points in ') + (group.unit ?? t('unknown unit')));
  const values = numeric.flatMap(row => [row.value, row.reference_low, row.reference_high]).filter(value => typeof value === 'number' && Number.isFinite(value));
  const low = Math.min(...values), high = Math.max(...values), dates = group.points.map(row => Date.parse(row.test_date + 'T00:00:00Z'));
  const start = Math.min(...dates), finish = Math.max(...dates);
  const x = row => finish === start ? 320 : 55 + (Date.parse(row.test_date + 'T00:00:00Z') - start) / (finish - start) * 520;
  const y = value => high === low ? 110 : 190 - (value - low) / (high - low) * 160;
  function shape(name, attrs, text) { const node = document.createElementNS(ns, name); for (const [key, value] of Object.entries(attrs)) node.setAttribute(key, String(value)); if (text) node.textContent = text; return node; }
  svg.append(shape('line', { x1: 55, y1: 200, x2: 580, y2: 200, stroke: '#84948b' }));
  for (const row of numeric) {
    if (typeof row.reference_low === 'number' && typeof row.reference_high === 'number' && row.reference_high >= row.reference_low) svg.append(shape('line', { x1: x(row), x2: x(row), y1: y(row.reference_low), y2: y(row.reference_high), stroke: '#8fc1a7', 'stroke-width': 3 }));
    const point = shape('circle', { cx: x(row), cy: y(row.value), r: 4, fill: '#32594b' }); point.append(shape('title', {}, `${row.test_date}: ${row.value} ${group.unit ?? ''}; ${t('flag ')}${row.flag ?? t('Unknown')}`)); svg.append(point);
  }
  svg.append(shape('text', { x: 5, y: 25, fill: '#3f514a', 'font-size': 12 }, String(high)), shape('text', { x: 5, y: 195, fill: '#3f514a', 'font-size': 12 }, String(low)), shape('text', { x: 55, y: 225, fill: '#3f514a', 'font-size': 12 }, new Date(start).toISOString().slice(0, 10)), shape('text', { x: 480, y: 245, fill: '#3f514a', 'font-size': 12 }, new Date(finish).toISOString().slice(0, 10)));
  figure.append(svg); return figure;
}

function refreshDelayed(delayed) {
  if (!main || !context) return;
  main.querySelector('.refresh-notice')?.remove();
  if (delayed) { const notice = element('p', 'scope-notice refresh-notice', t('Refresh is delayed. Showing the previous read; another check will use a longer interval.')); notice.setAttribute('role', 'status'); main.prepend(notice); }
}
function sourceChanged() {
  if (!context || !main) return;
  refresh.stop(); api.cancelAll(); drawer.close(); epoch += 1;
  const widget = new Widget(t('Recorded sources changed'));
  widget.render({ status: 'stale' }, { message: t('Reload this view to read current records. Previous results have been cleared.'), retry: renderPage });
  main.replaceChildren(widget.node);
}
function operationalPanel(parent, { id, title, path, filter, compact = false }) {
  const area = element('section', 'domain-list operational-list'), widget = new Widget(title, t('KG runtime metadata only. Configured does not mean running.'));
  const controls = element('form', 'domain-filters'); controls.method = 'post'; controls.action = '/';
  let select = null;
  if (filter) {
    const label = element('label', '', filter[1]); label.htmlFor = id + '-filter'; select = element('select'); select.id = label.htmlFor;
    for (const value of ['', ...filter[2]]) { const option = element('option', '', t(value) || t('All recorded states')); option.value = value; select.append(option); }
    const submit = element('button', 'button secondary', t('Apply filters')); submit.type = 'submit'; controls.append(label, select, submit); area.append(controls);
  }
  area.append(widget.node); parent.append(area);
  const generation = epoch;
  let serial = 0, index = 0, cursors = [null], applied = '';
  async function load(restart = false) {
    if (restart) { index = 0; cursors = [null]; }
    const current = ++serial;
    widget.render({ status: 'loading' }, { message: t('Reading permitted recorded metadata…') });
    const params = { limit: compact ? 5 : 25 };
    if (filter && applied) params[filter[0]] = applied;
    if (cursors[index]) params.cursor = cursors[index];
    try {
      const result = await api.get(path, params, id);
      if (generation !== epoch || current !== serial) return;
      const body = element('div'), list = element('ul', 'operational-records');
      for (const item of result.data?.items || []) {
        const li = element('li');
        if (path.endsWith('schedules')) {
          li.append(element('strong', '', item.description || item.id), element('p', 'mono', `${item.id} · Cron: ${item.cron}`),
            element('p', '', `${item.enabled ? t('Configured and enabled') : t('Configured and disabled')} · ${t('Source: KG')}`),
            element('p', 'small', `${t('Runner timezone: ')}${item.execution_timezone ?? t('Unknown')} · ${t('Next due: ')}${item.next_due ? timestamp(item.next_due, item.execution_timezone) : t('Unknown')} (${t(item.next_due_status.replaceAll('_', ' '))})`),
            element('p', 'small muted', t('Last recorded run: Unknown · Worker health: Unknown')));
        } else if (path.endsWith('jobs')) {
          li.append(element('strong', '', item.workflow), element('p', '', `${t(item.status)} · ${t('Recorded progress: ')}${item.progress}% · ${t('Source: KG')}`),
            element('p', 'small', `${t('Created: ')}${timestamp(item.created_at, context.timezone)} · ${t('Updated: ')}${timestamp(item.updated_at, context.timezone)}`),
            element('p', 'small', `${t('Started: ')}${timestamp(item.started_at, context.timezone)} · ${t('Completed: ')}${timestamp(item.completed_at, context.timezone)}`),
            element('p', 'small muted', `${locale === 'ru' ? `${t('KG workflow')} · ${t(item.status)}` : item.outcome} · ${t('Worker health: Unknown')}`));
        } else li.append(element('strong', '', locale === 'ru' ? `${t('KG notification')} · ${t(item.kind)}` : item.label), element('p', 'small', `${timestamp(item.timestamp, context.timezone)} · ${t('Source: KG')} · ${t('Informational only')}`));
        li.append(element('p', 'mono small muted', item.id)); list.append(li);
      }
      body.append(list);
      if (!compact) body.append(pagination(result.data?.page, { index: index + 1, back: index > 0 ? () => { index -= 1; load(); } : null, next: cursor => { cursors[++index] = cursor; load(); } }));
      if (compact) body.append(link('/agenda', t('Browse KG automation →'), 'inline-link'));
      if (index >= 4 && result.data?.page?.next_cursor) body.append(element('p', 'muted', t('Five-page browsing limit reached. Refine the filters.')));
      widget.render(result, { content: body, timezone: context.timezone, message: result.status === 'unavailable' ? t('This source is unavailable with the current permissions, configuration or recorded storage.') : result.status === 'empty' ? t('No permitted recorded items in this source.') : null });
    } catch (error) { if (generation === epoch && current === serial && error.name !== 'AbortError') widget.render({ status: 'error' }, { message: message(error), retry: () => load(true) }); }
  }
  select?.addEventListener('change', () => { serial += 1; api.cancel(id); widget.render({ status: 'empty' }, { message: t('Apply filters to read the selected state.') }); });
  controls.addEventListener('submit', event => { event.preventDefault(); applied = select.value; load(true); });
  if (!compact) load();
  return load;
}
function agendaPage() {
  const unavailable = new Widget(t('Calendar & reminders')); unavailable.render({ status: 'unavailable' }, { message: t('No calendar or reminder service is connected. Medication recurrence and automation cron are separate sources.') }); main.append(unavailable.node);
  main.append(element('p', 'scope-notice', t('This browser cannot run, cancel, enable or alter jobs. The external KG runner operates independently while this page is closed. Hermes jobs: Not connected. OS jobs: Not connected.')));
  operationalPanel(main, { id: 'schedules', title: t('Configured KG schedules'), path: '/api/v1/automation/schedules' });
  operationalPanel(main, { id: 'workflow-jobs', title: t('Durable workflow jobs'), path: '/api/v1/automation/jobs', filter: ['status', t('Workflow job status'), ['queued', 'running', 'succeeded', 'failed', 'cancelled']] });
  operationalPanel(main, { id: 'notifications', title: t('KG notifications'), path: '/api/v1/notifications', filter: ['kind', t('Notification kind'), ['info', 'briefing', 'opportunity', 'relationship', 'goal', 'proposal', 'reminder', 'digest', 'warning']] });
}
function homeSummary(parent, { id, title, path, params, target, label, detail }) {
  const widget = new Widget(title, t('Each source has its own update time. Recorded history may differ between views.')); parent.append(widget.node);
  const generation = epoch;
  async function load() {
    widget.render({ status: 'loading' }, { message: t('Reading this permitted source…') });
    try {
      const result = await api.get(path, params, id);
      if (generation !== epoch) return;
      const body = element('div'), list = element('ul', 'operational-records');
      for (const item of (result.data?.items || []).slice(0, 5)) {
        const li = element('li');
        if (detail) li.append(button(label(item), () => detail(item), 'record-link')); else li.append(element('span', '', label(item)));
        list.append(li);
      }
      body.append(list, link(target, t('Browse this category →'), 'inline-link'));
      widget.render(result, { content: body, timezone: context.timezone, message: result.status === 'unavailable' ? t('This recorded source is unavailable with the current permissions or data.') : result.status === 'empty' ? t('No permitted recorded items.') : null });
    } catch (error) { if (generation === epoch && error.name !== 'AbortError') widget.render({ status: 'error' }, { message: message(error), retry: load }); }
  }
  return load;
}

window.addEventListener('popstate', () => { history.replaceState({ locale }, ''); if (context) renderPage(); });
window.addEventListener('pageshow', event => { if (event.persisted) lock(t('Verify your session to continue.')); });
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && context && expiresAt && expiresAt <= Date.now()) {
    api.session().then(session => { if (!session.authenticated) lock(t('Your session expired. Sign in again to continue.')); }).catch(error => { if (error.name !== 'AbortError') lock(t('Verify your session to continue.')); });
  }
});
lock();
