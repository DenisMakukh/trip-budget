import { TG_BOT } from './config.js';
import { rpc, track, flushQueue, ApiError, newId, sessionId, SIMULATE_FAIL } from './api.js';
import {
  CATEGORIES, CURRENCIES, DEFAULT_RATES, BASE, fmt, parseNum, toBase, round2,
  computeBalances, settle, planVsFact, validateExpense, validatePayment, validateTrip,
  debtInCurrency, paymentBase,
} from './calc.js';

const app = document.getElementById('app');
const state = { token: null, data: null, showSettlement: false, reqId: null, payReqId: null, tg: null, tgChat: null };

// ---------- утилиты интерфейса -------------------------------------------

const h = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

function plural(n, one, few, many) {
  const m10 = n % 10, m100 = n % 100;
  const w = m10 === 1 && m100 !== 11 ? one : m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14) ? few : many;
  return `${n} ${w}`;
}
const CAT_ICONS = { housing: '🏨', food: '🍽️', transport: '🚕', fun: '🎟️', other: '🛍️' };
const AV_COLORS = ['#0a84ff', '#ff9f0a', '#30d158', '#bf5af2', '#ff375f', '#64d2ff', '#5e5ce6', '#ffd60a'];
function avatar(id, name) {
  const ids = state.data.participants.map((p) => p.id);
  const color = AV_COLORS[Math.max(0, ids.indexOf(id)) % AV_COLORS.length];
  return `<span class="avatar" style="background:${color}" aria-hidden="true">${h((name[id] || '?').slice(0, 1).toUpperCase())}</span>`;
}

function toast(msg, kind = 'ok') {
  const box = document.getElementById('toasts');
  const el = document.createElement('div');
  el.className = `toast toast-${kind}`;
  el.setAttribute('role', kind === 'error' ? 'alert' : 'status');
  el.textContent = msg;
  box.appendChild(el);
  setTimeout(() => el.classList.add('hide'), 3800);
  setTimeout(() => el.remove(), 4300);
}

function confirmDialog(text, okLabel = 'Подтвердить', danger = false) {
  return new Promise((resolve) => {
    const wrap = document.createElement('div');
    wrap.className = 'modal-wrap';
    wrap.innerHTML = `
      <div class="modal" role="dialog" aria-modal="true" aria-labelledby="cd-text">
        <p id="cd-text">${h(text)}</p>
        <div class="row-end">
          <button type="button" class="btn btn-ghost" data-act="no">Отмена</button>
          <button type="button" class="btn ${danger ? 'btn-danger' : 'btn-primary'}" data-act="yes">${h(okLabel)}</button>
        </div>
      </div>`;
    const close = (v) => { wrap.remove(); document.removeEventListener('keydown', onKey); resolve(v); };
    const onKey = (e) => { if (e.key === 'Escape') close(false); };
    wrap.addEventListener('click', (e) => {
      if (e.target === wrap) close(false);
      const act = e.target.closest('[data-act]')?.dataset.act;
      if (act) close(act === 'yes');
    });
    document.addEventListener('keydown', onKey);
    document.body.appendChild(wrap);
    wrap.querySelector('[data-act="yes"]').focus();
  });
}

function setErrors(form, errors) {
  form.querySelectorAll('.field-error').forEach((el) => { el.textContent = ''; });
  form.querySelectorAll('[aria-invalid]').forEach((el) => el.removeAttribute('aria-invalid'));
  for (const [k, msg] of Object.entries(errors)) {
    const slot = form.querySelector(`[data-err="${k}"]`);
    if (slot) slot.textContent = msg;
    const input = form.querySelector(`[name="${k}"]`);
    if (input) input.setAttribute('aria-invalid', 'true');
  }
  const first = form.querySelector('[aria-invalid="true"]');
  if (first) first.focus();
}

function formError(form, msg) {
  const box = form.querySelector('.form-error');
  if (box) { box.textContent = msg || ''; box.hidden = !msg; }
}

async function withBusy(btn, label, fn) {
  if (btn.disabled) return;
  const old = btn.textContent;
  btn.disabled = true;
  btn.textContent = label;
  try { return await fn(); } finally { btn.disabled = false; btn.textContent = old; }
}

// ---------- недавние поездки (только ссылки, сами данные — в базе) ---------

function recent() { try { return JSON.parse(localStorage.getItem('tb_recent') || '[]'); } catch { return []; } }
function remember(token, trip, role) {
  const list = recent().filter((r) => r.token !== token);
  list.unshift({ token, name: trip.name, role, demo: trip.is_demo });
  try { localStorage.setItem('tb_recent', JSON.stringify(list.slice(0, 8))); } catch { /* ignore */ }
}

// без location.search: служебные параметры вроде ?simulateFail не должны попадать в ссылку для друзей
const tripUrl = (token) => `${location.origin}${location.pathname}#/t/${token}`;

// ---------- роутинг -------------------------------------------------------

