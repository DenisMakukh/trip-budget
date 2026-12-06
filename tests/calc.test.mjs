// Запуск: node --test tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { computeBalances, settle, planVsFact, validateExpense, validatePayment, validateTrip, toBase, parseNum, debtInCurrency, paymentBase, DEFAULT_RATES } from '../js/calc.js';

const P = [{ id: 'd', name: 'Денис' }, { id: 'a', name: 'Артём' }, { id: 'l', name: 'Алёна' }, { id: 't', name: 'Татьяна' }];
const ALL = P.map((p) => p.id);

test('один платит за всех — остальные должны ему по четверти', () => {
  const bal = computeBalances(P, [{ amount_base: 400, paid_by: 'd', split_among: ALL }]);
  assert.equal(bal.get('d'), 30000);
  assert.equal(bal.get('a'), -10000);
  const tr = settle(bal);
  assert.equal(tr.length, 3);
  assert.ok(tr.every((t) => t.to === 'd' && t.cents === 10000));
});

test('балансы всегда в сумме дают ноль, даже с неделимыми центами', () => {
  const bal = computeBalances(P, [
    { amount_base: 10, paid_by: 'a', split_among: ['d', 'a', 'l'] },
    { amount_base: 428.57, paid_by: 'd', split_among: ALL },
    { amount_base: 0.01, paid_by: 't', split_among: ALL },
  ]);
  assert.equal([...bal.values()].reduce((s, x) => s + x, 0), 0);
});

test('округление не накапливается: каждый баланс отличается от точного не больше чем на 1 цент', () => {
  const all = ALL;
  const exp = [[428.57, 'd', all], [12.5, 'a', all], [42.86, 'a', all], [57.14, 'l', all],
    [137.93, 't', ['d', 'l', 't']], [37.5, 'l', ['l', 't']], [40, 'd', all], [35.71, 't', all]]
    .map(([amount_base, paid_by, split_among]) => ({ amount_base, paid_by, split_among }));
  const exact = Object.fromEntries(P.map((p) => [p.id, 0]));
  for (const e of exp) { exact[e.paid_by] += e.amount_base * 100; for (const x of e.split_among) exact[x] -= (e.amount_base * 100) / e.split_among.length; }
  const bal = computeBalances(P, exp);
  for (const p of P) assert.ok(Math.abs(bal.get(p.id) - exact[p.id]) <= 1, `${p.id}: ${bal.get(p.id)} vs ${exact[p.id]}`);
  assert.equal([...bal.values()].reduce((s, x) => s + x, 0), 0);
});

test('расчёт закрывает все долги', () => {
  const exp = [
    { amount_base: 428.57, paid_by: 'd', split_among: ALL },
    { amount_base: 42.86, paid_by: 'a', split_among: ALL },
    { amount_base: 137.93, paid_by: 't', split_among: ['d', 'l', 't'] },
  ];
  const bal = computeBalances(P, exp);
  const after = new Map(bal);
  for (const t of settle(bal)) { after.set(t.from, after.get(t.from) + t.cents); after.set(t.to, after.get(t.to) - t.cents); }
  assert.ok([...after.values()].every((v) => v === 0));
  assert.ok(settle(bal).length <= P.length - 1);
});

test('конвертация в USD', () => {
  assert.equal(toBase(18000, 42), 428.57);
  assert.equal(toBase(150000, 12000), 12.5);
  assert.equal(toBase(120, 0.87), 137.93);
});

test('parseNum понимает запятую и пробелы, отвергает мусор', () => {
  assert.equal(parseNum('1 234,5'), 1234.5);
  assert.ok(Number.isNaN(parseNum('-5')));
  assert.ok(Number.isNaN(parseNum('abc')));
  assert.ok(Number.isNaN(parseNum('')));
});

