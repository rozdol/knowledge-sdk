const READS = new Set(['/api/v1/search', '/api/v1/dashboard/availability', '/api/v1/contacts', '/api/v1/contacts/top', '/api/v1/captures', '/api/v1/activity',
  '/api/v1/finance/scopes', '/api/v1/finance/net-worth', '/api/v1/finance/positions', '/api/v1/finance/liabilities', '/api/v1/finance/transactions', '/api/v1/finance/pnl', '/api/v1/health/labs', '/api/v1/health/labs/series', '/api/v1/automation/schedules', '/api/v1/automation/jobs', '/api/v1/notifications', '/api/v1/dashboard/overview']);
export class APIError extends Error {
  constructor(code, status = 0) { super(code); this.code = code; this.status = status; }
}
export class API {
  constructor({ onExpired, onExpiry }) {
    this.onExpired = onExpired;
    this.onExpiry = onExpiry;
    this.csrf = null;
    this.controllers = new Map();
    this.generation = 0;
    this.watched = new Map();
  }
  cancel(key) { for (const name of [key, 'poll:' + key]) { this.controllers.get(name)?.abort(); this.controllers.delete(name); } this.watched.delete(key); }
  cancelAll() {
    this.generation += 1;
    this.controllers.forEach(controller => controller.abort());
    this.controllers.clear();
    this.watched.clear();
  }
  clear() { this.cancelAll(); this.csrf = null; }
  async request(path, { key = path, method = 'GET', body, signal: outside, poll = false } = {}) {
    this.cancel(key);
    const controller = new AbortController();
    const generation = this.generation;
    this.controllers.set(key, controller);
    const abort = () => controller.abort();
    outside?.addEventListener('abort', abort, { once: true });
    if (outside?.aborted) controller.abort();
    let timedOut = false;
    const timer = setTimeout(() => { timedOut = true; controller.abort(); }, (path.startsWith('/api/v1/finance/') || path.startsWith('/api/v1/health/') || path.startsWith('/api/v1/contacts') || path.startsWith('/api/v1/captures')) ? 32000 : 12000);
    const headers = { Accept: 'application/json' };
    if (poll) headers['X-Dashboard-Poll'] = '1';
    if (method === 'POST') { headers['Content-Type'] = 'application/json'; headers['X-CSRF-Token'] = this.csrf || ''; }
    try {
      const response = await fetch(path, { method, headers, body: body === undefined ? undefined : JSON.stringify(body),
        signal: controller.signal, credentials: 'same-origin', cache: 'no-store', redirect: 'error', referrerPolicy: 'no-referrer' });
      const data = await response.json();
      if (controller.signal.aborted || generation !== this.generation) throw new DOMException('Obsolete request', 'AbortError');
      if (response.status === 401 && path !== '/api/v1/session/login') {
        this.clear(); this.onExpired(); throw new APIError('authentication_required', 401);
      }
      if (!response.ok) throw new APIError(data.error?.code || 'request_failed', response.status);
      const expiry = response.headers.get('x-dashboard-session-expires-at');
      if (expiry) this.onExpiry(expiry);
      return data;
    } catch (error) {
      if (timedOut) throw new APIError('timeout');
      if (controller.signal.aborted || generation !== this.generation) throw new DOMException('Obsolete request', 'AbortError');
      throw error instanceof APIError ? error : new APIError('network_error');
    } finally {
      clearTimeout(timer);
      outside?.removeEventListener('abort', abort);
      if (this.controllers.get(key) === controller) this.controllers.delete(key);
    }
  }
  signature(result) {
    // Source versions exclude computation time and freshly issued cursors.
    return JSON.stringify([result.status, result.sources?.map(source => [source.kind, source.version]),
      result.sources?.length ? null : result.data, result.completeness?.limitations,
      result.data?.items?.filter(item => 'next_due' in item).map(item => [item.id, item.next_due, item.next_due_status])]);
  }
  async poll(signal, active) {
    const generation = this.generation;
    const entries = [...this.watched.entries()];
    let offset = 0, changed = false;
    const worker = async () => {
      while (offset < entries.length && !changed && active() && generation === this.generation) {
        const [key, watched] = entries[offset++];
        let result;
        try { result = await this.request(watched.target, { key: 'poll:' + key, poll: true, signal }); }
        catch (error) { if ([404, 409].includes(error.status) && this.watched.get(key) === watched) { changed = true; return; } throw error; }
        if (this.watched.get(key) === watched && watched.signature !== this.signature(result)) changed = true;
      }
    };
    await Promise.all([worker(), worker()]);
    return changed;
  }
  async session() {
    const session = await this.request('/api/v1/session', { key: 'session' });
    this.csrf = session.csrf_token;
    if (session.expires_at) this.onExpiry(session.expires_at);
    return session;
  }
  async login(secret) {
    const result = await this.request('/api/v1/session/login', { method: 'POST', body: { secret } });
    this.csrf = result.csrf_token;
    this.onExpiry(result.expires_at);
    return result;
  }
  async logout() { return this.request('/api/v1/session/logout', { method: 'POST', body: {} }); }
  async get(path, params, key = path) {
    if (!READS.has(path) && !/^\/api\/v1\/(?:contacts\/person_[0-9A-HJKMNP-TV-Z]{26}(?:\/relations)?|captures\/capture_[0-9A-HJKMNP-TV-Z]{26})$/.test(path)) throw new APIError('unsupported_route');
    const query = new URLSearchParams(params);
    const target = path + (query.size ? `?${query}` : '');
    const result = await this.request(target, { key });
    this.watched.delete(key);
    this.watched.set(key, { target, signature: this.signature(result) });
    if (this.watched.size > 12) this.watched.delete(this.watched.keys().next().value);
    return result;
  }
}

// One bounded read cycle per visible tab, with no session-idle extension.
export class RefreshLoop {
  constructor(api, { active, changed, delayed }) {
    this.api = api; this.active = active; this.changed = changed; this.delayed = delayed;
    this.failures = 0; this.running = false; this.generation = 0;
    document.addEventListener('visibilitychange', () => { if (document.hidden) this.pause(); else this.schedule(); });
  }
  start() { this.stop(); this.running = true; this.failures = 0; this.schedule(); }
  pause() { clearTimeout(this.timer); this.generation += 1; this.controller?.abort(); }
  stop() { this.running = false; this.pause(); }
  schedule() {
    clearTimeout(this.timer);
    if (!this.running || !this.active() || document.hidden) return;
    const delay = [30000, 60000, 120000, 300000][Math.min(this.failures, 3)];
    this.timer = setTimeout(() => this.tick(), delay * (1 + Math.random() * 0.1));
  }
  async tick() {
    if (!this.running || !this.active() || document.hidden) return;
    const generation = this.generation;
    const controller = new AbortController(); this.controller = controller;
    const graph = [...this.api.watched.values()].some(({ target }) => /^\/api\/v1\/(contacts|captures)/.test(target));
    const timer = setTimeout(() => controller.abort(), graph ? 32000 : 12000);
    try {
      const changed = await this.api.poll(controller.signal, () => this.running && this.active() && !document.hidden);
      if (generation !== this.generation || !this.running) return;
      this.failures = 0; this.delayed(false);
      if (changed) { this.stop(); this.changed(); return; }
    } catch (error) {
      if (generation !== this.generation || !this.running) return;
      if (error.name !== 'AbortError' || controller.signal.aborted) { this.failures += 1; this.delayed(true); }
    } finally {
      clearTimeout(timer); controller.abort();
      if (generation === this.generation) this.schedule();
    }
  }
}
