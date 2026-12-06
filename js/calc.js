// Чистые функции расчёта: работают и в браузере, и в node-тестах (tests/calc.test.mjs).

export const CATEGORIES = {
  housing: 'Жильё',
  food: 'Еда',
  transport: 'Транспорт',
  fun: 'Развлечения',
  other: 'Другое',
};

export const BASE = 'USD';
export const CURRENCIES = ['USD', 'UZS', 'TRY', 'EUR', 'RUB'];

// Ориентировочные курсы «сколько единиц валюты за 1 USD».
// Пользователь вводит курс, по которому реально платил; это только подсказка.
export const DEFAULT_RATES = { USD: 1, UZS: 12000, TRY: 42, EUR: 0.87, RUB: 80 };

export const toCents = (x) => Math.round(Number(x) * 100);
export const round2 = (x) => Math.round(Number(x) * 100) / 100;

export function toBase(amount, rate) {
  return round2(Number(amount) / Number(rate));
}

export function fmt(n, cur = BASE) {
  const v = new Intl.NumberFormat('ru-RU', { minimumFractionDigits: 0, maximumFractionDigits: 2 }).format(Number(n) || 0);
  return `${v} ${cur}`;
}

/** Разбор числа из поля ввода: «1 234,5» → 1234.5; пусто/мусор → NaN */
export function parseNum(raw) {
  const s = String(raw ?? '').replace(/\s/g, '').replace(',', '.');
  if (!/^\d+(\.\d+)?$/.test(s)) return NaN;
  return Number(s);
}

/** Баланс каждого участника в центах: >0 — ему должны, <0 — он должен. */
// Сначала считаем точные (дробные) центы, а до целых округляем только итог.
// Так ошибка у каждого не больше 1 цента и не накапливается от расхода к расходу,
// а сумма балансов всегда ровно 0.
// payments — уже сделанные переводы между участниками: «from перевёл to N USD».
// Перевод уменьшает долг from и то, что должны to; это не расход поездки.
export function computeBalances(participants, expenses, payments = []) {
  const raw = new Map(participants.map((p) => [p.id, 0]));
  for (const e of expenses) {
    const ids = (e.split_among || []).filter((id) => raw.has(id));
    if (!ids.length || !raw.has(e.paid_by)) continue;
    const total = toCents(e.amount_base);
    raw.set(e.paid_by, raw.get(e.paid_by) + total);
    for (const id of ids) raw.set(id, raw.get(id) - total / ids.length);
  }
  const bal = new Map([...raw].map(([id, v]) => [id, Math.round(v)]));
  let diff = [...bal.values()].reduce((s, v) => s + v, 0);
  // остаток от округления снимаем с тех, у кого округление дало наибольшую ошибку
  const err = (id) => bal.get(id) - raw.get(id); // >0 — округлили вверх
  const ids = [...raw.keys()].sort((a, b) => (diff > 0 ? err(b) - err(a) : err(a) - err(b)));
  for (let i = 0; diff !== 0 && i < ids.length; i++) {
    const step = diff > 0 ? -1 : 1;
    bal.set(ids[i], bal.get(ids[i]) + step);
    diff += step;
  }
  // Переводы — целые центы, поэтому прибавляем их уже после округления:
  // так перевод меняет баланс только двух своих участников, ровно на свою сумму.
  for (const p of payments) {
    if (!bal.has(p.from_id) || !bal.has(p.to_id) || p.from_id === p.to_id) continue;
    const c = toCents(p.amount_base);
    bal.set(p.from_id, bal.get(p.from_id) + c);
    bal.set(p.to_id, bal.get(p.to_id) - c);
  }
  return bal;
}

/** Минимальный набор переводов (жадно: крупный должник → крупный кредитор). */
export function settle(balances) {
  const debtors = [], creditors = [];
  for (const [id, c] of balances) {
    if (c < 0) debtors.push({ id, c: -c });
    else if (c > 0) creditors.push({ id, c });
  }
  debtors.sort((a, b) => b.c - a.c);
  creditors.sort((a, b) => b.c - a.c);
  const out = [];
  let i = 0, j = 0;
  while (i < debtors.length && j < creditors.length) {
    const x = Math.min(debtors[i].c, creditors[j].c);
    out.push({ from: debtors[i].id, to: creditors[j].id, cents: x });
    debtors[i].c -= x;
    creditors[j].c -= x;
    if (debtors[i].c === 0) i++;
    if (creditors[j].c === 0) j++;
  }
  return out;
}

/** План против факта по категориям, в USD. */
export function planVsFact(plan, expenses) {
  const rows = Object.entries(CATEGORIES).map(([key, label]) => {
    const planned = Number(plan?.[key] || 0);
    const fact = round2(expenses.filter((e) => e.category === key).reduce((s, e) => s + Number(e.amount_base), 0));
    return { key, label, planned, fact, left: round2(planned - fact), over: planned > 0 && fact > planned };
  });
  const planned = round2(rows.reduce((s, r) => s + r.planned, 0));
  const fact = round2(rows.reduce((s, r) => s + r.fact, 0));
  return { rows, planned, fact, left: round2(planned - fact) };
}