function route() {
  const m = location.hash.match(/^#\/t\/([^/?#]+)$/);
  if (m) openTrip(decodeURIComponent(m[1]));
  else renderHome();
}
window.addEventListener('hashchange', route);

// ---------- главная --------------------------------------------------------

function renderHome() {
  state.token = null; state.data = null;
  document.title = 'Бюджет поездки';
  const rec = recent();
  app.innerHTML = `
    <section class="hero">
      <p class="eyebrow">Для поездок с друзьями</p>
      <h1>Один бюджет.<br><span class="grad">Любая валюта.</span></h1>
      <p class="lead">Задайте план по категориям, вносите траты в сумах, лирах, евро, рублях или долларах и получите один честный итог: кто кому сколько должен. Даже если за отель платил кто-то один.</p>
      <div class="hero-cta">
        <button class="btn btn-primary" id="go-new" type="button">Создать поездку</button>
        <button class="btn btn-ghost" id="demo-btn" type="button">Посмотреть пример</button>
      </div>
    </section>

    <section class="features" aria-label="Возможности">
      <div class="feature"><div class="ico">💱</div><h3>Пять валют, один итог</h3><p>Каждая трата хранится в валюте оплаты и по курсу на момент покупки, а долги считаются в USD.</p></div>
      <div class="feature"><div class="ico">🧾</div><h3>Один платит за всех</h3><p>Отметьте, на кого делить: на всех или только на тех, кто участвовал.</p></div>
      <div class="feature"><div class="ico">🎯</div><h3>План и факт</h3><p>Видно, сколько осталось по жилью, еде и транспорту и где уже перерасход.</p></div>
    </section>

    <section class="card" id="new-trip">
      <h2>Новая поездка</h2>
      <p class="card-sub">Ссылкой на поездку можно поделиться с друзьями: данные хранятся в облаке, не на телефоне.</p>
      <form id="trip-form" novalidate>
        <label>Название
          <input name="name" maxlength="80" placeholder="Например: Стамбул, январь" autocomplete="off">
          <span class="field-error" data-err="name"></span>
        </label>
        <label>Участники — по одному в строке или через запятую
          <textarea name="participants" rows="3" placeholder="Денис&#10;Артём&#10;Алёна"></textarea>
          <span class="field-error" data-err="participants"></span>
        </label>
        <fieldset>
          <legend>План бюджета на всю группу, USD <span class="muted">(можно заполнить позже)</span></legend>
          <div class="grid-plan">
            ${Object.entries(CATEGORIES).map(([k, l]) => `
              <label>${l}
                <input name="plan_${k}" inputmode="decimal" placeholder="0">
                <span class="field-error" data-err="plan_${k}"></span>
              </label>`).join('')}
          </div>
        </fieldset>
        <label class="check"><input type="checkbox" name="is_demo"> Учебная (тестовая) запись — не попадёт в фактические метрики</label>
        <p class="form-error" role="alert" hidden></p>
        <button class="btn btn-primary btn-block-sm" type="submit">Создать поездку</button>
      </form>
    </section>

    ${rec.length ? `
    <section class="card">
      <h2>Недавние поездки</h2>
      <p class="card-sub">Ссылки на этом устройстве. Сами данные лежат в базе.</p>
      <ul class="recent">
        ${rec.map((r) => `<li><a href="#/t/${h(r.token)}">${h(r.name)}</a>
          ${r.demo ? '<span class="badge badge-demo">учебная</span>' : ''}
          ${r.role === 'view' ? '<span class="badge">просмотр</span>' : ''}</li>`).join('')}
      </ul>
    </section>` : ''}
  `;

  const form = document.getElementById('trip-form');
  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const fd = new FormData(form);
    const plan = Object.fromEntries(Object.keys(CATEGORIES).map((k) => [k, fd.get(`plan_${k}`)]));
    const { errors, value } = validateTrip({ name: fd.get('name'), participants: fd.get('participants'), plan });
    setErrors(form, errors);
    formError(form, '');
    if (Object.keys(errors).length) {
      track('validation_error', null, { form: 'trip', fields: Object.keys(errors) });
      return;
    }
    const btn = form.querySelector('button[type="submit"]');
    await withBusy(btn, 'Создаём…', async () => {
      try {
        const res = await rpc('create_trip', {
          p_name: value.name, p_participants: value.participants, p_plan: value.plan,
          p_is_demo: fd.get('is_demo') === 'on', p_session: sessionId(),
        }, { mutation: true });
        toast('Поездка создана. Сохраните ссылку — по ней поездку можно открыть с любого устройства.');
        location.hash = `#/t/${res.edit_token}`;
      } catch (err) {
        formError(form, err.message);
      }
    });
  });

  document.getElementById('demo-btn').addEventListener('click', (e) => withBusy(e.currentTarget, 'Создаём пример…', createDemo));
  document.getElementById('go-new').addEventListener('click', () => {
    document.getElementById('new-trip').scrollIntoView({ behavior: 'smooth', block: 'start' });
    setTimeout(() => form.querySelector('[name="name"]').focus({ preventScroll: true }), 400);
  });
}

async function createDemo() {
  try {
    const t = await rpc('create_trip', {
      p_name: 'Стамбул: 4 друга, 3 дня (учебный пример)',
      p_participants: ['Денис', 'Артём', 'Алёна', 'Татьяна'],
      p_plan: { housing: 450, food: 250, transport: 120, fun: 200, other: 50 },
      p_is_demo: true, p_session: sessionId(),
    }, { mutation: true });
    const trip = await rpc('get_trip', { p_token: t.edit_token });
    const id = Object.fromEntries(trip.participants.map((p) => [p.name, p.id]));
    const all = trip.participants.map((p) => p.id);
    const items = [
      ['Отель в Султанахмете, 3 ночи', 'housing', 18000, 'TRY', 42, 'Денис', all],
      ['Такси до аэропорта Ташкента', 'transport', 150000, 'UZS', 12000, 'Артём', all],
      ['Трансфер из аэропорта IST', 'transport', 1800, 'TRY', 42, 'Артём', all],
      ['Ужин в Кадыкёе', 'food', 2400, 'TRY', 42, 'Алёна', all],
      ['Круиз по Босфору (Артём не поехал)', 'fun', 120, 'EUR', 0.87, 'Татьяна', [id['Денис'], id['Алёна'], id['Татьяна']]],
      ['Сувениры, оплата российской картой', 'other', 3000, 'RUB', 80, 'Алёна', [id['Алёна'], id['Татьяна']]],
      ['eSIM на всех', 'other', 40, 'USD', 1, 'Денис', all],
    ];
    for (const [title, cat, amount, cur, rate, payer, split] of items) {
      await rpc('add_expense', {
        p_token: t.edit_token, p_request_id: newId(), p_title: title, p_category: cat,
        p_amount: amount, p_currency: cur, p_rate: rate, p_paid_by: id[payer], p_split: split, p_session: sessionId(),
      }, { mutation: true });
    }
    toast('Учебная поездка создана');
    location.hash = `#/t/${t.edit_token}`;
  } catch (err) {
    toast(err.message, 'error');
  }
}

// ---------- поездка --------------------------------------------------------

