import { SUPABASE_URL, SUPABASE_KEY } from './config.js';

const params = new URLSearchParams(location.search);
// ?simulateFail=1 — имитация сбоя сохранения для проверки (все изменяющие запросы «падают»)
export const SIMULATE_FAIL = params.has('simulateFail');

const MESSAGES = {
  NETWORK: 'Не удалось связаться с сервером. Проверьте интернет — введённые данные остались в форме, можно повторить.',
  TRIP_NOT_FOUND: 'Поездка не найдена. Проверьте ссылку — возможно, она скопирована не полностью.',
  FORBIDDEN: 'У вас ссылка только для просмотра. Добавлять и менять данные может тот, у кого ссылка на редактирование.',
  NOT_FOUND: 'Эта запись уже удалена. Список обновлён.',
  SERVER: 'Сервер не смог выполнить запрос. Попробуйте ещё раз через минуту.',
  NO_SCHEMA: 'База данных ещё не настроена: выполните supabase/schema.sql в Supabase.',
  TG_NO_CHAT: 'Сначала подключите Telegram-чат компании: нажмите «Подключить Telegram-чат».',
  TG_NOT_CONFIGURED: 'Отправка в Telegram ещё не настроена: нужны бот и id чата в Supabase Vault (docs/TELEGRAM_SETUP.md).',
};

export class ApiError extends Error {
  constructor(code, message) { super(message); this.code = code; }
}

export function newId() {
  if (crypto.randomUUID) return crypto.randomUUID();
  return '10000000-1000-4000-8000-100000000000'.replace(/[018]/g, (c) =>
    (c ^ (crypto.getRandomValues(new Uint8Array(1))[0] & (15 >> (c / 4)))).toString(16));
}

export async function rpc(fn, args = {}, { mutation = false } = {}) {
  if (SIMULATE_FAIL && mutation) {
    await new Promise((r) => setTimeout(r, 400));
    throw new ApiError('NETWORK', MESSAGES.NETWORK);
  }
  let res;
  try {
    res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
      method: 'POST',
      headers: { apikey: SUPABASE_KEY, 'Content-Type': 'application/json' },
      body: JSON.stringify(args),
    });
  } catch {
    throw new ApiError('NETWORK', MESSAGES.NETWORK);
  }
  const text = await res.text();
  let data = null;
  try { data = text ? JSON.parse(text) : null; } catch { /* не JSON */ }
  if (!res.ok) {
    const msg = data?.message || '';
    if (msg.startsWith('INVALID:')) throw new ApiError('INVALID', msg.slice(8));
    if (MESSAGES[msg]) throw new ApiError(msg, MESSAGES[msg]);
    if (data?.code === 'PGRST202') throw new ApiError('NO_SCHEMA', MESSAGES.NO_SCHEMA);
    if (/invalid input syntax for type uuid/.test(msg)) throw new ApiError('TRIP_NOT_FOUND', MESSAGES.TRIP_NOT_FOUND);
    console.error('RPC error', fn, res.status, data);
    throw new ApiError('SERVER', MESSAGES.SERVER);
  }
  return data;
}

// ---- События (аналитика). Если отправить не удалось — кладём в очередь и досылаем позже.
const QUEUE_KEY = 'tb_event_queue';

export function sessionId() {
  try {
    let s = sessionStorage.getItem('tb_session');
    if (!s) { s = newId(); sessionStorage.setItem('tb_session', s); }
    return s;
  } catch { return 'no-storage'; }
}

function readQueue() { try { return JSON.parse(localStorage.getItem(QUEUE_KEY) || '[]'); } catch { return []; } }
function writeQueue(q) { try { localStorage.setItem(QUEUE_KEY, JSON.stringify(q.slice(-50))); } catch { /* ignore */ } }

export async function track(type, token = null, props = {}) {
  const ev = { p_type: type, p_token: token, p_props: props, p_session: sessionId() };
  try {
    await rpc('log_event', ev);
  } catch {
    writeQueue([...readQueue(), ev]);
  }
}

export async function flushQueue() {
  const q = readQueue();
  if (!q.length) return;
  writeQueue([]);
  const failed = [];
  for (const ev of q) {
    try { await rpc('log_event', ev); } catch { failed.push(ev); }
  }
  if (failed.length) writeQueue([...failed, ...readQueue()]);
}
