-- =====================================================================
-- Trip Budget — схема данных и серверная логика (Supabase / PostgreSQL)
-- Запускать целиком в Supabase → SQL Editor. Скрипт идемпотентный:
-- повторный запуск пересоздаёт функции, таблицы не трогает.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- Таблицы ---------------------------------------------------

create table if not exists public.trips (
  id            uuid primary key default gen_random_uuid(),
  name          text not null check (char_length(name) between 1 and 80),
  base_currency text not null default 'USD' check (base_currency in ('USD')),
  edit_token    uuid not null default gen_random_uuid() unique,  -- ссылка на редактирование
  view_token    uuid not null default gen_random_uuid() unique,  -- ссылка только для просмотра
  is_demo       boolean not null default false,                  -- учебная запись
  created_at    timestamptz not null default now()
);

create table if not exists public.participants (
  id        uuid primary key default gen_random_uuid(),
  trip_id   uuid not null references public.trips(id) on delete cascade,
  name      text not null check (char_length(name) between 1 and 40),
  position  int  not null,
  unique (trip_id, name)
);

create table if not exists public.budget_plan (
  trip_id      uuid not null references public.trips(id) on delete cascade,
  category     text not null check (category in ('housing','food','transport','fun','other')),
  planned_base numeric(14,2) not null check (planned_base >= 0),
  primary key (trip_id, category)
);

create table if not exists public.expenses (
  id                uuid primary key default gen_random_uuid(),
  trip_id           uuid not null references public.trips(id) on delete cascade,
  client_request_id uuid not null unique,              -- защита от повторной отправки
  title             text not null check (char_length(title) between 1 and 80),
  category          text not null check (category in ('housing','food','transport','fun','other')),
  amount            numeric(16,2) not null check (amount > 0),
  currency          text not null check (currency in ('USD','UZS','TRY','EUR','RUB')),
  rate_to_base      numeric(18,6) not null check (rate_to_base > 0), -- сколько единиц валюты за 1 USD
  amount_base       numeric(14,2) not null check (amount_base > 0),  -- сумма в USD
  paid_by           uuid not null references public.participants(id),
  split_among       uuid[] not null check (cardinality(split_among) >= 1),
  is_demo           boolean not null default false,
  created_at        timestamptz not null default now()
);
create index if not exists expenses_trip_idx on public.expenses(trip_id);

create table if not exists public.events (
  id          bigint generated always as identity primary key,
  trip_id     uuid references public.trips(id) on delete set null,
  session_id  text,
  event_type  text not null check (event_type in (
                'trip_created','trip_opened','expense_added','expense_deleted',
                'plan_updated','settlement_viewed','expense_add_failed',
                'validation_error','duplicate_blocked','view_only_blocked',
                'payment_added','payment_deleted')),
  props       jsonb not null default '{}'::jsonb,
  is_demo     boolean not null default false,
  created_at  timestamptz not null default now()
);
create index if not exists events_type_idx on public.events(event_type, is_demo);

-- Переводы между участниками («Артём перевёл Денису 50 USD»): уменьшают долг,
-- но не считаются расходом поездки и не влияют на план/факт.
create table if not exists public.payments (
  id                uuid primary key default gen_random_uuid(),
  trip_id           uuid not null references public.trips(id) on delete cascade,
  client_request_id uuid not null unique,              -- защита от повторной отправки
  from_id           uuid not null references public.participants(id),  -- кто перевёл
  to_id             uuid not null references public.participants(id),  -- кому
  currency          text not null default 'USD' check (currency in ('USD','UZS','TRY','EUR','RUB')),
  amount            numeric(14,2) not null check (amount > 0),         -- сумма в валюте перевода
  rate_to_base      numeric(18,6) not null default 1 check (rate_to_base > 0), -- сколько единиц валюты за 1 USD
  amount_base       numeric(14,2) not null check (amount_base > 0),    -- сумма в USD, по ней считаются долги
  is_demo           boolean not null default false,
  created_at        timestamptz not null default now(),
  check (from_id <> to_id)
);
create index if not exists payments_trip_idx on public.payments(trip_id);