async function openTrip(token, { silent = false } = {}) {
  const isNew = state.token !== token;
  state.token = token;
  if (isNew) { state.showSettlement = false; state.reqId = null; state.payReqId = null; state.tg = null; state.tgChat = null; }
  if (!silent) app.innerHTML = '<div class="loading"><div class="spinner"></div>Загружаем поездку…</div>';
  try {
    state.data = await rpc('get_trip', { p_token: token });
    state.data.payments ||= []; // старая схема без таблицы payments
  } catch (err) {
    app.innerHTML = `
      <section class="card empty">
        <h2>Не получилось открыть поездку</h2>
        <p>${h(err.message)}</p>
        <a class="btn btn-primary" href="#/">На главную</a>
      </section>`;
    return;
  }
  remember(token, state.data.trip, state.data.role);
  if (isNew) track('trip_opened', token, { role: state.data.role });
  renderTrip();
}

function renderTrip() {
  const { trip, participants, plan, expenses, payments, role } = state.data;
  const canEdit = role === 'edit';
  const name = Object.fromEntries(participants.map((p) => [p.id, p.name]));
  const pvf = planVsFact(plan, expenses);
  const currencies = new Set(expenses.map((e) => e.currency));
  document.title = `${trip.name} — бюджет поездки`;

  app.innerHTML = `
    <nav class="crumbs"><a href="#/">← Все поездки</a></nav>
    <header class="trip-head">
      <h1>${h(trip.name)}</h1>
      <div class="badges">
        ${trip.is_demo ? '<span class="badge badge-demo">учебная запись</span>' : ''}
        <span class="badge ${canEdit ? 'badge-edit' : ''}">${canEdit ? 'можно редактировать' : 'только просмотр'}</span>
        <span class="badge">${plural(participants.length, 'участник', 'участника', 'участников')} · итог в ${BASE}</span>
      </div>
    </header>

    ${SIMULATE_FAIL ? '<p class="notice notice-warn">Включён режим проверки: все сохранения будут завершаться ошибкой (параметр ?simulateFail).</p>' : ''}

    <section class="stats">
      <div class="stat"><span>Потрачено</span><b>${fmt(pvf.fact)}</b></div>
      <div class="stat"><span>План</span><b>${pvf.planned ? fmt(pvf.planned) : '—'}</b></div>
      <div class="stat ${pvf.planned && pvf.left < 0 ? 'stat-bad' : pvf.planned ? 'stat-good' : ''}"><span>${pvf.left < 0 ? 'Перерасход' : 'Осталось'}</span><b>${pvf.planned ? fmt(Math.abs(pvf.left)) : '—'}</b></div>
      <div class="stat"><span>Валют в расходах</span><b>${currencies.size || '—'}</b></div>
    </section>

    <section class="card">
      <div class="row-between"><h2>План и факт по категориям</h2>
        ${canEdit ? '<button class="btn btn-ghost btn-sm" id="edit-plan" type="button">Изменить план</button>' : ''}</div>
      <div class="pvf">
        ${pvf.rows.map((r) => {
          const pct = r.planned ? Math.min(100, Math.round((r.fact / r.planned) * 100)) : (r.fact ? 100 : 0);
          return `<div class="pvf-row ${r.over ? 'over' : ''}">
            <div class="pvf-top"><span>${r.label}</span>
              <span>${fmt(r.fact)} <span class="muted">из ${r.planned ? fmt(r.planned) : 'плана нет'}</span></span></div>
            <div class="bar" role="img" aria-label="${r.label}: потрачено ${pct}% плана"><i style="width:${pct}%"></i></div>
            ${r.over ? `<div class="pvf-note">Перерасход ${fmt(r.fact - r.planned)}</div>` : (r.planned ? `<div class="pvf-note muted">Осталось ${fmt(r.left)}</div>` : '')}
          </div>`;
        }).join('')}
      </div>
      <form id="plan-form" class="plan-edit" hidden novalidate>
        <div class="grid-plan">
          ${Object.entries(CATEGORIES).map(([k, l]) => `
            <label>${l}, USD<input name="plan_${k}" inputmode="decimal" value="${plan[k] ?? ''}" placeholder="0">
            <span class="field-error" data-err="plan_${k}"></span></label>`).join('')}
        </div>
        <p class="form-error" role="alert" hidden></p>
        <div class="row-end"><button type="button" class="btn btn-ghost" id="plan-cancel">Отмена</button>
          <button type="submit" class="btn btn-primary">Сохранить план</button></div>
      </form>
    </section>

    ${canEdit ? expenseFormHtml(participants) : `
      <section class="card notice">По этой ссылке можно только смотреть. Расходы добавляет тот, у кого ссылка на редактирование.</section>`}

    <section class="card">
      <div class="row-between"><h2>Расходы <span class="muted">(${expenses.length})</span></h2></div>
      ${expenses.length ? `<ul class="expenses">
        ${expenses.map((e) => {
          const all = e.split_among.length === participants.length;
          return `<li>
            <div class="cat-ico" aria-hidden="true">${CAT_ICONS[e.category]}</div>
            <div class="exp-main">
              <b>${h(e.title)}</b>
              <span class="sub">Платил(а) ${h(name[e.paid_by] || '?')} ·
                ${all ? '<span class="tag">за всех</span>' : `делим на ${e.split_among.map((id) => h(name[id] || '?')).join(', ')}`}</span>
            </div>
            <div class="exp-sum">
              <b>${fmt(e.amount, e.currency)}</b>
              ${e.currency !== BASE ? `<span>≈ ${fmt(e.amount_base)} · курс ${new Intl.NumberFormat('ru-RU', { maximumFractionDigits: 6 }).format(Number(e.rate_to_base))}</span>` : ''}
            </div>
            ${canEdit ? `<button class="icon-btn" data-del="${e.id}" type="button" aria-label="Удалить расход ${h(e.title)}">✕</button>` : ''}
          </li>`;
        }).join('')}
      </ul>` : '<p class="empty-note">Пока нет расходов. Добавьте первый — например, жильё, оплаченное кем-то за всех.</p>'}
    </section>

    <section class="card">
      <div class="row-between"><h2>Кто кому сколько должен</h2>
        <button class="btn btn-primary btn-sm" id="settle-btn" type="button" ${expenses.length ? '' : 'disabled'}>
          ${state.showSettlement ? 'Пересчитать' : 'Рассчитать долги'}</button></div>
      <div id="settlement">${state.showSettlement ? settlementHtml(participants, expenses, payments, name, canEdit) : '<p class="muted">Итог считается в USD по всем валютам сразу. Уже сделанные переводы между участниками вычитаются из долгов.</p>'}</div>
      ${canEdit ? `<div id="tg-box" class="tg-box" ${state.showSettlement ? '' : 'hidden'}></div>` : ''}
    </section>

    ${(canEdit && expenses.length) || payments.length ? paymentsHtml(participants, payments, name, canEdit) : ''}

    ${canEdit ? `
    <section class="card">
      <h2>Ссылки на поездку</h2>
      <label>Редактирование — только для участников
        <div class="copy-row"><input readonly value="${h(tripUrl(trip.edit_token))}"><button class="btn btn-ghost btn-sm" data-copy type="button">Копировать</button></div></label>
      <label>Только просмотр — можно отправить кому угодно
        <div class="copy-row"><input readonly value="${h(tripUrl(trip.view_token))}"><button class="btn btn-ghost btn-sm" data-copy type="button">Копировать</button></div></label>
    </section>` : ''}
  `;

  bindTrip();
}

