'use strict';
(function () {
  const grid = document.getElementById('grid');
  const toast = document.getElementById('toast');
  const offline = document.getElementById('offline');
  const status = document.getElementById('status');
  const statusText = document.getElementById('statusText');
  let config = null;
  let configText = '';
  let online = null;
  let toastTimer = 0;
  let wakeLock = null;
  let pageIndex = 0;
  try { pageIndex = parseInt(localStorage.getItem('deckPage') || '0', 10) || 0; } catch (e) { /* 저장 불가 시 무시 */ }
  const hashPage = /page=(\d+)/.exec(location.hash);
  if (hashPage) pageIndex = parseInt(hashPage[1], 10) - 1;
  const tabs = document.getElementById('tabs');

  function currentPage() {
    const pages = (config && Array.isArray(config.pages)) ? config.pages : [];
    if (pageIndex >= pages.length) pageIndex = 0;
    return pages[pageIndex] || { buttons: [], columns: config && config.columns };
  }
  function renderTabs() {
    const pages = (config && config.pages) || [];
    tabs.textContent = '';
    document.body.classList.toggle('has-tabs', pages.length > 1);
    tabs.hidden = pages.length <= 1;
    pages.forEach((pg, i) => {
      const t = document.createElement('button');
      t.type = 'button';
      t.className = 'tab' + (i === pageIndex ? ' on' : '');
      t.textContent = pg.name || ('화면 ' + (i + 1));
      t.addEventListener('click', () => {
        pageIndex = i;
        try { localStorage.setItem('deckPage', String(i)); } catch (e) { /* 무시 */ }
        render();
      });
      tabs.appendChild(t);
    });
  }

  function showToast(text, isError) {
    toast.textContent = text;
    toast.classList.toggle('error', !!isError);
    toast.hidden = false;
    clearTimeout(toastTimer);
    const ms = Math.max(isError ? 5000 : 2500, Math.min(9000, text.length * 110));
    toastTimer = setTimeout(() => { toast.hidden = true; }, ms);
  }

  function setOnline(value, detail) {
    if (online !== value) {
      online = value;
      offline.hidden = value;
      status.classList.toggle('on', value);
      status.classList.toggle('off', !value);
      if (value) loadButtons();
    }
    statusText.textContent = value ? (detail || '연결됨') : '연결 끊김';
  }

  async function request(url, options) {
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), 6000);
    try {
      const res = await fetch(url, Object.assign({ cache: 'no-store', signal: ctrl.signal }, options || {}));
      const data = await res.json().catch(() => ({}));
      if (!res.ok) throw Object.assign(new Error('http ' + res.status), { data: data, http: true });
      return data;
    } finally { clearTimeout(timer); }
  }

  function columnsFor(count) {
    const base = Math.max(1, Math.min(6, currentPage().columns || (config && config.columns) || 4));
    const portrait = window.innerHeight > window.innerWidth;
    const cols = portrait ? Math.max(2, base - 1) : base;
    return Math.min(cols, Math.max(1, count));
  }

  function render() {
    if (!config) return;
    document.getElementById('title').textContent = config.title || '버튼판';
    document.title = config.title || '버튼판';
    renderTabs();
    const page = currentPage();
    const buttons = Array.isArray(page.buttons) ? page.buttons : [];
    grid.style.setProperty('--cols', columnsFor(buttons.length));
    grid.textContent = '';
    if (!buttons.length) {
      const p = document.createElement('p');
      p.className = 'empty';
      p.textContent = '등록된 버튼이 없어요. 컴퓨터의 buttons.json 에 버튼을 추가해 주세요.';
      grid.appendChild(p);
      return;
    }
    for (const b of buttons) {
      const el = document.createElement('button');
      el.className = 'btn';
      el.type = 'button';
      el.style.setProperty('--accent', b.color || '#2463d1');
      el.setAttribute('aria-label', b.name);

      const icon = document.createElement('div');
      icon.className = 'icon';
      icon.style.background = b.color || '#2463d1';
      if (b.image) {
        icon.classList.add('img');
        const img = document.createElement('img');
        img.src = '/' + String(b.image).replace(/^\/+/, '');
        img.alt = '';
        icon.appendChild(img);
      } else {
        const text = b.icon || (b.name || '?').slice(0, 1);
        if (/\p{Extended_Pictographic}/u.test(text)) icon.classList.add('emoji');
        icon.textContent = text;
      }
      const label = document.createElement('div');
      label.className = 'label';
      label.textContent = b.name;

      el.append(icon, label);
      if (b.hint) {
        const hint = document.createElement('div');
        hint.className = 'hint';
        hint.textContent = b.hint;
        el.appendChild(hint);
      }
      el.addEventListener('click', () => { if (b.kind === 'status') { keepAwake(); openPanel(); } else press(b, el); });
      grid.appendChild(el);
    }
  }

  async function loadButtons() {
    try {
      const data = await request('/api/buttons');
      const text = JSON.stringify(data);
      if (text !== configText) { configText = text; config = data; render(); }
    } catch (e) {
      if (e.http) showToast((e.data && e.data.message) || '버튼 목록을 불러오지 못했어요.', true);
    }
  }

  async function press(b, el) {
    keepAwake();
    if (el.classList.contains('busy')) return;
    el.classList.add('busy');
    if (b.kind !== 'keys') showToast(b.name + ' 여는 중…');
    try {
      const data = await request('/api/press', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Deck': '1' },
        body: JSON.stringify({ id: b.id })
      });
      showToast(data.message || '완료', !data.ok);
      if (b.kind === 'keys' && data.ok) setTimeout(() => el.classList.remove('busy'), 250);
      setOnline(true);
    } catch (e) {
      if (e.http) showToast((e.data && e.data.message) || '실행하지 못했어요.', true);
      else { setOnline(false); }
    } finally {
      setTimeout(() => el.classList.remove('busy'), b.kind === 'keys' ? 300 : 1200);
    }
  }

  let lastNotice = null;
  async function checkStatus() {
    try {
      const data = await request('/api/status');
      setOnline(true);
      const n = data.notice;
      if (n && n.id != null) {
        if (lastNotice !== null && n.id !== lastNotice) showToast(n.text, !n.ok);
        lastNotice = n.id;
      } else if (lastNotice === null) lastNotice = 0;
    } catch (e) {
      setOnline(false);
    }
  }

  // ------------------------------------------------------------ 컴퓨터 상태
  const chips = document.getElementById('chips');
  const panel = document.getElementById('panel');
  const GB = 1024 * 1024 * 1024;
  let panelOpen = false;

  const gb = n => (n >= 100 * GB ? Math.round(n / GB) + 'GB' : n >= GB ? (n / GB).toFixed(1) + 'GB' : Math.round(n / 1048576) + 'MB');
  const lvl = (v, warn, bad) => (v == null ? '' : v >= bad ? 'bad' : v >= warn ? 'warn' : '');
  function diskLevel(d) {
    const pct = d.free / d.total * 100;
    if (d.free < 5 * GB || pct < 5) return 'bad';
    if (d.free < 15 * GB || pct < 10) return 'warn';
    return '';
  }
  const memPct = st => (st.memTotal ? Math.round(st.memUsed / st.memTotal * 100) : null);
  function uptimeText(sec) {
    if (sec == null) return '—';
    const d = Math.floor(sec / 86400), h = Math.floor(sec % 86400 / 3600), m = Math.floor(sec % 3600 / 60);
    return d ? d + '일 ' + h + '시간' : h ? h + '시간 ' + m + '분' : m + '분';
  }
  function summaryOf(st) {
    const msgs = [];
    let worst = 'good';
    const add = (level, text) => { msgs.push(text); if (level === 'bad' || worst === 'good') worst = level; };
    for (const d of st.disks || []) {
      const l = diskLevel(d);
      if (l) add(l, d.name + ' 드라이브 공간이 ' + (l === 'bad' ? '거의 없어요' : '부족해요') + '(남은 공간 ' + gb(d.free) + '). 필요 없는 파일을 정리해 주세요.');
    }
    const mp = memPct(st);
    if (mp >= 90) add('bad', '메모리가 거의 찼어요. 쓰지 않는 프로그램을 닫아 주세요.');
    else if (mp >= 80) add('warn', '메모리를 많이 쓰고 있어요. 쓰지 않는 프로그램을 닫으면 빨라져요.');
    if (st.cpu >= 90) add('bad', '컴퓨터가 아주 바빠요. 잠시 기다려 주세요.');
    else if (st.cpu >= 70) add('warn', '컴퓨터가 조금 바빠요.');
    if (st.uptime >= 7 * 86400) add('warn', '컴퓨터를 ' + Math.floor(st.uptime / 86400) + '일 동안 껐다 켜지 않았어요. 한 번 다시 시작하면 좋아요.');
    if (st.battery && st.battery.percent <= 20 && !st.battery.charging) add('bad', '배터리가 ' + st.battery.percent + '% 남았어요. 충전기를 연결해 주세요.');
    if (!msgs.length) msgs.push('컴퓨터 상태가 좋아요 👍');
    return { level: worst, text: msgs.join(' ') };
  }
  function renderChips(st) {
    if (!config || config.showStatusBar === false || !st) { chips.hidden = true; return; }
    const items = [];
    if (st.cpu != null) items.push(['CPU ' + st.cpu + '%', lvl(st.cpu, 70, 90)]);
    const mp = memPct(st);
    if (mp != null) items.push(['메모리 ' + mp + '%', lvl(mp, 80, 90)]);
    const sys = (st.disks || [])[0];
    if (sys) items.push([sys.name + ' ' + gb(sys.free) + ' 남음', diskLevel(sys)]);
    chips.textContent = '';
    for (const [text, cls] of items) {
      const c = document.createElement('span');
      c.className = 'chip ' + cls;
      c.textContent = text;
      chips.appendChild(c);
    }
    chips.hidden = !items.length;
  }
  function meter(label, pct, num, sub, cls) {
    const wrap = document.createElement('div');
    const top = document.createElement('div');
    top.className = 'meter-top';
    const l = document.createElement('span'); l.textContent = label;
    const r = document.createElement('span');
    const n = document.createElement('span'); n.className = 'num'; n.textContent = num;
    r.appendChild(n);
    if (sub) { const sb = document.createElement('span'); sb.className = 'sub'; sb.textContent = sub; r.appendChild(sb); }
    top.append(l, r);
    const bar = document.createElement('div'); bar.className = 'bar ' + (cls || '');
    const fill = document.createElement('i'); fill.style.width = Math.max(0, Math.min(100, pct || 0)) + '%';
    bar.appendChild(fill);
    wrap.append(top, bar);
    return wrap;
  }
  function renderPanel(st, top) {
    if (!st) return;
    const sum = summaryOf(st);
    const box = document.getElementById('summary');
    box.className = 'summary ' + sum.level;
    box.textContent = sum.text;

    const meters = document.getElementById('meters');
    meters.textContent = '';
    meters.appendChild(meter('CPU (일하는 양)', st.cpu, st.cpu == null ? '측정 중' : st.cpu + '%', '', lvl(st.cpu, 70, 90)));
    const mp = memPct(st);
    meters.appendChild(meter('메모리', mp, mp == null ? '—' : mp + '%',
      st.memTotal ? gb(st.memUsed) + ' / ' + gb(st.memTotal) : '', lvl(mp, 80, 90)));
    for (const d of st.disks || []) {
      const used = Math.round((d.total - d.free) / d.total * 100);
      meters.appendChild(meter(d.name + ' 드라이브', used, gb(d.free) + ' 남음', '전체 ' + gb(d.total), diskLevel(d)));
    }

    const facts = document.getElementById('facts');
    facts.textContent = '';
    const fact = (k, v) => { const sp = document.createElement('span'); const b = document.createElement('b'); b.textContent = v; sp.append(k + ' ', b); facts.appendChild(sp); };
    fact('켜진 지', uptimeText(st.uptime));
    if (st.battery) fact('배터리', st.battery.percent + '%' + (st.battery.charging ? ' (충전 중)' : ''));
    if (st.computer) fact('컴퓨터 이름', st.computer);
    fact('확인 시각', st.time);

    if (top) {
      const list = document.getElementById('topList');
      list.textContent = '';
      for (const t of top) {
        const li = document.createElement('li');
        const sp = document.createElement('span'); sp.textContent = gb(t.bytes);
        li.append(t.name, sp);
        list.appendChild(li);
      }
      if (!top.length) list.innerHTML = '<li class="muted">정보 없음</li>';
    }
  }
  async function loadStats() {
    if (!online && online !== null) return;
    if (!panelOpen && (!config || config.showStatusBar === false)) return;
    try {
      const data = await request('/api/stats' + (panelOpen ? '?detail=1' : ''));
      renderChips(data.stats);
      if (panelOpen) renderPanel(data.stats, data.top);
    } catch (e) { /* 연결 확인은 checkStatus 가 맡음 */ }
  }
  function openPanel() { panelOpen = true; panel.hidden = false; loadStats(); }
  function closePanel() { panelOpen = false; panel.hidden = true; }
  chips.addEventListener('click', openPanel);
  document.getElementById('panelClose').addEventListener('click', closePanel);
  panel.addEventListener('click', e => { if (e.target === panel) closePanel(); });
  setInterval(loadStats, 3000);

  async function keepAwake() {
    try {
      if ('wakeLock' in navigator && !wakeLock && document.visibilityState === 'visible') {
        wakeLock = await navigator.wakeLock.request('screen');
        wakeLock.addEventListener('release', () => { wakeLock = null; });
      }
    } catch (e) { /* 지원하지 않으면 무시 */ }
  }

  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') { checkStatus(); loadButtons(); keepAwake(); }
  });
  document.addEventListener('contextmenu', e => e.preventDefault());
  let resizeTimer = 0;
  window.addEventListener('resize', () => { clearTimeout(resizeTimer); resizeTimer = setTimeout(render, 150); });

  loadButtons().then(checkStatus).then(() => { if (location.hash === '#status') openPanel(); else loadStats(); });
  setInterval(checkStatus, 2000);
  setInterval(loadButtons, 20000);
  keepAwake();
})();
