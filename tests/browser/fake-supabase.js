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
      signOut: async () => ({ error: null }),
      onAuthStateChange: () => ({ data: { subscription: { unsubscribe() {} } } }),
      updateUser: async () => ok({}),
    },
    storage: {
      from: () => ({
        upload: async () => ({ error: null }),
        getPublicUrl: () => ({ data: { publicUrl: '' } }),
        createSignedUrls: async () => ok([]),
      }),
    },
    channel: () => ({ on() { return this; }, subscribe() { return this; } }),
    removeChannel: () => {},
  };
  window.supabase = { createClient: () => client };
})();