test('план против факта и превышение', () => {
  const r = planVsFact({ housing: 400, food: 100 }, [
    { category: 'housing', amount_base: 428.57 }, { category: 'food', amount_base: 30 },
  ]);
  assert.equal(r.rows.find((x) => x.key === 'housing').over, true);
  assert.equal(r.rows.find((x) => x.key === 'food').left, 70);
  assert.equal(r.planned, 500);
  assert.equal(r.fact, 458.57);
});

test('валидация расхода: пустые и неверные поля', () => {
  const { errors } = validateExpense({ title: ' ', category: 'x', amount: '-1', currency: 'TRY', rate: '0', paid_by: 'zz', split: [] }, P);
  assert.deepEqual(Object.keys(errors).sort(), ['amount', 'category', 'paid_by', 'rate', 'split', 'title']);
  const ok = validateExpense({ title: 'Отель', category: 'housing', amount: '18000', currency: 'TRY', rate: '42', paid_by: 'd', split: ALL }, P);
  assert.deepEqual(ok.errors, {});
});

test('валидация поездки', () => {
  assert.ok(validateTrip({ name: '', participants: 'A' }).errors.name);
  assert.equal(validateTrip({ name: 'X', participants: 'A, A' }).errors.participants, 'Имена участников повторяются');
  assert.equal(validateTrip({ name: 'X', participants: 'A' }).errors.participants, 'Нужно минимум 2 участника');
  assert.ok(validateTrip({ name: 'X', participants: 'A\nB', plan: { food: '-1' } }).errors.plan_food);
  assert.deepEqual(validateTrip({ name: 'X', participants: 'A\nB', plan: { food: '100' } }).errors, {});
});

test('перевод между участниками уменьшает долг', () => {
  const exp = [{ amount_base: 400, paid_by: 'd', split_among: ALL }];
  // Артём вернул Денису свои 100 USD — он больше никому не должен
  const bal = computeBalances(P, exp, [{ from_id: 'a', to_id: 'd', amount_base: 100 }]);
  assert.equal(bal.get('a'), 0);
  assert.equal(bal.get('d'), 20000);
  const tr = settle(bal);
  assert.equal(tr.length, 2);
  assert.ok(tr.every((t) => t.from !== 'a' && t.to === 'd' && t.cents === 10000));
});

test('частичный перевод: остаток долга остаётся, сумма балансов — ноль', () => {
  const exp = [{ amount_base: 428.57, paid_by: 'd', split_among: ALL }];
  const bal = computeBalances(P, exp, [{ from_id: 'l', to_id: 'd', amount_base: 50 }]);
  const before = computeBalances(P, exp);
  assert.equal(bal.get('l'), before.get('l') + 5000);
  assert.equal([...bal.values()].reduce((s, x) => s + x, 0), 0);
});

test('если отметить все предложенные переводы, все в расчёте', () => {
  const exp = [
    { amount_base: 428.57, paid_by: 'd', split_among: ALL },
    { amount_base: 42.86, paid_by: 'a', split_among: ALL },
    { amount_base: 137.93, paid_by: 't', split_among: ['d', 'l', 't'] },
  ];
  const payments = settle(computeBalances(P, exp)).map((t) => ({ from_id: t.from, to_id: t.to, amount_base: t.cents / 100 }));
  const bal = computeBalances(P, exp, payments);
  assert.ok([...bal.values()].every((v) => v === 0));
  assert.equal(settle(bal).length, 0);
});

test('переводы с чужими участниками или самому себе игнорируются', () => {
  const exp = [{ amount_base: 400, paid_by: 'd', split_among: ALL }];
  const bal = computeBalances(P, exp, [{ from_id: 'zz', to_id: 'd', amount_base: 100 }, { from_id: 'a', to_id: 'a', amount_base: 5 }]);
  assert.deepEqual([...bal], [...computeBalances(P, exp)]);
});