/** Проверка формы расхода. Возвращает {errors, value}. */
export function validateExpense(f, participants) {
  const errors = {};
  const title = String(f.title || '').trim();
  if (!title) errors.title = 'Укажите, за что платили';
  else if (title.length > 80) errors.title = 'Не длиннее 80 символов';
  if (!CATEGORIES[f.category]) errors.category = 'Выберите категорию';
  if (!CURRENCIES.includes(f.currency)) errors.currency = 'Выберите валюту';
  const amount = parseNum(f.amount);
  if (String(f.amount ?? '').trim() === '') errors.amount = 'Введите сумму';
  else if (!(amount > 0)) errors.amount = 'Сумма должна быть положительным числом';
  else if (amount > 1e10) errors.amount = 'Слишком большая сумма';
  const rate = f.currency === BASE ? 1 : parseNum(f.rate);
  if (!(rate > 0)) errors.rate = 'Курс должен быть положительным числом';
  if (!errors.amount && !errors.rate && toBase(amount, rate) <= 0) errors.amount = 'В USD получается меньше цента';
  const ids = new Set(participants.map((p) => p.id));
  if (!ids.has(f.paid_by)) errors.paid_by = 'Выберите, кто платил';
  const split = (f.split || []).filter((id) => ids.has(id));
  if (!split.length) errors.split = 'Отметьте хотя бы одного участника';
  return { errors, value: { title, category: f.category, amount, currency: f.currency, rate, paid_by: f.paid_by, split } };
}

/** Проверка формы перевода между участниками. rate — сколько единиц валюты за 1 USD. */
export function validatePayment(f, participants) {
  const errors = {};
  const ids = new Set(participants.map((p) => p.id));
  if (!ids.has(f.from_id)) errors.from_id = 'Выберите, кто перевёл';
  if (!ids.has(f.to_id)) errors.to_id = 'Выберите, кому';
  else if (f.from_id === f.to_id) errors.to_id = 'Нельзя перевести самому себе';
  const currency = f.currency || BASE;
  if (!CURRENCIES.includes(currency)) errors.currency = 'Выберите валюту';
  const amount = parseNum(f.amount);
  if (String(f.amount ?? '').trim() === '') errors.amount = 'Введите сумму';
  else if (!(round2(amount) > 0)) errors.amount = 'Сумма должна быть положительным числом';
  else if (amount > 1e10) errors.amount = 'Слишком большая сумма';
  const rate = currency === BASE ? 1 : parseNum(f.rate);
  if (!(rate > 0)) errors.rate = 'Курс должен быть положительным числом';
  if (!errors.amount && !errors.rate && toBase(amount, rate) <= 0) errors.amount = 'В USD получается меньше цента';
  return { errors, value: { from_id: f.from_id, to_id: f.to_id, currency, amount: round2(amount), rate } };
}

/** Калькулятор: сколько нужно перевести в валюте, чтобы закрыть долг debtUsd. */
export function debtInCurrency(debtUsd, rate) {
  return round2(Number(debtUsd) * Number(rate));
}

/**
 * Сумма перевода в USD. Если она отличается от долга не больше чем на 1 цент,
 * считаем, что долг закрыт целиком, и берём точную сумму долга: иначе после
 * округления курса (например, EUR 0,87) остался бы долг в 0,01 USD.
 * Сервер применяет то же правило.
 */
export function paymentBase(amount, rate, debtUsd = null) {
  const exact = Number(amount) / Number(rate);
  if (debtUsd != null && Math.abs(exact - Number(debtUsd)) <= 0.01) return round2(debtUsd);
  return round2(exact);
}

/** Проверка формы новой поездки. */
export function validateTrip(f) {
  const errors = {};
  const name = String(f.name || '').trim();
  if (!name) errors.name = 'Укажите название поездки';
  else if (name.length > 80) errors.name = 'Не длиннее 80 символов';
  const raw = String(f.participants || '').split(/[\n,;]+/).map((s) => s.trim()).filter(Boolean);
  const uniq = [...new Set(raw)];
  if (uniq.length !== raw.length) errors.participants = 'Имена участников повторяются';
  else if (raw.length < 2) errors.participants = 'Нужно минимум 2 участника';
  else if (raw.length > 12) errors.participants = 'Не больше 12 участников';
  else if (raw.some((s) => s.length > 40)) errors.participants = 'Имя не длиннее 40 символов';
  const plan = {};
  for (const key of Object.keys(CATEGORIES)) {
    const v = String(f.plan?.[key] ?? '').trim();
    if (v === '') continue;
    const n = parseNum(v);
    if (!(n >= 0)) errors[`plan_${key}`] = 'Введите число от 0';
    else plan[key] = round2(n);
  }
  return { errors, value: { name, participants: raw, plan } };
}
