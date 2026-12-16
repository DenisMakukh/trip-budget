-- =====================================================================
-- Trip Budget — схема данных и серверная логика (Supabase / PostgreSQL)
-- Запускать целиком в Supabase → SQL Editor. Скрипт идемпотентный:
-- повторный запуск пересоздаёт функции, таблицы не трогает.
-- =====================================================================

create extension if not exists pgcrypto;
-- pg_net: HTTP-запросы из базы (отправка сообщения в Telegram). На Supabase есть, нужно только включить.
create extension if not exists pg_net;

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
                'payment_added','payment_deleted',
                'telegram_requested','telegram_sent','telegram_failed','telegram_linked')),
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

-- Журнал отправок в Telegram: одна строка = один итог долгов, отправленный в чат.
-- idem_key — ключ повтора: та же поездка и тот же набор долгов дают тот же ключ,
-- поэтому повторное нажатие не создаёт второе сообщение.
create table if not exists public.telegram_log (
  id            bigserial primary key,
  trip_id       uuid not null references public.trips(id) on delete cascade,
  idem_key      text not null unique,
  status        text not null check (status in ('pending','sent','failed')),
  attempts      int  not null default 1,
  request_id    bigint,                      -- id запроса в pg_net (net._http_response.id)
  tg_message_id bigint,                      -- номер сообщения в Telegram, если доставлено
  error         text,                        -- причина ошибки от Telegram или сети
  test_error    boolean not null default false, -- последняя попытка была учебной проверкой ошибки
  text          text not null,               -- что ушло в чат
  transfers     jsonb not null,
  is_demo       boolean not null default false,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  sent_at       timestamptz
);
create index if not exists telegram_log_trip_idx on public.telegram_log(trip_id, id desc);
-- куда ушло сообщение (null — тестовый чат команды из Vault, для учебных поездок)
alter table public.telegram_log add column if not exists chat_id text;

-- Свой Telegram-чат у каждой поездки: пользователь добавляет бота в группу по ссылке
-- t.me/<бот>?startgroup=<код>, бот получает «/start <код>», сервер запоминает чат.
alter table public.trips add column if not exists tg_chat_id          text;
alter table public.trips add column if not exists tg_chat_title       text;
alter table public.trips add column if not exists tg_link_code        text;
alter table public.trips add column if not exists tg_link_started_at  timestamptz;
create unique index if not exists trips_tg_link_code_idx on public.trips(tg_link_code) where tg_link_code is not null;

-- Состояние чтения входящих сообщений бота (getUpdates): одна строка.
create table if not exists public.telegram_poll (
  id           int primary key default 1 check (id = 1),
  next_offset  bigint not null default 0,
  request_id   bigint,
  requested_at timestamptz
);
insert into public.telegram_poll(id) values (1) on conflict do nothing;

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
  'payment_added','payment_deleted',
  'telegram_requested','telegram_sent','telegram_failed','telegram_linked'));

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
alter table public.telegram_log enable row level security;
alter table public.telegram_poll enable row level security;

revoke all on public.trips, public.participants, public.budget_plan,
              public.expenses, public.events, public.payments, public.telegram_log,
              public.telegram_poll from anon, authenticated;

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

-- ---------- Интеграция с Telegram: итог долгов в чат --------------------
-- Настройки хранятся в Supabase Vault (Project Settings → Vault), не в коде:
--   telegram_bot_token — токен бота от @BotFather
--   telegram_chat_id   — id тестового чата команды (для учебных поездок без своего чата)
-- Свой чат поездка подключает сама: telegram_link_start → бот в группе → telegram_chat.
-- Процесс: кнопка в поездке → проверка прав и долгов → запись в журнал (pending)
--          → HTTP-запрос sendMessage через pg_net → проверка ответа (sent / failed).

create or replace function public._tg_setting(p_name text)
returns text language sql stable security definer set search_path = public as $$
  select decrypted_secret from vault.decrypted_secrets where name = p_name limit 1;
$$;
revoke execute on function public._tg_setting(text) from public, anon, authenticated;

-- 1234.5 → «1 234,5», 40 → «40»: как fmt() на сайте
create or replace function public._fmt_usd(p_cents bigint)
returns text language sql immutable as $$
  select regexp_replace(
           replace(regexp_replace(to_char(p_cents / 100.0, 'FM999999999990.00'), '\.?0+$', ''), '.', ','),
           '(\d)(?=(\d{3})+(,|$))', '\1 ', 'g') || ' USD';
