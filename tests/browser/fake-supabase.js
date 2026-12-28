// 테스트 전용 가짜 supabase-js: 실제 서버에 접속하지 않고, 화면 코드가 보내는 요청을 기록한다.
// window.__fakeConfig (테스트가 페이지 로드 전에 주입) 로 응답을 정한다.
(function () {
  const cfg = window.__fakeConfig || {};
  const calls = (window.__calls = []);
  const ok = (data) => ({ data, error: null });

  function respondTable(q) {
    if (cfg.table) {
      const r = cfg.table(q);
      if (r !== undefined) return r;
    }
    return ok(q.single ? null : []);
  }

  function builder(table) {
    const q = { table, op: 'select', payload: null, filters: [], single: false };
    const handler = {
      get(_t, prop) {
        if (prop === 'then') {
          return (res, rej) => {
            calls.push({ kind: 'table', ...q });
            return Promise.resolve(respondTable(q)).then(res, rej);
          };
        }
        return (...args) => {
          if (prop === 'select') { if (q.op === 'select') q.cols = args[0]; else q.returning = args[0]; }
          else if (['insert', 'update', 'upsert', 'delete'].includes(prop)) { q.op = prop; q.payload = args[0]; }
          else if (prop === 'maybeSingle' || prop === 'single') q.single = true;
          else q.filters.push([prop, ...args]);
          return proxy;
        };
      },
    };
    const proxy = new Proxy({}, handler);
    return proxy;
  }

  const client = {
    from: builder,
    rpc(fn, args) {
      calls.push({ kind: 'rpc', fn, args });
      return Promise.resolve(cfg.rpc ? cfg.rpc(fn, args) : ok(null));
    },
    functions: {
      invoke(name, opts) {
        const body = opts && opts.body;
        calls.push({ kind: 'function', name, body });
        return Promise.resolve(cfg.invoke ? cfg.invoke(name, body) : ok({}));
      },
    },
    auth: {
      getSession: async () => ({ data: { session: cfg.session || null } }),
      getUser: async () => ({ data: { user: cfg.session ? cfg.session.user : null } }),
      signUp: async (o) => { calls.push({ kind: 'signUp', email: o.email }); return ok({ user: { id: cfg.newUserId || 'new-user' } }); },
      signInWithPassword: async () => ok({}),
      signInWithOAuth: async () => ok({}),
      signOut: async () => { calls.push({ kind: 'signOut' }); cfg.session = null; (window.__authCbs || []).forEach((cb) => cb('SIGNED_OUT', null)); return { error: null }; },
      onAuthStateChange: (cb) => { (window.__authCbs = window.__authCbs || []).push(cb); return { data: { subscription: { unsubscribe() {} } } }; },
      updateUser: async () => ok({}),
    },
    storage: {
      from: (bucket) => ({
        upload: async (p, file, opts) => {
          calls.push({ kind: 'upload', bucket, path: p, contentType: opts && opts.contentType });
          if (cfg.uploadDelay) await new Promise((r) => setTimeout(r, cfg.uploadDelay));
          return { error: null };
        },
        remove: async (paths) => { calls.push({ kind: 'remove', bucket, paths }); return { data: [], error: null }; },
        getPublicUrl: () => ({ data: { publicUrl: '' } }),
        createSignedUrls: async (paths, ttl) => { calls.push({ kind: 'sign', bucket, paths, ttl }); return ok(cfg.signed ? paths.map((x) => ({ path: x, signedUrl: cfg.signed })) : []); },
      }),
    },
    // 실시간 구독 흉내: 테스트가 window.__rtEmit(row) 로 새 메시지를 밀어 넣거나 __rtStatus('CHANNEL_ERROR') 로 끊김을 만든다
    channel: (name) => {
      const ch = { name, handlers: [], statusCb: null,
        on(evt, filter, cb) { this.handlers.push({ evt, filter, cb }); return this; },
        subscribe(cb) { this.statusCb = cb; calls.push({ kind: 'subscribe', name, filter: this.handlers[0] && this.handlers[0].filter });
          setTimeout(() => cb && cb('SUBSCRIBED'), 0); return this; } };
      window.__rtChannels = (window.__rtChannels || []).concat([ch]);
      window.__rtEmit = (row) => { const c = window.__rtChannels[window.__rtChannels.length - 1]; c.handlers.forEach((h) => h.cb({ new: row })); };
      window.__rtStatus = (st) => { const c = window.__rtChannels[window.__rtChannels.length - 1]; c.statusCb && c.statusCb(st); };
      return ch;
    },
    removeChannel: (ch) => { calls.push({ kind: 'removeChannel', name: ch && ch.name }); },
  };
  window.supabase = { createClient: () => client };
})();