test('валидация перевода', () => {
  const bad = validatePayment({ from_id: 'a', to_id: 'a', amount: '0,001' }, P).errors;
  assert.deepEqual(Object.keys(bad).sort(), ['amount', 'to_id']);
  assert.ok(validatePayment({ from_id: '', to_id: 'zz', amount: '' }, P).errors.from_id);
  const ok = validatePayment({ from_id: 'a', to_id: 'd', amount: '100,5' }, P);
  assert.deepEqual(ok.errors, {});
  assert.equal(ok.value.amount, 100.5);
});

test('2000 случайных поездок: перевод сдвигает баланс только двух участников, ровно на свою сумму', () => {
  let seed = 7; const rnd = (n) => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed % n; };
  for (let k = 0; k < 2000; k++) {
    const n = 2 + rnd(11); const Q = [...Array(n)].map((_, i) => ({ id: 'p' + i }));
    const exp = [...Array(1 + rnd(15))].map(() => {
      const split = Q.filter(() => rnd(10) < 7).map((p) => p.id); if (!split.length) split.push(Q[0].id);
      return { amount_base: (1 + rnd(100000)) / 100, paid_by: Q[rnd(n)].id, split_among: split };
    });
    const before = computeBalances(Q, exp);
    const c = 1 + rnd(5000);
    const after = computeBalances(Q, exp, [{ from_id: 'p0', to_id: 'p1', amount_base: c / 100 }]);
    assert.equal(after.get('p0'), before.get('p0') + c);
    assert.equal(after.get('p1'), before.get('p1') - c);
    for (const p of Q.slice(2)) assert.equal(after.get(p.id), before.get(p.id));
    const all = settle(before).map((t) => ({ from_id: t.from, to_id: t.to, amount_base: t.cents / 100 }));
    assert.ok([...computeBalances(Q, exp, all).values()].every((v) => v === 0));
  }
});

test('перевод в валюте: проверка курса и суммы', () => {
  const ok = validatePayment({ from_id: 'a', to_id: 'd', currency: 'RUB', rate: '80', amount: '8 000' }, P);
  assert.deepEqual(ok.errors, {});
  assert.deepEqual([ok.value.currency, ok.value.amount, ok.value.rate], ['RUB', 8000, 80]);
  assert.ok(validatePayment({ from_id: 'a', to_id: 'd', currency: 'RUB', rate: '0', amount: '10' }, P).errors.rate);
  assert.ok(validatePayment({ from_id: 'a', to_id: 'd', currency: 'GBP', rate: '1', amount: '10' }, P).errors.currency);
  assert.equal(validatePayment({ from_id: 'a', to_id: 'd', currency: 'UZS', rate: '12000', amount: '10' }, P).errors.amount, 'В USD получается меньше цента');
  // для USD курс всегда 1, что бы ни было в поле
  assert.equal(validatePayment({ from_id: 'a', to_id: 'd', currency: 'USD', rate: 'мусор', amount: '5' }, P).value.rate, 1);
});

test('калькулятор: долг в валюте и обратно', () => {
  assert.equal(debtInCurrency(115.36, 80), 9228.8);
  assert.equal(debtInCurrency(115.36, 0.87), 100.36);
  assert.equal(paymentBase(9228.8, 80, 115.36), 115.36);
  assert.equal(paymentBase(5000, 80, 115.36), 62.5);        // частичный перевод
  assert.equal(paymentBase(100.36, 0.87), 115.36);           // без долга — честный пересчёт
});

test('2000 долгов: перевод суммы из калькулятора закрывает долг ровно до цента во всех валютах', () => {
  let seed = 11; const rnd = (n) => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed % n; };
  for (let k = 0; k < 2000; k++) {
    const debt = (1 + rnd(500000)) / 100;
    for (const [cur, rate] of Object.entries(DEFAULT_RATES)) {
      const amount = debtInCurrency(debt, rate);
      assert.equal(paymentBase(amount, rate, debt), debt, `${cur} ${debt}`);
    }
  }
});