function expenseFormHtml(participants) {
  return `
    <section class="card">
      <h2>Добавить расход</h2>
      <form id="exp-form" novalidate>
        <label>За что платили
          <input name="title" maxlength="80" placeholder="Отель, ужин, такси…" autocomplete="off">
          <span class="field-error" data-err="title"></span></label>
        <div class="grid-2">
          <label>Категория
            <select name="category"><option value="">— выберите —</option>
              ${Object.entries(CATEGORIES).map(([k, l]) => `<option value="${k}">${l}</option>`).join('')}</select>
            <span class="field-error" data-err="category"></span></label>
          <label>Кто платил
            <select name="paid_by"><option value="">— выберите —</option>
              ${participants.map((p) => `<option value="${p.id}">${h(p.name)}</option>`).join('')}</select>
            <span class="field-error" data-err="paid_by"></span></label>
        </div>
        <div class="grid-3">
          <label>Сумма
            <input name="amount" inputmode="decimal" placeholder="0">
            <span class="field-error" data-err="amount"></span></label>
          <label>Валюта
            <select name="currency">${CURRENCIES.map((c) => `<option ${c === BASE ? 'selected' : ''}>${c}</option>`).join('')}</select>
            <span class="field-error" data-err="currency"></span></label>
          <label class="rate-field" hidden>Курс: за 1 USD
            <input name="rate" inputmode="decimal">
            <span class="field-error" data-err="rate"></span></label>
        </div>
        <fieldset>
          <legend>На кого делим <button type="button" class="link" id="split-all">отметить всех</button></legend>
          <div class="chips">
            ${participants.map((p) => `<label class="chip"><input type="checkbox" name="split" value="${p.id}" checked> ${h(p.name)}</label>`).join('')}
          </div>
          <span class="field-error" data-err="split"></span>
        </fieldset>
        <p class="preview muted" aria-live="polite"></p>
        <p class="form-error" role="alert" hidden></p>
        <button class="btn btn-primary btn-block-sm" type="submit">Добавить расход</button>
      </form>
    </section>`;
}

function settlementHtml(participants, expenses, payments, name, canEdit) {
  const bal = computeBalances(participants, expenses, payments);
  const tr = settle(bal);
  const cur = [...new Set(expenses.map((e) => e.currency))];
  return `
    <p class="settle-note">Учтено расходов: ${expenses.length}, валют: ${cur.length} (${cur.join(', ')})${payments.length ? `, уже сделанных переводов: ${payments.length}` : ''}. Всё пересчитано в USD по курсу на момент оплаты. Переводов осталось: ${tr.length}.</p>
    ${tr.length ? `<ol class="transfers">${tr.map((t) => `<li><span class="who">${avatar(t.from, name)}${h(name[t.from])}</span>
        <span class="arrow" aria-label="платит">→</span><span class="who">${avatar(t.to, name)}${h(name[t.to])}</span>
        <span class="amt">${fmt(t.cents / 100)}</span>
        ${canEdit ? `<button class="btn btn-ghost btn-sm" type="button" data-pay-from="${t.from}" data-pay-to="${t.to}">Отметить перевод</button>` : ''}</li>`).join('')}</ol>`
      : '<p>Все в расчёте — никто никому не должен.</p>'}
    <details><summary>Баланс каждого участника</summary>
      <ul class="balances">${participants.map((p) => {
        const c = bal.get(p.id);
        return `<li><span class="who">${avatar(p.id, name)}${h(p.name)}</span><span><b class="${c < 0 ? 'neg' : c > 0 ? 'pos' : ''}">${c > 0 ? '+' : ''}${fmt(c / 100)}</b> <span class="muted">${c > 0 ? 'ему(ей) должны' : c < 0 ? 'должен(на)' : 'в расчёте'}</span></span></li>`;
      }).join('')}</ul>
    </details>`;
}

function paymentsHtml(participants, payments, name, canEdit) {
  const opts = participants.map((p) => `<option value="${p.id}">${h(p.name)}</option>`).join('');
  return `
    <section class="card" id="payments">
      <h2>Переводы между участниками <span class="muted">(${payments.length})</span></h2>
      <p class="card-sub">Если кто-то уже вернул деньги, отметьте перевод — долг уменьшится. Переводы не считаются расходами поездки и не влияют на план.</p>
      ${payments.length ? `<ul class="expenses">${payments.map((p) => `<li>
          <div class="cat-ico" aria-hidden="true">💸</div>
          <div class="exp-main"><b>${h(name[p.from_id] || '?')} → ${h(name[p.to_id] || '?')}</b>
            <span class="sub">${new Date(p.created_at).toLocaleDateString('ru-RU')}</span></div>
          <div class="exp-sum"><b>${fmt(p.amount ?? p.amount_base, p.currency || BASE)}</b>
            ${p.currency && p.currency !== BASE ? `<span>≈ ${fmt(p.amount_base)} · курс ${numRu(p.rate_to_base)}</span>` : ''}</div>
          ${canEdit ? `<button class="icon-btn" data-del-pay="${p.id}" type="button" aria-label="Удалить перевод ${h(name[p.from_id] || '')} → ${h(name[p.to_id] || '')}">✕</button>` : ''}
        </li>`).join('')}</ul>` : '<p class="empty-note">Переводов пока нет.</p>'}
      ${canEdit ? `
      <form id="pay-form" novalidate>
        <div class="grid-2">
          <label>Кто перевёл
            <select name="from_id"><option value="">— выберите —</option>${opts}</select>
            <span class="field-error" data-err="from_id"></span></label>
          <label>Кому
            <select name="to_id"><option value="">— выберите —</option>${opts}</select>
            <span class="field-error" data-err="to_id"></span></label>
        </div>
        <div class="grid-3">
          <label>Сумма
            <input name="amount" inputmode="decimal" placeholder="0">
            <span class="field-error" data-err="amount"></span></label>
          <label>Валюта
            <select name="currency">${CURRENCIES.map((c) => `<option ${c === BASE ? 'selected' : ''}>${c}</option>`).join('')}</select>
            <span class="field-error" data-err="currency"></span></label>
          <label class="rate-field" hidden>Курс: за 1 USD
            <input name="rate" inputmode="decimal">
            <span class="field-error" data-err="rate"></span></label>
        </div>
        <p class="preview muted" aria-live="polite"></p>
        <p class="form-error" role="alert" hidden></p>
        <button class="btn btn-ghost btn-block-sm" type="submit">Записать перевод</button>
      </form>` : ''}
    </section>`;
}