-- Миграция для базы, где payments уже создана первой версией (только USD).
alter table public.payments add column if not exists currency text not null default 'USD'
  check (currency in ('USD','UZS','TRY','EUR','RUB'));
alter table public.payments add column if not exists amount numeric(14,2);
alter table public.payments add column if not exists rate_to_base numeric(18,6) not null default 1
  check (rate_to_base > 0);
update public.payments set amount = amount_base where amount is null;
alter table public.payments alter column amount set not null;

-- Миграция для уже созданной базы: в events добавились типы payment_added / payment_deleted.
-- Снимаем все старые проверки event_type, как бы они ни назывались, и ставим новую.
do $$
declare c text;
begin
  for c in select conname from pg_constraint
           where conrelid = 'public.events'::regclass and contype = 'c'
             and pg_get_constraintdef(oid) like '%event_type%' loop
    execute format('alter table public.events drop constraint %I', c);
  end loop;
end $$;
alter table public.events add constraint events_event_type_check check (event_type in (
  'trip_created','trip_opened','expense_added','expense_deleted',
  'plan_updated','settlement_viewed','expense_add_failed',
  'validation_error','duplicate_blocked','view_only_blocked',
  'payment_added','payment_deleted'));

-- ---------- Права доступа ---------------------------------------------
-- Прямой доступ к таблицам закрыт: RLS включён, политик для anon нет.
-- Всё чтение и запись идут только через функции ниже, которые проверяют
-- токен поездки (edit_token даёт запись, view_token — только чтение).

alter table public.trips        enable row level security;
alter table public.participants enable row level security;
alter table public.budget_plan  enable row level security;
alter table public.expenses     enable row level security;
alter table public.events       enable row level security;
alter table public.payments     enable row level security;

revoke all on public.trips, public.participants, public.budget_plan,
              public.expenses, public.events, public.payments from anon, authenticated;

-- ---------- Вспомогательная функция -----------------------------------

create or replace function public._trip_role(p_token uuid)
returns table (trip_id uuid, role text, is_demo boolean, base text)
language sql stable security definer set search_path = public as $$
  select t.id, case when t.edit_token = p_token then 'edit' else 'view' end, t.is_demo, t.base_currency
  from trips t
  where t.edit_token = p_token or t.view_token = p_token
  limit 1;
$$;
revoke execute on function public._trip_role(uuid) from public, anon, authenticated;

create or replace function public._check_plan(p_plan jsonb)
returns void language plpgsql immutable as $$
declare k text; v text;
begin
  for k, v in select key, value from jsonb_each_text(coalesce(p_plan, '{}'::jsonb)) loop
    if k not in ('housing','food','transport','fun','other') then
      raise exception 'INVALID:Неизвестная категория плана: %', k;
    end if;
    if v !~ '^\d+(\.\d{1,2})?$' then
      raise exception 'INVALID:План должен быть неотрицательным числом';
    end if;
    if v::numeric > 100000000 then
      raise exception 'INVALID:Слишком большая сумма плана';
    end if;
  end loop;
end $$;
revoke execute on function public._check_plan(jsonb) from public, anon, authenticated;

-- ---------- Создание поездки -------------------------------------------

create or replace function public.create_trip(
  p_name text, p_participants text[], p_plan jsonb default '{}'::jsonb,
  p_is_demo boolean default false, p_session text default null)
returns json language plpgsql security definer set search_path = public as $$
declare
  v_trip  trips;
  v_name  text := btrim(coalesce(p_name, ''));
  v_clean text[];
  v_raw   int;