$$;

-- Отправить (или повторить) одну попытку: запрос в Telegram через pg_net.
create or replace function public._tg_fire(p_id bigint, p_test_error boolean)
returns void language plpgsql security definer set search_path = public as $$
declare v_token text := _tg_setting('telegram_bot_token');
        v_chat  text; v_text text; v_req bigint;
begin
  select text, chat_id into v_text, v_chat from telegram_log where id = p_id;
  v_chat := coalesce(v_chat, _tg_setting('telegram_chat_id'));
  if v_token is null or v_chat is null then
    raise exception 'TG_NOT_CONFIGURED';
  end if;
  -- учебная проверка ошибки: несуществующий чат, Telegram честно ответит ошибкой
  if p_test_error then v_chat := '0'; end if;
  v_req := net.http_post(
    url := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
    body := jsonb_build_object('chat_id', v_chat, 'text', v_text, 'disable_web_page_preview', true),
    headers := '{"Content-Type": "application/json"}'::jsonb,
    timeout_milliseconds := 8000);
  update telegram_log set request_id = v_req, status = 'pending', error = null,
                          test_error = p_test_error, updated_at = now()
  where id = p_id;
end $$;
revoke execute on function public._tg_fire(bigint, boolean) from public, anon, authenticated;

-- Проверить ответ Telegram по попытке и записать итог. Возвращает строку журнала для сайта.
create or replace function public._tg_resolve(p_id bigint)
returns json language plpgsql security definer set search_path = public as $$
declare l telegram_log; r record; v_body jsonb;
begin
  select * into l from telegram_log where id = p_id;
  if l.status = 'pending' and l.request_id is not null then
    select * into r from net._http_response where id = l.request_id;
    if found then
      begin v_body := r.content::jsonb; exception when others then v_body := null; end;
      if coalesce(r.timed_out, false) or r.error_msg is not null then
        update telegram_log set status = 'failed', updated_at = now(),
               error = coalesce(r.error_msg, 'Telegram не ответил вовремя') where id = p_id;
      elsif r.status_code = 200 and coalesce((v_body->>'ok')::boolean, false) then
        update telegram_log set status = 'sent', updated_at = now(), sent_at = now(), error = null,
               tg_message_id = (v_body #>> '{result,message_id}')::bigint where id = p_id;
      else
        update telegram_log set status = 'failed', updated_at = now(),
               error = coalesce(v_body->>'description', 'HTTP ' || r.status_code) where id = p_id;
        -- группу превратили в супергруппу: у чата новый id, запоминаем его для повтора
        if v_body #>> '{parameters,migrate_to_chat_id}' is not null and l.chat_id is not null then
          update trips set tg_chat_id = v_body #>> '{parameters,migrate_to_chat_id}'
          where id = l.trip_id and tg_chat_id = l.chat_id;
          update telegram_log set chat_id = v_body #>> '{parameters,migrate_to_chat_id}',
                 error = error || ' — id чата обновлён, нажмите «Повторить»' where id = p_id;
        end if;
      end if;
      select * into l from telegram_log where id = p_id;
      insert into events(trip_id, event_type, props, is_demo)
      values (l.trip_id, case when l.status = 'sent' then 'telegram_sent' else 'telegram_failed' end,
              jsonb_build_object('log_id', l.id, 'attempt', l.attempts, 'message_id', l.tg_message_id,
                                 'error', l.error, 'test_error', l.test_error), l.is_demo);
    elsif l.updated_at < now() - interval '60 seconds' then
      update telegram_log set status = 'failed', updated_at = now(), error = 'Нет ответа от Telegram за 60 секунд'
      where id = p_id;
      select * into l from telegram_log where id = p_id;
      insert into events(trip_id, event_type, props, is_demo)
      values (l.trip_id, 'telegram_failed', jsonb_build_object('log_id', l.id, 'attempt', l.attempts, 'error', l.error), l.is_demo);
    end if;
  end if;
  return json_build_object('id', l.id, 'status', l.status, 'attempts', l.attempts,
                           'message_id', l.tg_message_id, 'error', l.error, 'test_error', l.test_error,
                           'created_at', l.created_at, 'sent_at', l.sent_at, 'text', l.text);
end $$;
revoke execute on function public._tg_resolve(bigint) from public, anon, authenticated;

-- Главная функция: «Отправить итог в Telegram».
-- p_transfers — долги, как их показывает сайт: [{"from": uuid, "to": uuid, "cents": 8991}, ...].
-- Сервер не верит им на слово: пересчитывает баланс каждого участника по расходам и переводам
-- и сверяет с точностью до 2 центов (округление). Иначе в чат можно было бы отправить выдуманные долги.
-- p_test_error — только для учебных поездок: отправить в несуществующий чат, чтобы показать обработку ошибки.
create or replace function public.telegram_send(
  p_token uuid, p_transfers jsonb, p_test_error boolean default false, p_session text default null)
returns json language plpgsql security definer set search_path = public as $$
declare r record; t trips; l telegram_log; v_key text; v_text text; v_line text;
        v_canon jsonb; v_bad int; v_payments int; v_chat text;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;
  if r.role <> 'edit' then raise exception 'FORBIDDEN'; end if;
  -- куда отправлять: свой чат поездки; учебная поездка без своего чата — тестовый чат команды
  select * into t from trips where id = r.trip_id;
  v_chat := t.tg_chat_id;
  if v_chat is null and not r.is_demo then raise exception 'TG_NO_CHAT'; end if;
  if coalesce(p_test_error, false) and not r.is_demo then
    raise exception 'INVALID:Проверку ошибки можно запускать только на учебной поездке';
  end if;
  if p_transfers is null or jsonb_typeof(p_transfers) <> 'array' or jsonb_array_length(p_transfers) > 50 then
    raise exception 'INVALID:Неверный список долгов';
  end if;

  -- долги: формат, участники этой поездки, суммы
  if exists (select 1 from jsonb_array_elements(p_transfers) x
             where jsonb_typeof(x->'cents') <> 'number' or (x->>'cents')::numeric <= 0
                or (x->>'cents')::numeric <> trunc((x->>'cents')::numeric)
                or x->>'from' = x->>'to'
                or not exists (select 1 from participants p where p.trip_id = r.trip_id and p.id::text = x->>'from')
                or not exists (select 1 from participants p where p.trip_id = r.trip_id and p.id::text = x->>'to')) then
    raise exception 'INVALID:Долги не совпадают с участниками поездки';
  end if;

  -- сверка с пересчётом на сервере
  with bal as (
    select p.id,
      coalesce((select sum(e.amount_base) from expenses e where e.trip_id = r.trip_id and e.paid_by = p.id), 0)
      - coalesce((select sum(e.amount_base / (select count(*) from unnest(e.split_among) s
                                              join participants q on q.id = s and q.trip_id = r.trip_id))
                  from expenses e where e.trip_id = r.trip_id and p.id = any(e.split_among)), 0)
      + coalesce((select sum(m.amount_base) from payments m where m.trip_id = r.trip_id and m.from_id = p.id), 0)
      - coalesce((select sum(m.amount_base) from payments m where m.trip_id = r.trip_id and m.to_id = p.id), 0)
      as raw
    from participants p where p.trip_id = r.trip_id
  ), net as (
    select p.id,
      coalesce((select sum((x->>'cents')::bigint) from jsonb_array_elements(p_transfers) x where x->>'to' = p.id::text), 0)
      - coalesce((select sum((x->>'cents')::bigint) from jsonb_array_elements(p_transfers) x where x->>'from' = p.id::text), 0)
      as cents
    from participants p where p.trip_id = r.trip_id
  )
  select count(*) into v_bad from bal join net using (id) where abs(round(bal.raw * 100) - net.cents) > 2;
  if v_bad > 0 then
    raise exception 'INVALID:Долги устарели: обновите страницу и нажмите «Рассчитать долги» ещё раз';
  end if;

  -- ключ повтора: поездка + отсортированный набор долгов
  select coalesce(jsonb_agg(jsonb_build_object('from', x->>'from', 'to', x->>'to', 'cents', (x->>'cents')::bigint)
                            order by x->>'from', x->>'to'), '[]'::jsonb)
  into v_canon from jsonb_array_elements(p_transfers) x;
  -- тот же итог в другой чат — уже другое действие, поэтому чат входит в ключ
  v_key := md5(r.trip_id::text || coalesce(':' || v_chat, '') || ':' || v_canon::text);

  select * into l from telegram_log where idem_key = v_key;
  if found then
    if l.status in ('sent', 'pending') then
      -- то же самое действие ещё раз: второе сообщение не отправляем
      insert into events(trip_id, session_id, event_type, props, is_demo)
      values (r.trip_id, left(p_session, 64), 'duplicate_blocked',
              jsonb_build_object('form', 'telegram', 'log_id', l.id, 'status', l.status), r.is_demo);
      return json_build_object('duplicate', true, 'log', _tg_resolve(l.id));
    end if;
    -- прошлая попытка с ошибкой: повторяем ту же запись журнала
    update telegram_log set attempts = attempts + 1, updated_at = now() where id = l.id;
    perform _tg_fire(l.id, coalesce(p_test_error, false));
    insert into events(trip_id, session_id, event_type, props, is_demo)
    values (r.trip_id, left(p_session, 64), 'telegram_requested',
            jsonb_build_object('log_id', l.id, 'attempt', l.attempts + 1, 'test_error', coalesce(p_test_error, false)), r.is_demo);
    return json_build_object('duplicate', false, 'retry', true, 'log', _tg_resolve(l.id));
  end if;

  -- текст сообщения
  select count(*) into v_payments from payments where trip_id = r.trip_id;
  select string_agg('• ' || pf.name || ' → ' || pt.name || ': ' || _fmt_usd((x->>'cents')::bigint), E'\n'
                    order by (x->>'cents')::bigint desc)
  into v_line
  from jsonb_array_elements(p_transfers) x
  join participants pf on pf.id::text = x->>'from'
  join participants pt on pt.id::text = x->>'to';
  v_text := '💸 Бюджет поездки «' || t.name || '»' || E'\n\n'
    || case when v_line is null then 'Все в расчёте — никто никому не должен.'
            else 'Кто кому сколько должен:' || E'\n' || v_line end
    || case when v_payments > 0 then E'\n\n' || 'Уже учтено переводов: ' || v_payments else '' end
    || E'\n\n' || 'Посмотреть расходы: https://denismakukh.github.io/trip-budget/#/t/' || t.view_token;

  insert into telegram_log(trip_id, idem_key, status, text, transfers, is_demo, test_error, chat_id)
  values (r.trip_id, v_key, 'pending', v_text, v_canon, r.is_demo, coalesce(p_test_error, false), v_chat)
  returning * into l;
  perform _tg_fire(l.id, coalesce(p_test_error, false));
  insert into events(trip_id, session_id, event_type, props, is_demo)
  values (r.trip_id, left(p_session, 64), 'telegram_requested',
          jsonb_build_object('log_id', l.id, 'attempt', 1, 'transfers', jsonb_array_length(v_canon),
                             'test_error', coalesce(p_test_error, false)), r.is_demo);
  return json_build_object('duplicate', false, 'retry', false, 'log', _tg_resolve(l.id));
end $$;

-- Статус последней отправки поездки (сайт опрашивает, пока статус «pending»).
create or replace function public.telegram_status(p_token uuid, p_log_id bigint default null)
returns json language plpgsql security definer set search_path = public as $$
declare r record; v_id bigint;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;
  -- последняя отправка в чат, который подключён сейчас (после смены чата старый статус не показываем)
  select l.id into v_id from telegram_log l join trips t on t.id = l.trip_id
  where l.trip_id = r.trip_id
    and (l.id = p_log_id or (p_log_id is null and l.chat_id is not distinct from t.tg_chat_id))
  order by l.id desc limit 1;
  if v_id is null then return null; end if;
  return _tg_resolve(v_id);
end $$;

-- ---------- Свой чат поездки ------------------------------------------
-- 1. telegram_link_start: код подключения → сайт открывает t.me/<бот>?startgroup=<код>.
-- 2. Пользователь выбирает группу, Telegram добавляет туда бота и пишет от имени
--    пользователя «/start@<бот> <код>».
-- 3. telegram_chat (сайт спрашивает раз в 2 с): _tg_poll читает новые сообщения бота
--    через getUpdates (pg_net), находит код и запоминает чат за поездкой.
create or replace function public.telegram_link_start(p_token uuid, p_session text default null)
returns json language plpgsql security definer set search_path = public as $$
declare r record; v_code text;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;
  if r.role <> 'edit' then raise exception 'FORBIDDEN'; end if;
  if _tg_setting('telegram_bot_token') is null then raise exception 'TG_NOT_CONFIGURED'; end if;
  v_code := 'tb' || replace(gen_random_uuid()::text, '-', '');
  update trips set tg_link_code = v_code, tg_link_started_at = now() where id = r.trip_id;
  perform _tg_poll();
  return json_build_object('code', v_code);
end $$;

create or replace function public._tg_poll()
returns void language plpgsql security definer set search_path = public as $$
declare s telegram_poll; resp record; v_body jsonb; u jsonb; m jsonb; v_code text; v_trip trips;
        v_token text := _tg_setting('telegram_bot_token'); v_max bigint; v_req bigint;
begin
  if v_token is null then raise exception 'TG_NOT_CONFIGURED'; end if;
  select * into s from telegram_poll where id = 1 for update;
  if s.request_id is not null then
    select * into resp from net._http_response where id = s.request_id;
    if found then
      begin v_body := resp.content::jsonb; exception when others then v_body := null; end;
      if resp.status_code = 200 and coalesce((v_body->>'ok')::boolean, false) then
        v_max := s.next_offset - 1;
        for u in select * from jsonb_array_elements(v_body->'result') loop
          v_max := greatest(v_max, (u->>'update_id')::bigint);
          m := u->'message';
          continue when m is null;
          v_code := substring(m->>'text' from '^/start(?:@[A-Za-z0-9_]+)?\s+(tb[0-9a-f]{32})');
          continue when v_code is null;
          update trips set tg_chat_id = m #>> '{chat,id}',
                           tg_chat_title = coalesce(m #>> '{chat,title}', m #>> '{chat,first_name}', 'Telegram-чат'),
                           tg_link_code = null, tg_link_started_at = null
          where tg_link_code = v_code
          returning * into v_trip;
          continue when not found;
          insert into events(trip_id, event_type, props, is_demo)
          values (v_trip.id, 'telegram_linked', jsonb_build_object('chat_type', m #>> '{chat,type}'), v_trip.is_demo);
          perform net.http_post(
            url := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
            body := jsonb_build_object('chat_id', v_trip.tg_chat_id, 'disable_web_page_preview', true,
              'text', '✅ Чат подключён к поездке «' || v_trip.name || '». Сюда будут приходить итоги: кто кому сколько должен.'),
            headers := '{"Content-Type": "application/json"}'::jsonb, timeout_milliseconds := 8000);
        end loop;
        update telegram_poll set next_offset = v_max + 1, request_id = null where id = 1;
      else
        update telegram_poll set request_id = null where id = 1;   -- ошибка Telegram: спросим ещё раз
      end if;
      s.request_id := null;
    elsif s.requested_at < now() - interval '20 seconds' then
      update telegram_poll set request_id = null where id = 1;
      s.request_id := null;
    end if;
  end if;
  -- новый запрос, только если кто-то сейчас подключает чат
  if s.request_id is null and exists (select 1 from trips where tg_link_code is not null
                                        and tg_link_started_at > now() - interval '30 minutes') then
    select next_offset into s.next_offset from telegram_poll where id = 1;
    v_req := net.http_post(
      url := 'https://api.telegram.org/bot' || v_token || '/getUpdates',
      body := jsonb_build_object('offset', s.next_offset, 'timeout', 0, 'allowed_updates', jsonb_build_array('message')),
      headers := '{"Content-Type": "application/json"}'::jsonb, timeout_milliseconds := 8000);
    update telegram_poll set request_id = v_req, requested_at = now() where id = 1;
  end if;
end $$;
revoke execute on function public._tg_poll() from public, anon, authenticated;

-- Какой чат подключён к поездке. Пока идёт подключение — заодно проверяет новые сообщения бота.
create or replace function public.telegram_chat(p_token uuid)
returns json language plpgsql security definer set search_path = public as $$
declare r record; t trips; v_waiting boolean;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;
  if r.role <> 'edit' then raise exception 'FORBIDDEN'; end if;
  select * into t from trips where id = r.trip_id;
  v_waiting := t.tg_link_code is not null and t.tg_link_started_at > now() - interval '30 minutes';
  if v_waiting then
    perform _tg_poll();
    select * into t from trips where id = r.trip_id;
    v_waiting := t.tg_link_code is not null;
  end if;
  return json_build_object('linked', t.tg_chat_id is not null, 'title', t.tg_chat_title,
                           'waiting', v_waiting, 'team_chat', r.is_demo and t.tg_chat_id is null);
end $$;

-- Отключить свой чат (итоги учебной поездки снова пойдут в тестовый чат команды).
create or replace function public.telegram_unlink(p_token uuid)
returns json language plpgsql security definer set search_path = public as $$
declare r record;
begin
  select * into r from _trip_role(p_token);
  if r.trip_id is null then raise exception 'TRIP_NOT_FOUND'; end if;
  if r.role <> 'edit' then raise exception 'FORBIDDEN'; end if;
  update trips set tg_chat_id = null, tg_chat_title = null, tg_link_code = null, tg_link_started_at = null
  where id = r.trip_id;
  return json_build_object('linked', false, 'team_chat', r.is_demo);
end $$;

-- Для панели метрик: журнал отправок (текст сообщения — только у учебных поездок).
create or replace function public.get_telegram_log(p_demo boolean default false, p_limit int default 30)
returns json language plpgsql security definer set search_path = public as $$
declare v_id bigint;
begin
  for v_id in select id from telegram_log where status = 'pending' loop
    perform _tg_resolve(v_id);
  end loop;
  return (select coalesce(json_agg(x order by x.id desc), '[]'::json) from (
    select id, left(trip_id::text, 8) as trip, status, attempts, tg_message_id as message_id, error,
           test_error, is_demo, created_at, sent_at, case when is_demo then text end as text
    from telegram_log
    where p_demo is null or is_demo = p_demo
    order by id desc
    limit least(greatest(coalesce(p_limit, 30), 1), 100)) x);
end $$;

-- Для панели метрик: сводка по интеграции и сверка журнала с событиями.
create or replace function public.get_telegram_stats(p_demo boolean default false)
returns json language sql stable security definer set search_path = public as $$
  with lg as (select * from telegram_log where p_demo is null or is_demo = p_demo),
       ev as (select * from events where p_demo is null or is_demo = p_demo)
  select json_build_object(
    'log_rows',          (select count(*) from lg),
    'log_sent',          (select count(*) from lg where status = 'sent'),
    'log_failed',        (select count(*) from lg where status = 'failed'),
    'log_pending',       (select count(*) from lg where status = 'pending'),
    'log_retried',       (select count(*) from lg where attempts > 1),
    'ev_requested',      (select count(*) from ev where event_type = 'telegram_requested'),
    'ev_sent',           (select count(*) from ev where event_type = 'telegram_sent'),
    'ev_failed',         (select count(*) from ev where event_type = 'telegram_failed'),
    'ev_duplicates',     (select count(*) from ev where event_type = 'duplicate_blocked' and props->>'form' = 'telegram'),
    'attempts_total',    (select coalesce(sum(attempts), 0) from lg),
    'trips_with_settlement', (select count(distinct trip_id) from ev where event_type = 'settlement_viewed'),
    'trips_sent',        (select count(distinct trip_id) from lg where status = 'sent')
  );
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
grant execute on function public.telegram_send(uuid, jsonb, boolean, text)                               to anon, authenticated;
grant execute on function public.telegram_status(uuid, bigint)                                           to anon, authenticated;
grant execute on function public.get_telegram_log(boolean, int)                                          to anon, authenticated;
grant execute on function public.get_telegram_stats(boolean)                                             to anon, authenticated;
grant execute on function public.telegram_link_start(uuid, text)                                         to anon, authenticated;
grant execute on function public.telegram_chat(uuid)                                                     to anon, authenticated;
grant execute on function public.telegram_unlink(uuid)                                                   to anon, authenticated;

-- ---------- Настройки Telegram ----------------------------------------
-- Вставьте токен бота и id чата вместо пустых строк в своей копии файла
-- (не коммитьте их в репозиторий). Пустые значения пропускаются: тогда
-- настройки можно добавить позже в Supabase → Integrations → Vault.
do $$
declare
  v_token text := '';   -- токен от @BotFather, например 123456789:AA...
  v_chat  text := '';   -- id чата, например -1001234567890
  v_id uuid;
begin
  if v_token <> '' then
    select id into v_id from vault.secrets where name = 'telegram_bot_token';
    if v_id is null then perform vault.create_secret(v_token, 'telegram_bot_token');
    else perform vault.update_secret(v_id, v_token); end if;
  end if;
  if v_chat <> '' then
    select id into v_id from vault.secrets where name = 'telegram_chat_id';
    if v_id is null then perform vault.create_secret(v_chat, 'telegram_chat_id');
    else perform vault.update_secret(v_id, v_chat); end if;
  end if;
end $$;

notify pgrst, 'reload schema';