/** Число в русском формате для полей и подписей: 0.87 → «0,87». */
function numRu(n) {
  return new Intl.NumberFormat('ru-RU', { maximumFractionDigits: 6, useGrouping: false }).format(Number(n));
}

async function savePayment(token, value, debtUsd) {
  if (!state.payReqId) state.payReqId = newId();
  const res = await rpc('add_payment', {
    p_token: token, p_request_id: state.payReqId, p_from: value.from_id, p_to: value.to_id,
    p_amount: value.amount, p_currency: value.currency, p_rate: value.rate,
    p_amount_base: paymentBase(value.amount, value.rate, debtUsd), p_session: sessionId(),
  }, { mutation: true });
  state.payReqId = null;
  return res;
}

function bindTrip() {
  const { participants, expenses, payments, trip, plan } = state.data;
  const name = Object.fromEntries(participants.map((p) => [p.id, p.name]));
  const token = state.token;

  // --- форма расхода
  const form = document.getElementById('exp-form');
  if (form) {
    const rateField = form.querySelector('.rate-field');
    const rateInput = form.querySelector('[name="rate"]');
    const cur = form.querySelector('[name="currency"]');
    const preview = form.querySelector('.preview');

    const readForm = () => {
      const fd = new FormData(form);
      return {
        title: fd.get('title'), category: fd.get('category'), amount: fd.get('amount'), currency: fd.get('currency'),
        rate: fd.get('rate'), paid_by: fd.get('paid_by'), split: fd.getAll('split'),
      };
    };
    const updatePreview = () => {
      const f = readForm();
      const amount = parseNum(f.amount);
      const rate = f.currency === BASE ? 1 : parseNum(f.rate);
      const n = f.split.length;
      if (amount > 0 && rate > 0 && n) {
        const base = toBase(amount, rate);
        preview.innerHTML = `${f.currency !== BASE ? `≈ <b>${fmt(base)}</b> · ` : ''}по <b>${fmt(round2(base / n))}</b> ${n === participants.length ? `с каждого из ${n}` : `с ${n} чел.`}`;
      } else preview.textContent = '';
    };
    const onCurrency = () => {
      const isBase = cur.value === BASE;
      rateField.hidden = isBase;
      rateField.firstChild.textContent = `Курс: ${cur.value} за 1 USD`;
      if (!isBase) rateInput.value = DEFAULT_RATES[cur.value];
      updatePreview();
    };
    cur.addEventListener('change', onCurrency);
    form.addEventListener('input', () => { state.reqId = null; updatePreview(); });
    document.getElementById('split-all').addEventListener('click', () => {
      form.querySelectorAll('[name="split"]').forEach((c) => { c.checked = true; });
      updatePreview();
    });

    form.addEventListener('submit', async (e) => {
      e.preventDefault();
      const { errors, value } = validateExpense(readForm(), participants);
      setErrors(form, errors);
      formError(form, '');
      if (Object.keys(errors).length) {
        track('validation_error', token, { form: 'expense', fields: Object.keys(errors) });
        return;
      }
      // один и тот же id для повторных нажатий на одну и ту же форму → сервер не создаст дубль
      if (!state.reqId) state.reqId = newId();
      const btn = form.querySelector('button[type="submit"]');
      await withBusy(btn, 'Сохраняем…', async () => {
        try {
          const res = await rpc('add_expense', {
            p_token: token, p_request_id: state.reqId, p_title: value.title, p_category: value.category,
            p_amount: value.amount, p_currency: value.currency, p_rate: value.rate,
            p_paid_by: value.paid_by, p_split: value.split, p_session: sessionId(),
          }, { mutation: true });
          state.reqId = null;
          toast(res.duplicate ? 'Этот расход уже был сохранён — дубль не создан' : `Расход «${value.title}» сохранён`);
          await openTrip(token, { silent: true });
        } catch (err) {
          formError(form, err.message);
          if (err.code === 'FORBIDDEN') track('view_only_blocked', token, { action: 'add_expense' });
          else track('expense_add_failed', token, { code: err.code, currency: value.currency });
          if (err.code === 'TRIP_NOT_FOUND') state.reqId = null;
        }
      });
    });
  }

  // --- удаление
  app.querySelectorAll('[data-del]').forEach((btn) => btn.addEventListener('click', async () => {
    const e = expenses.find((x) => x.id === btn.dataset.del);
    const ok = await confirmDialog(`Удалить расход «${e.title}» на ${fmt(e.amount, e.currency)}? Это изменит расчёт долгов, отменить нельзя.`, 'Удалить', true);
    if (!ok) return;
    await withBusy(btn, '…', async () => {
      try {
        await rpc('delete_expense', { p_token: token, p_expense_id: e.id, p_session: sessionId() }, { mutation: true });
        toast('Расход удалён');
      } catch (err) {
        toast(err.message, 'error');
        if (err.code === 'FORBIDDEN') track('view_only_blocked', token, { action: 'delete_expense' });
      }
      await openTrip(token, { silent: true });
    });
  }));

  // --- план
  const planForm = document.getElementById('plan-form');
  const editPlan = document.getElementById('edit-plan');
  if (editPlan) {
    editPlan.addEventListener('click', () => { planForm.hidden = false; editPlan.hidden = true; planForm.querySelector('input').focus(); });
    document.getElementById('plan-cancel').addEventListener('click', () => { planForm.hidden = true; editPlan.hidden = false; });
    planForm.addEventListener('submit', async (e) => {
      e.preventDefault();
      const fd = new FormData(planForm);
      const raw = Object.fromEntries(Object.keys(CATEGORIES).map((k) => [k, fd.get(`plan_${k}`)]));
      const { errors, value } = validateTrip({ name: 'x', participants: 'a,b', plan: raw });
      setErrors(planForm, errors);
      if (Object.keys(errors).length) return;
      const changed = Object.keys(CATEGORIES).filter((k) => Number(value.plan[k] || 0) !== Number(plan[k] || 0));
      if (!changed.length) { toast('План не изменился'); planForm.hidden = true; editPlan.hidden = false; return; }
      const ok = await confirmDialog(`Сохранить новый план? Изменятся категории: ${changed.map((k) => CATEGORIES[k]).join(', ')}.`, 'Сохранить');
      if (!ok) return;
      const btn = planForm.querySelector('button[type="submit"]');
      await withBusy(btn, 'Сохраняем…', async () => {
        try {
          await rpc('update_plan', { p_token: token, p_plan: value.plan, p_session: sessionId() }, { mutation: true });
          toast('План сохранён');
          await openTrip(token, { silent: true });
        } catch (err) { formError(planForm, err.message); }
      });
    });
  }

  // --- расчёт
  document.getElementById('settle-btn').addEventListener('click', () => {
    state.showSettlement = true;
    document.getElementById('settlement').innerHTML = settlementHtml(participants, expenses, payments, name, state.data.role === 'edit');
    document.getElementById('settle-btn').textContent = 'Пересчитать';
    const tgBox = document.getElementById('tg-box');
    if (tgBox) { tgBox.hidden = false; renderTg(); if (!state.tg) loadTgStatus(); if (!state.tgChat) loadTgChat(); }
    const n = settle(computeBalances(participants, expenses, payments)).length;
    track('settlement_viewed', token, {
      transfers: n, expenses: expenses.length, payments: payments.length,
      currencies: new Set(expenses.map((x) => x.currency)).size,
    });
  });

  // --- итог долгов в Telegram
  const tgBox = document.getElementById('tg-box');
  const currentTransfers = () => settle(computeBalances(participants, expenses, payments))
    .map((t) => ({ from: t.from, to: t.to, cents: t.cents }));
  const tgTime = (iso) => new Date(iso).toLocaleString('ru-RU', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' });

  function renderTg() {
    if (!tgBox) return;
    const s = state.tg;
    const c = state.tgChat;
    const canSend = c && (c.linked || c.team_chat);
    let status = '';
    if (s?.status === 'pending') {
      status = '<p class="tg-status" role="status"><span class="spinner spinner-sm"></span> Отправляем в Telegram…</p>';
    } else if (s?.status === 'sent') {
      status = `<p class="tg-status tg-ok" role="status">✓ Отправлено в Telegram ${tgTime(s.sent_at || s.created_at)} · сообщение №${s.message_id}${s.attempts > 1 ? ` · попыток: ${s.attempts}` : ''}${s.duplicate ? '<br><span class="muted">Этот итог уже был отправлен — второе сообщение не отправлено.</span>' : ''}</p>`;
    } else if (s?.status === 'failed') {
      status = `<p class="tg-status tg-bad" role="alert">✕ Не отправлено: ${h(s.error || 'неизвестная ошибка')} · попыток: ${s.attempts}${s.test_error ? ' <span class="muted">(учебная проверка ошибки)</span>' : ''}</p>`;
    } else if (s?.status === 'error') {
      status = `<p class="tg-status tg-bad" role="alert">✕ ${h(s.error)}</p>`;
    }
    const busy = s?.status === 'pending';
    if (!canSend || c.waiting) status = '';   // статус относится к отправке, а отправлять пока некуда

    let chat = '';
    if (!c) {
      chat = '<p class="tg-chat muted"><span class="spinner spinner-sm"></span> Проверяем, какой чат подключён…</p>';
    } else if (c.waiting) {
      chat = `<p class="tg-chat" role="status"><span class="spinner spinner-sm"></span> Ждём, когда бота добавят в группу. В Telegram выберите группу компании и подтвердите добавление бота.<br>
        <a href="${h(tgLink(c.code))}" target="_blank" rel="noopener">Открыть Telegram ещё раз</a> · <button type="button" class="link" data-tg="cancel">Отмена</button></p>`;
    } else if (c.linked) {
      chat = `<p class="tg-chat">Чат: <b>«${h(c.title || 'Telegram-чат')}»</b> · <button type="button" class="link" data-tg="link">Сменить</button> · <button type="button" class="link" data-tg="unlink">Отключить</button></p>`;
    } else if (c.team_chat) {
      chat = '<p class="tg-chat muted">Учебная поездка: итог уйдёт в тестовый чат команды. <button type="button" class="link" data-tg="link">Подключить свой чат</button></p>';
    } else {
      chat = '<p class="tg-chat muted">Подключите общий чат компании в Telegram: бот пришлёт туда, кто кому сколько должен.</p>';
    }
    if (c?.error) chat += `<p class="tg-status tg-bad" role="alert">✕ ${h(c.error)}</p>`;

    const actions = canSend && !c.waiting
      ? `${state.data.trip.is_demo ? '<button type="button" class="link" data-tg="error" title="Отправить в несуществующий чат, чтобы проверить обработку ошибки">Проверить ошибку</button>' : ''}
         <button type="button" class="btn ${s?.status === 'failed' ? 'btn-primary' : 'btn-ghost'} btn-sm" data-tg="send" ${busy ? 'disabled' : ''}>
           ${s?.status === 'failed' ? 'Повторить' : 'Отправить итог в Telegram'}</button>`
      : (c && !c.waiting ? '<button type="button" class="btn btn-primary btn-sm" data-tg="link">Подключить Telegram-чат</button>' : '');
    tgBox.innerHTML = `
      <div class="row-between tg-row">
        <span class="tg-title">Итог в Telegram-чат компании</span>
        <span class="tg-actions">${actions}</span>
      </div>
      ${chat}
      ${status}`;
  }

  const tgLink = (code) => `https://t.me/${TG_BOT}?startgroup=${encodeURIComponent(code || '')}`;

  async function loadTgChat() {
    try {
      const c = await rpc('telegram_chat', { p_token: token });
      state.tgChat = { ...c, code: state.tgChat?.code };
    } catch (err) {
      state.tgChat = { linked: false, team_chat: state.data.trip.is_demo, error: err.message };
    }
    renderTg();
    if (state.tgChat.waiting) waitTgChat();
  }

  let tgWaiting = false;
  async function waitTgChat() {
    if (tgWaiting) return;
    tgWaiting = true;
    try {
      for (let i = 0; i < 90 && state.tgChat?.waiting && state.token === token; i++) {
        await new Promise((r) => setTimeout(r, 2000));
        if (!state.tgChat?.waiting || state.token !== token) break;
        try {
          const c = await rpc('telegram_chat', { p_token: token });
          if (!state.tgChat?.waiting) break;            // нажали «Отмена»
          state.tgChat = { ...c, code: state.tgChat.code };
          if (c.linked) { state.tg = null; toast(`Чат «${c.title}» подключён — бот прислал туда приветствие`); }
        } catch { /* сеть моргнула — спросим ещё раз */ }
        renderTg();
      }
      if (state.tgChat?.waiting && state.token === token) {
        state.tgChat = { ...state.tgChat, waiting: false, error: 'Бот так и не появился в группе. Нажмите «Подключить» ещё раз.' };
        renderTg();
      }
    } finally { tgWaiting = false; }
  }

  async function linkTg() {
    // окно открываем сразу по нажатию, иначе браузер посчитает его всплывающей рекламой
    const win = window.open('', '_blank');
    try {
      const res = await rpc('telegram_link_start', { p_token: token, p_session: sessionId() }, { mutation: true });
      state.tgChat = { ...(state.tgChat || {}), waiting: true, code: res.code, error: null };
      if (win) win.location.href = tgLink(res.code);
      renderTg();
      waitTgChat();
    } catch (err) {
      if (win) win.close();
      state.tgChat = { ...(state.tgChat || {}), waiting: false, error: err.message };
      if (err.code === 'FORBIDDEN') track('view_only_blocked', token, { action: 'telegram_link' });
      renderTg();
    }
  }

  async function unlinkTg() {
    try {
      const c = await rpc('telegram_unlink', { p_token: token }, { mutation: true });
      state.tgChat = c; state.tg = null;
      toast('Чат отключён');
    } catch (err) {
      state.tgChat = { ...state.tgChat, error: err.message };
    }
    renderTg();
  }

  async function pollTg(logId) {
    for (let i = 0; i < 25 && state.tg?.status === 'pending' && state.token === token; i++) {
      await new Promise((r) => setTimeout(r, 1200));
      try {
        const st = await rpc('telegram_status', { p_token: token, p_log_id: logId });
        if (st) state.tg = { ...st, duplicate: state.tg?.duplicate };
      } catch { /* сеть моргнула — попробуем ещё раз */ }
      renderTg();
    }
  }

  async function loadTgStatus() {
    try {
      const st = await rpc('telegram_status', { p_token: token });
      if (st) { state.tg = st; renderTg(); if (st.status === 'pending') pollTg(st.id); }
    } catch { /* интеграция ещё не настроена — кнопка всё равно покажет понятную ошибку */ }
  }

  async function sendTg(testError) {
    const btn = tgBox.querySelector('[data-tg="send"]');
    await withBusy(btn, 'Отправляем…', async () => {
      try {
        const res = await rpc('telegram_send', {
          p_token: token, p_transfers: currentTransfers(), p_test_error: testError, p_session: sessionId(),
        }, { mutation: true });
        state.tg = { ...res.log, duplicate: res.duplicate };
        if (res.duplicate) toast('Этот итог уже отправлен в Telegram — второе сообщение не отправлено');
        else toast(res.retry ? 'Повторяем отправку в Telegram' : 'Отправляем итог в Telegram');
      } catch (err) {
        state.tg = { status: 'error', error: err.message };
        if (err.code === 'TG_NO_CHAT') { state.tgChat = { linked: false, team_chat: false }; }
        if (err.code === 'FORBIDDEN') track('view_only_blocked', token, { action: 'telegram_send' });
      }
    });
    renderTg();
    if (state.tg?.status === 'pending') pollTg(state.tg.id);
  }

  if (tgBox) {
    tgBox.addEventListener('click', (ev) => {
      const act = ev.target.closest('[data-tg]')?.dataset.tg;
      if (act === 'send') sendTg(false);
      if (act === 'error') sendTg(true);
      if (act === 'link') linkTg();
      if (act === 'unlink') unlinkTg();
      if (act === 'cancel') { state.tgChat = { ...state.tgChat, waiting: false }; renderTg(); }
    });
    if (state.showSettlement) { renderTg(); if (!state.tg) loadTgStatus(); if (!state.tgChat) loadTgChat(); }
  }

  // --- форма перевода с калькулятором валют
  const payForm = document.getElementById('pay-form');
  const transfers = () => settle(computeBalances(participants, expenses, payments));
  const debtFor = (from, to) => {
    const t = transfers().find((x) => x.from === from && x.to === to);
    return t ? t.cents / 100 : null;
  };
  let fillPayForm = null;
  if (payForm) {
    const el = (n) => payForm.querySelector(`[name="${n}"]`);
    const rateField = payForm.querySelector('.rate-field');
    const preview = payForm.querySelector('.preview');
    // Пока сумму не правили руками, она считается калькулятором из долга и курса.
    // Как только человек начал менять сумму (даже стёр её целиком), калькулятор её не трогает;
    // вернуть сумму долга можно ссылкой «подставить сумму долга» под формой.
    let amountAuto = true;

    // В «Кому» нет того, кто выбран в «Кто перевёл»: перевести самому себе нельзя.
    const allPeople = [...el('to_id').options].filter((o) => o.value).map((o) => ({ id: o.value, label: o.textContent }));
    const syncTo = () => {
      const from = el('from_id').value;
      const keep = el('to_id').value !== from ? el('to_id').value : '';
      el('to_id').innerHTML = '<option value="">— выберите —</option>'
        + allPeople.filter((p) => p.id !== from).map((p) => `<option value="${p.id}">${h(p.label)}</option>`).join('');
      el('to_id').value = keep;
    };

    const read = () => ({
      from_id: el('from_id').value, to_id: el('to_id').value, currency: el('currency').value,
      rate: el('rate').value, amount: el('amount').value,
    });
    const recalc = () => {
      const f = read();
      const rate = f.currency === BASE ? 1 : parseNum(f.rate);
      const debt = f.from_id && f.to_id ? debtFor(f.from_id, f.to_id) : null;
      if (amountAuto && debt != null && rate > 0) el('amount').value = numRu(debtInCurrency(debt, rate));
      const amount = parseNum(el('amount').value);
      const parts = [];
      const fillLink = debt != null && rate > 0 && !amountAuto
        && el('amount').value !== numRu(debtInCurrency(debt, rate))
        ? '<button type="button" class="link" data-fill-debt>подставить сумму долга</button>' : '';
      if (amount > 0 && rate > 0) {
        const base = paymentBase(amount, rate, debt);
        if (f.currency !== BASE) parts.push(`≈ <b>${fmt(base)}</b>`);
        if (debt != null) {
          const left = round2(debt - base);
          parts.push(left === 0 ? 'долг будет закрыт полностью'
            : left > 0 ? `останется долг <b>${fmt(left)}</b>`
              : `это на <b>${fmt(-left)}</b> больше долга`);
        }
      } else if (debt != null) {
        parts.push(`долг ${h(name[f.from_id])} → ${h(name[f.to_id])}: <b>${fmt(debt)}</b>${f.currency !== BASE && rate > 0 ? ` = <b>${fmt(debtInCurrency(debt, rate), f.currency)}</b>` : ''}`);
      }
      if (fillLink) parts.push(fillLink);
      preview.innerHTML = parts.join(' · ');
    };
    preview.addEventListener('click', (ev) => {
      if (!ev.target.closest('[data-fill-debt]')) return;
      amountAuto = true;
      recalc();
      el('amount').focus();
    });
    const onCurrency = () => {
      const isBase = el('currency').value === BASE;
      rateField.hidden = isBase;
      rateField.firstChild.textContent = `Курс: ${el('currency').value} за 1 USD`;
      el('rate').value = isBase ? '' : numRu(DEFAULT_RATES[el('currency').value]);
      recalc();
    };
    el('currency').addEventListener('change', onCurrency);
    // Сменили людей: если сумму ещё не вводили руками, калькулятор подставит долг новой пары.
    const onPeople = () => { if (el('amount').value.trim() === '') amountAuto = true; recalc(); };
    el('from_id').addEventListener('change', () => { syncTo(); onPeople(); });
    el('to_id').addEventListener('change', onPeople);
    el('rate').addEventListener('input', recalc);
    el('amount').addEventListener('input', () => { amountAuto = false; recalc(); });
    payForm.addEventListener('input', () => { state.payReqId = null; });

    fillPayForm = (from, to) => {
      el('from_id').value = from; syncTo(); el('to_id').value = to;
      amountAuto = true;
      setErrors(payForm, {}); formError(payForm, '');
      recalc();
      payForm.scrollIntoView({ behavior: 'smooth', block: 'center' });
      el('currency').focus({ preventScroll: true });
    };

    payForm.addEventListener('submit', async (e) => {
      e.preventDefault();
      const { errors, value } = validatePayment(read(), participants);
      setErrors(payForm, errors);
      formError(payForm, '');
      if (Object.keys(errors).length) {
        track('validation_error', token, { form: 'payment', fields: Object.keys(errors) });
        return;
      }
      const debt = debtFor(value.from_id, value.to_id);
      const btn = payForm.querySelector('button[type="submit"]');
      await withBusy(btn, 'Сохраняем…', async () => {
        try {
          const res = await savePayment(token, value, debt);
          toast(res.duplicate ? 'Этот перевод уже был сохранён — дубль не создан'
            : `Перевод ${name[value.from_id]} → ${name[value.to_id]} на ${fmt(value.amount, value.currency)} сохранён, долги пересчитаны`);
          await openTrip(token, { silent: true });
        } catch (err) {
          formError(payForm, err.message);
          if (err.code === 'FORBIDDEN') track('view_only_blocked', token, { action: 'add_payment' });
        }
      });
    });
  }

  // --- «Отметить перевод» в расчёте: заполняет форму, валюту и сумму можно поменять
  document.getElementById('settlement').addEventListener('click', (ev) => {
    const btn = ev.target.closest('[data-pay-from]');
    if (btn && fillPayForm) fillPayForm(btn.dataset.payFrom, btn.dataset.payTo);
  });

  // --- удаление перевода
  app.querySelectorAll('[data-del-pay]').forEach((btn) => btn.addEventListener('click', async () => {
    const p = payments.find((x) => x.id === btn.dataset.delPay);
    const ok = await confirmDialog(`Удалить перевод ${name[p.from_id]} → ${name[p.to_id]} на ${fmt(p.amount_base)}? Долг снова появится в расчёте.`, 'Удалить', true);
    if (!ok) return;
    await withBusy(btn, '…', async () => {
      try {
        await rpc('delete_payment', { p_token: token, p_payment_id: p.id, p_session: sessionId() }, { mutation: true });
        toast('Перевод удалён');
      } catch (err) {
        toast(err.message, 'error');
        if (err.code === 'FORBIDDEN') track('view_only_blocked', token, { action: 'delete_payment' });
      }
      await openTrip(token, { silent: true });
    });
  }));

  // --- копирование ссылок
  app.querySelectorAll('[data-copy]').forEach((btn) => btn.addEventListener('click', async () => {
    const input = btn.previousElementSibling;
    try { await navigator.clipboard.writeText(input.value); toast('Ссылка скопирована'); }
    catch { input.select(); toast('Выделили ссылку — скопируйте её вручную', 'warn'); }
  }));
}

// ---------- старт ----------------------------------------------------------
window.addEventListener('online', flushQueue);
flushQueue();
route();