begin
  if v_name = '' then raise exception 'INVALID:Укажите название поездки'; end if;
  if char_length(v_name) > 80 then raise exception 'INVALID:Название длиннее 80 символов'; end if;

  select count(*) into v_raw from unnest(coalesce(p_participants, '{}')) x where btrim(x) <> '';
  select coalesce(array_agg(n order by ord), '{}') into v_clean
  from (select btrim(x) n, min(o) ord
        from unnest(coalesce(p_participants, '{}')) with ordinality u(x, o)
        where btrim(x) <> '' group by btrim(x)) s;

  if v_raw <> cardinality(v_clean) then raise exception 'INVALID:Имена участников повторяются'; end if;
  if cardinality(v_clean) < 2 then raise exception 'INVALID:Нужно минимум 2 участника'; end if;
  if cardinality(v_clean) > 12 then raise exception 'INVALID:Не больше 12 участников'; end if;
  if exists (select 1 from unnest(v_clean) n where char_length(n) > 40) then
    raise exception 'INVALID:Имя участника длиннее 40 символов';
  end if;
  perform _check_plan(p_plan);

  insert into trips(name, is_demo) values (v_name, coalesce(p_is_demo, false)) returning * into v_trip;

  insert into participants(trip_id, name, position)
  select v_trip.id, n, o from unnest(v_clean) with ordinality u(n, o);

  insert into budget_plan(trip_id, category, planned_base)
  select v_trip.id, key, round(value::numeric, 2)
  from jsonb_each_text(coalesce(p_plan, '{}'::jsonb));

  insert into events(trip_id, session_id, event_type, props, is_demo)
  values (v_trip.id, p_session, 'trip_created',
          jsonb_build_object('participants', cardinality(v_clean),
                             'has_plan', coalesce((select sum(value::numeric) from jsonb_each_text(coalesce(p_plan,'{}'::jsonb))), 0) > 0),
          v_trip.is_demo);

  return json_build_object('trip_id', v_trip.id, 'edit_token', v_trip.edit_token, 'view_token', v_trip.view_token);
end $$;

-- ---------- Чтение поездки ---------------------------------------------

create or replace function public.get_trip(p_token uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare r record;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;

  return json_build_object(
    'role', r.role,
    'trip', (select json_build_object(
               'id', t.id, 'name', t.name, 'base_currency', t.base_currency,
               'is_demo', t.is_demo, 'created_at', t.created_at,
               'edit_token', case when r.role = 'edit' then t.edit_token end,
               'view_token', case when r.role = 'edit' then t.view_token end)
             from trips t where t.id = r.trip_id),
    'participants', coalesce((select json_agg(json_build_object('id', p.id, 'name', p.name) order by p.position)
                              from participants p where p.trip_id = r.trip_id), '[]'::json),
    'plan', coalesce((select json_object_agg(b.category, b.planned_base)
                      from budget_plan b where b.trip_id = r.trip_id), '{}'::json),
    'expenses', coalesce((select json_agg(row_to_json(e) order by e.created_at desc)
                          from (select id, title, category, amount, currency, rate_to_base, amount_base,
                                       paid_by, split_among, created_at
                                from expenses where trip_id = r.trip_id) e), '[]'::json),
    'payments', coalesce((select json_agg(row_to_json(x) order by x.created_at desc)
                          from (select id, from_id, to_id, currency, amount, rate_to_base, amount_base, created_at
                                from payments where trip_id = r.trip_id) x), '[]'::json)
  );
end $$;

-- ---------- Добавление расхода -----------------------------------------

create or replace function public.add_expense(
  p_token uuid, p_request_id uuid, p_title text, p_category text,
  p_amount numeric, p_currency text, p_rate numeric,
  p_paid_by uuid, p_split uuid[], p_session text default null)
returns json language plpgsql security definer set search_path = public as $$
declare
  r       record;
  v_exp   expenses;
  v_title text := btrim(coalesce(p_title, ''));
  v_rate  numeric := p_rate;
  v_count int;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;
  -- событие view_only_blocked пишет клиент через log_event: здесь оно откатилось бы вместе с ошибкой
  if r.role <> 'edit' then raise exception 'FORBIDDEN'; end if;

  -- повторная отправка той же формы
  select * into v_exp from expenses where client_request_id = p_request_id;
  if found then
    insert into events(trip_id, session_id, event_type, props, is_demo)
    values (r.trip_id, p_session, 'duplicate_blocked', '{}', r.is_demo);
    return json_build_object('duplicate', true, 'expense', row_to_json(v_exp));
  end if;

  if v_title = '' then raise exception 'INVALID:Укажите, за что платили'; end if;
  if char_length(v_title) > 80 then raise exception 'INVALID:Описание длиннее 80 символов'; end if;
  if p_category is null or p_category not in ('housing','food','transport','fun','other') then
    raise exception 'INVALID:Выберите категорию'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'INVALID:Сумма должна быть больше нуля'; end if;
  if p_amount > 10000000000 then raise exception 'INVALID:Слишком большая сумма'; end if;
  if p_currency is null or p_currency not in ('USD','UZS','TRY','EUR','RUB') then
    raise exception 'INVALID:Неизвестная валюта'; end if;
  if p_currency = r.base then v_rate := 1; end if;
  if v_rate is null or v_rate <= 0 then raise exception 'INVALID:Курс должен быть больше нуля'; end if;
  if round(p_amount / v_rate, 2) <= 0 then raise exception 'INVALID:Сумма в USD получается меньше цента'; end if;

  if not exists (select 1 from participants where id = p_paid_by and trip_id = r.trip_id) then
    raise exception 'INVALID:Выберите, кто платил'; end if;
  if p_split is null or cardinality(p_split) = 0 then
    raise exception 'INVALID:Отметьте хотя бы одного участника'; end if;
  if (select count(distinct x) from unnest(p_split) x) <> cardinality(p_split)
     or (select count(*) from participants where trip_id = r.trip_id and id = any(p_split)) <> cardinality(p_split) then
    raise exception 'INVALID:Некорректный список участников'; end if;

  select count(*) into v_count from participants where trip_id = r.trip_id;

  begin
    insert into expenses(trip_id, client_request_id, title, category, amount, currency,
                         rate_to_base, amount_base, paid_by, split_among, is_demo)
    values (r.trip_id, p_request_id, v_title, p_category, round(p_amount, 2), p_currency,
            v_rate, round(p_amount / v_rate, 2), p_paid_by, p_split, r.is_demo)
    returning * into v_exp;
  exception when unique_violation then
    select * into v_exp from expenses where client_request_id = p_request_id;
    return json_build_object('duplicate', true, 'expense', row_to_json(v_exp));
  end;

  insert into events(trip_id, session_id, event_type, props, is_demo)
  values (r.trip_id, p_session, 'expense_added',
          jsonb_build_object('expense_id', v_exp.id, 'currency', v_exp.currency,
                             'foreign', v_exp.currency <> r.base,
                             'paid_for_all', cardinality(p_split) = v_count,
                             'split_size', cardinality(p_split),
                             'category', v_exp.category, 'amount_base', v_exp.amount_base),
          r.is_demo);

  return json_build_object('duplicate', false, 'expense', row_to_json(v_exp));
end $$;

-- ---------- Удаление расхода -------------------------------------------

create or replace function public.delete_expense(p_token uuid, p_expense_id uuid, p_session text default null)
returns json language plpgsql security definer set search_path = public as $$
declare r record; v_exp expenses; v_count int;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;
  if r.role <> 'edit' then raise exception 'FORBIDDEN'; end if;

  select count(*) into v_count from participants where trip_id = r.trip_id;
  delete from expenses where id = p_expense_id and trip_id = r.trip_id returning * into v_exp;
  if not found then raise exception 'NOT_FOUND'; end if;

  insert into events(trip_id, session_id, event_type, props, is_demo)
  values (r.trip_id, p_session, 'expense_deleted',
          jsonb_build_object('expense_id', v_exp.id, 'currency', v_exp.currency,
                             'foreign', v_exp.currency <> r.base,
                             'paid_for_all', cardinality(v_exp.split_among) = v_count,
                             'amount_base', v_exp.amount_base),
          r.is_demo);
  return json_build_object('deleted', v_exp.id);
end $$;

-- ---------- Перевод между участниками -----------------------------------

-- Старая версия (только USD) заменяется версией с валютой и курсом.
drop function if exists public.add_payment(uuid, uuid, uuid, uuid, numeric, text);

-- p_amount — сумма в валюте p_currency, p_rate — сколько единиц валюты за 1 USD.
-- p_amount_base (необязательно): точная сумма в USD, когда перевод закрывает долг целиком.
-- Принимается, только если отличается от p_amount / p_rate не больше чем на 1 цент;
-- иначе сервер считает сам. Это нужно, чтобы после округления не оставался долг в 0,01 USD.
create or replace function public.add_payment(
  p_token uuid, p_request_id uuid, p_from uuid, p_to uuid, p_amount numeric,
  p_currency text default 'USD', p_rate numeric default 1, p_amount_base numeric default null,
  p_session text default null)
returns json language plpgsql security definer set search_path = public as $$
declare r record; v_pay payments; v_rate numeric := p_rate; v_base numeric;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;
  if r.role <> 'edit' then raise exception 'FORBIDDEN'; end if;

  -- повторная отправка той же формы
  select * into v_pay from payments where client_request_id = p_request_id;
  if found then
    insert into events(trip_id, session_id, event_type, props, is_demo)
    values (r.trip_id, p_session, 'duplicate_blocked', '{"form":"payment"}', r.is_demo);
    return json_build_object('duplicate', true, 'payment', row_to_json(v_pay));
  end if;

  if not exists (select 1 from participants where id = p_from and trip_id = r.trip_id) then
    raise exception 'INVALID:Выберите, кто перевёл'; end if;
  if not exists (select 1 from participants where id = p_to and trip_id = r.trip_id) then
    raise exception 'INVALID:Выберите, кому перевели'; end if;
  if p_from = p_to then raise exception 'INVALID:Нельзя перевести самому себе'; end if;
  if p_amount is null or round(p_amount, 2) <= 0 then raise exception 'INVALID:Сумма должна быть больше нуля'; end if;
  if p_amount > 10000000000 then raise exception 'INVALID:Слишком большая сумма'; end if;
  if p_currency is null or p_currency not in ('USD','UZS','TRY','EUR','RUB') then
    raise exception 'INVALID:Выберите валюту'; end if;
  if p_currency = r.base then v_rate := 1; end if;
  if v_rate is null or v_rate <= 0 then raise exception 'INVALID:Курс должен быть больше нуля'; end if;
  v_base := round(round(p_amount, 2) / v_rate, 2);
  if p_amount_base is not null and abs(p_amount_base - round(p_amount, 2) / v_rate) <= 0.01 then
    v_base := round(p_amount_base, 2);
  end if;
  if v_base <= 0 then raise exception 'INVALID:Сумма в USD получается меньше цента'; end if;
  if v_base > 100000000 then raise exception 'INVALID:Слишком большая сумма'; end if;

  begin
    insert into payments(trip_id, client_request_id, from_id, to_id, currency, amount, rate_to_base, amount_base, is_demo)
    values (r.trip_id, p_request_id, p_from, p_to, p_currency, round(p_amount, 2), v_rate, v_base, r.is_demo)
    returning * into v_pay;
  exception when unique_violation then
    select * into v_pay from payments where client_request_id = p_request_id;
    return json_build_object('duplicate', true, 'payment', row_to_json(v_pay));
  end;

  insert into events(trip_id, session_id, event_type, props, is_demo)
  values (r.trip_id, p_session, 'payment_added',
          jsonb_build_object('payment_id', v_pay.id, 'amount_base', v_pay.amount_base,
                             'currency', v_pay.currency, 'foreign', v_pay.currency <> r.base), r.is_demo);

  return json_build_object('duplicate', false, 'payment', row_to_json(v_pay));
end $$;

create or replace function public.delete_payment(p_token uuid, p_payment_id uuid, p_session text default null)
returns json language plpgsql security definer set search_path = public as $$
declare r record; v_pay payments;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;
  if r.role <> 'edit' then raise exception 'FORBIDDEN'; end if;

  delete from payments where id = p_payment_id and trip_id = r.trip_id returning * into v_pay;
  if not found then raise exception 'NOT_FOUND'; end if;

  insert into events(trip_id, session_id, event_type, props, is_demo)
  values (r.trip_id, p_session, 'payment_deleted',
          jsonb_build_object('payment_id', v_pay.id, 'amount_base', v_pay.amount_base), r.is_demo);
  return json_build_object('deleted', v_pay.id);
end $$;

-- ---------- Изменение плана бюджета ------------------------------------

create or replace function public.update_plan(p_token uuid, p_plan jsonb, p_session text default null)
returns json language plpgsql security definer set search_path = public as $$
declare r record;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;
  if r.role <> 'edit' then raise exception 'FORBIDDEN'; end if;
  perform _check_plan(p_plan);

  delete from budget_plan where trip_id = r.trip_id;
  insert into budget_plan(trip_id, category, planned_base)
  select r.trip_id, key, round(value::numeric, 2) from jsonb_each_text(coalesce(p_plan, '{}'::jsonb));

  insert into events(trip_id, session_id, event_type, props, is_demo)
  values (r.trip_id, p_session, 'plan_updated', jsonb_build_object('plan', p_plan), r.is_demo);
  return json_build_object('ok', true);
end $$;

-- ---------- События со стороны клиента ---------------------------------

create or replace function public.log_event(
  p_type text, p_token uuid default null, p_props jsonb default '{}'::jsonb, p_session text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_trip uuid; v_demo boolean := false;
begin
  if p_type not in ('trip_opened','settlement_viewed','expense_add_failed','validation_error','view_only_blocked') then
    raise exception 'INVALID:Неизвестное событие';
  end if;
  if pg_column_size(coalesce(p_props, '{}'::jsonb)) > 2000 then
    raise exception 'INVALID:Слишком большие свойства события';
  end if;
  if p_token is not null then
    select t.trip_id, t.is_demo into v_trip, v_demo from _trip_role(p_token) t;
  end if;

  insert into events(trip_id, session_id, event_type, props, is_demo)
  values (v_trip, left(p_session, 64), p_type, coalesce(p_props, '{}'::jsonb), coalesce(v_demo, false));
end $$;

-- ---------- Метрики для панели -----------------------------------------
-- p_demo: false — фактические записи, true — учебные, null — все.
-- Каждая метрика считается двумя способами: по журналу событий и по
-- исходным таблицам, чтобы панель могла показать сверку.

create or replace function public.get_metrics(p_demo boolean default false)
returns json language sql stable security definer set search_path = public as $$
  with ev as (select * from events where p_demo is null or is_demo = p_demo),
       tr as (select * from trips  where p_demo is null or is_demo = p_demo),
       ex as (select e.*, t.base_currency,
                     (select count(*) from participants p where p.trip_id = e.trip_id) as pcount
              from expenses e join trips t on t.id = e.trip_id
              where p_demo is null or e.is_demo = p_demo),
       fact as (select trip_id, category, sum(amount_base) s from ex group by trip_id, category),
       planned as (select b.* from budget_plan b join tr on tr.id = b.trip_id),
       pay as (select * from payments where p_demo is null or is_demo = p_demo)
  select json_build_object(
    'generated_at',            now(),
    'trips_created_events',    (select count(*) from ev where event_type = 'trip_created'),
    'trips_table',             (select count(*) from tr),
    'expenses_added_events',   (select count(*) from ev where event_type = 'expense_added'),
    'expenses_deleted_events', (select count(*) from ev where event_type = 'expense_deleted'),
    'expenses_table',          (select count(*) from ex),
    'foreign_added_events',    (select count(*) from ev where event_type = 'expense_added'   and (props->>'foreign')::boolean),
    'foreign_deleted_events',  (select count(*) from ev where event_type = 'expense_deleted' and (props->>'foreign')::boolean),
    'foreign_table',           (select count(*) from ex where currency <> base_currency),
    'pfa_added_events',        (select count(*) from ev where event_type = 'expense_added'   and (props->>'paid_for_all')::boolean),
    'pfa_deleted_events',      (select count(*) from ev where event_type = 'expense_deleted' and (props->>'paid_for_all')::boolean),
    'pfa_table',               (select count(*) from ex where cardinality(split_among) = pcount),
    'trips_with_expense',      (select count(distinct trip_id) from ex),
    'trips_with_settlement',   (select count(distinct ev.trip_id) from ev
                                 where event_type = 'settlement_viewed'
                                   and ev.trip_id in (select trip_id from ex)),
    'trips_with_plan',         (select count(*) from (select trip_id from planned group by trip_id having sum(planned_base) > 0) s),
    'trips_over_plan',         (select count(distinct p.trip_id) from planned p
                                 join fact f on f.trip_id = p.trip_id and f.category = p.category
                                 where p.planned_base > 0 and f.s > p.planned_base),
    'save_failed',             (select count(*) from ev where event_type = 'expense_add_failed'),
    'validation_errors',       (select count(*) from ev where event_type = 'validation_error'),
    'duplicates_blocked',      (select count(*) from ev where event_type = 'duplicate_blocked'),
    'view_only_blocked',       (select count(*) from ev where event_type = 'view_only_blocked'),
    'payments_added_events',   (select count(*) from ev where event_type = 'payment_added'),
    'payments_deleted_events', (select count(*) from ev where event_type = 'payment_deleted'),
    'payments_table',          (select count(*) from pay),
    'trips_with_payment',      (select count(distinct pay.trip_id) from pay
                                 where pay.trip_id in (select ev.trip_id from ev where event_type = 'settlement_viewed')),
    'currencies',              coalesce((select json_object_agg(currency, c)
                                         from (select currency, count(*) c from ex group by currency) s), '{}'::json),
    'events_by_type',          coalesce((select json_object_agg(event_type, c)
                                         from (select event_type, count(*) c from ev group by event_type) s), '{}'::json)
  );
$$;

create or replace function public.get_events(p_demo boolean default false, p_limit int default 50)
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(x order by x.id desc), '[]'::json) from (
    select id, event_type, props, is_demo, created_at, left(trip_id::text, 8) as trip
    from events
    where p_demo is null or is_demo = p_demo
    order by id desc
    limit least(greatest(coalesce(p_limit, 50), 1), 200)
  ) x;
$$;

-- ---------- Кто может вызывать функции ---------------------------------
grant execute on function public.create_trip(text, text[], jsonb, boolean, text)                         to anon, authenticated;
grant execute on function public.get_trip(uuid)                                                          to anon, authenticated;
grant execute on function public.add_expense(uuid, uuid, text, text, numeric, text, numeric, uuid, uuid[], text) to anon, authenticated;
grant execute on function public.delete_expense(uuid, uuid, text)                                        to anon, authenticated;
grant execute on function public.add_payment(uuid, uuid, uuid, uuid, numeric, text, numeric, numeric, text) to anon, authenticated;
grant execute on function public.delete_payment(uuid, uuid, text)                                        to anon, authenticated;
grant execute on function public.update_plan(uuid, jsonb, text)                                          to anon, authenticated;
grant execute on function public.log_event(text, uuid, jsonb, text)                                      to anon, authenticated;
grant execute on function public.get_metrics(boolean)                                                    to anon, authenticated;
grant execute on function public.get_events(boolean, int)                                                to anon, authenticated;

notify pgrst, 'reload schema';
