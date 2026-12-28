-- IMS - Inventory Management System
-- All tables live in the private schema "ims". The browser can only call two functions:
--   public.ims_load()          what the signed-in person may see
--   public.ims_do(action, p)   every change, checked against that person's role

create schema ims;
revoke all on schema ims from public;

create function ims.nid() returns text language sql volatile set search_path = '' as
$$ select replace(gen_random_uuid()::text, '-', '') $$;
create function ims.digits(v text) returns text language sql immutable set search_path = '' as
$$ select regexp_replace(regexp_replace(coalesce(v, ''), '\D', '', 'g'), '^(91|0)(?=\d{10}$)', '') $$;
create function ims.today() returns date language sql stable set search_path = '' as
$$ select (now() at time zone 'Asia/Kolkata')::date $$;
create function ims.ms() returns bigint language sql stable set search_path = '' as
$$ select (extract(epoch from now()) * 1000)::bigint $$;

create table ims.staff (
  id text primary key default ims.nid(), name text not null check (btrim(name) <> ''),
  email text unique check (email = lower(btrim(email)) and email ~ '^[^\s@]+@[^\s@]+\.[^\s@]+$'),
  role text not null check (role in ('adm', 'scm', 'wh', 'field')),
  phone text not null default '', off boolean not null default false);
create table ims.projects (id text primary key default ims.nid(), name text not null);
create table ims.vendors (id text primary key default ims.nid(), name text not null, contact text not null default '',
  phone text not null, addr text not null default '', loc text not null default '');
create table ims.centers (id text primary key default ims.nid(), name text not null, contact text not null,
  phone text not null, addr text not null, loc text not null default '');
create table ims.items (id text primary key default ims.nid(), name text not null, cat text not null check (cat in ('bio', 'fri')));
create table ims.sites (id text primary key, name text not null, loc text not null default '');
insert into ims.sites (id, name) values ('w1', 'Main warehouse');

create unique index on ims.projects (lower(name));
create unique index on ims.vendors (lower(name));
create unique index on ims.centers (lower(name));
create unique index on ims.items (cat, lower(name));
create unique index vendors_mobile on ims.vendors (ims.digits(phone));

-- D = dispatch, R = recovery, S = stock change. Lines and each step's details are in "data".
create table ims.moves (
  id text primary key, type text not null check (type in ('D', 'R', 'S')),
  cat text check (cat in ('bio', 'fri')), project text references ims.projects, party text,
  status text not null check (status in ('wait', 'done', 'void')),
  raised date not null default ims.today(), date date, need date,
  data jsonb not null, created_at timestamptz not null default now(),
  check (type = 'S' or (cat is not null and project is not null and party is not null)));
create index on ims.moves (party);
create index on ims.moves ((data #>> '{acc,rider}'));
create table ims.codes (move text primary key references ims.moves, code text not null, tries int not null default 0);
create table ims.track (id bigint generated always as identity primary key, move text not null references ims.moves,
  at bigint not null default ims.ms(), lat double precision, lng double precision, acc double precision, place text);
create index on ims.track (move, id desc);
create table ims.log (id bigint generated always as identity primary key, at timestamptz not null default now(),
  who text not null, name text not null, role text not null, action text not null, detail jsonb not null);

alter table ims.staff enable row level security;    alter table ims.projects enable row level security;
alter table ims.vendors enable row level security;  alter table ims.centers enable row level security;
alter table ims.items enable row level security;    alter table ims.sites enable row level security;
alter table ims.moves enable row level security;    alter table ims.codes enable row level security;
alter table ims.track enable row level security;    alter table ims.log enable row level security;

-- One row per item line, handy for reports in the Supabase SQL editor
create view ims.lines with (security_invoker = true) as
  select m.id, m.type, m.cat, m.project, m.party, m.status, m.raised, m.date, l.x ->> 'item' as item,
    (l.x ->> 'qty')::int as qty, (l.x ->> 'sent')::int as sent, (l.x ->> 'got')::int as got,
    (l.x ->> 'good')::int as good, (l.x ->> 'dmg')::int as dmg
  from ims.moves m cross join lateral jsonb_array_elements(m.data -> 'lines') l(x);

create function ims.need(ok boolean, msg text) returns void language plpgsql set search_path = '' as
$$ begin if ok is not true then raise exception '%', msg; end if; end $$;

-- Who is signed in. The email or mobile must be confirmed and on the IMS lists.
create function ims.who() returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare em text; ph text; r jsonb; amr text := coalesce(auth.jwt() ->> 'amr', '');
begin
  if auth.uid() is null or amr like '%password%' or amr like '%anonymous%' then return null; end if;
  select case when u.email_confirmed_at is not null then lower(u.email) end,
         case when u.phone_confirmed_at is not null then ims.digits(u.phone) end
    into em, ph from auth.users u where u.id = auth.uid();
  select jsonb_build_object('id', s.id, 'name', s.name, 'role', s.role) into r
    from ims.staff s where s.email = em and not s.off;
  if r is null and length(ph) > 6 then
    select jsonb_build_object('id', v.id, 'name', v.name, 'role', 'ven') into r from ims.vendors v where ims.digits(v.phone) = ph;
  end if;
  return r;
end $$;

create function ims.item_name(i text) returns text language sql stable set search_path = '' as
$$ select coalesce((select name from ims.items where id = i), 'Item') $$;
create function ims.q(v text) returns int language plpgsql immutable set search_path = '' as $$
begin
  if coalesce(btrim(v), '') = '' then return 0; end if;
  if btrim(v) !~ '^\d{1,7}$' then raise exception 'Use whole quantities.'; end if;
  return btrim(v)::int;
end $$;
create function ims.eta(p jsonb) returns bigint language plpgsql stable set search_path = '' as $$
begin
  perform ims.need(p ->> 'mins' ~ '^\d{1,5}$' and (p ->> 'mins')::int between 1 and 20160, 'Choose the time.');
  return ims.ms() + (p ->> 'mins')::bigint * 60000;
end $$;
create function ims.new_code(m text) returns void language sql volatile set search_path = '' as $$
  insert into ims.codes (move, code) select m, (100000 + (('x' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 8))::bit(32)::bigint % 900000))::text
  on conflict (move) do update set code = excluded.code, tries = 0 $$;
create function ims.next_id(k text) returns text language sql stable set search_path = '' as $$
  select k || '-' || lpad(n::text, greatest(4, length(n::text)), '0')
  from (select coalesce(max(substr(id, 3)::int), 0) + 1 as n from ims.moves where type = k) x $$;
create function ims.short(d jsonb) returns int language sql immutable set search_path = '' as $$
  select coalesce(sum(coalesce((x ->> 'sent')::int, 0) - coalesce((x ->> 'got')::int, 0)), 0)::int from jsonb_array_elements(d -> 'lines') x $$;

-- Stock and balances are always worked out from the movements
create function ims.in_wh(i text) returns int language sql stable set search_path = '' as $$
  select coalesce(sum(case when type = 'S' then qty when type = 'D' then -coalesce(sent, 0) else coalesce(good, 0) end), 0)::int
  from ims.lines where item = i and status = 'done' $$;
create function ims.free_wh(i text, skip text default null) returns int language sql stable set search_path = '' as $$
  select ims.in_wh(i) - coalesce((select sum(qty) from ims.lines where item = i and type = 'D' and status = 'wait' and id is distinct from skip), 0)::int $$;
create function ims.free_party(c text, pr text, pa text, i text, skip text default null) returns int language sql stable set search_path = '' as $$
  select coalesce(sum(case when type = 'D' and status = 'done' then coalesce(got, 0)
    when type = 'R' and status = 'done' then -coalesce(good, 0) - coalesce(dmg, 0)
    when type = 'R' and status = 'wait' then -qty else 0 end), 0)::int
  from ims.lines where cat = c and project = pr and party = pa and item = i and id is distinct from skip $$;

create function ims.move(i text) returns ims.moves language plpgsql stable set search_path = '' as $$
declare m ims.moves; begin
  select * into m from ims.moves where id = i;
  perform ims.need(m.id is not null, 'This entry was not found.');
  return m;
end $$;
create function ims.my_job(me jsonb, i text) returns ims.moves language plpgsql stable set search_path = '' as $$
declare m ims.moves := ims.move(i); begin
  perform ims.need(me ->> 'role' = 'field' and m.data #>> '{acc,rider}' = me ->> 'id' and
    ((m.type = 'D' and m.status = 'done' and (not m.data ? 'arr' or ims.short(m.data) > 0)) or (m.type = 'R' and m.status = 'wait')),
    'This job is no longer with you.');
  return m;
end $$;
create function ims.rider(p jsonb) returns jsonb language plpgsql stable set search_path = '' as $$
begin
  perform ims.need(exists (select 1 from ims.staff where id = p ->> 'rider' and role = 'field' and not off), 'Choose the field team member.');
  return jsonb_build_object('rider', p ->> 'rider', 'at', ims.ms());
end $$;
create function ims.txt(p jsonb, k text) returns text language sql immutable set search_path = '' as
$$ select left(btrim(coalesce(p ->> k, '')), 500) $$;

-- SCM team: send, change or cancel a request
create function ims.request(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare k text := p ->> 'type'; m ims.moves; x jsonb; q int; f int; ls jsonb := '[]'; seen text[] := '{}';
  co jsonb; d jsonb; pid text := nullif(p ->> 'id', ''); one text := case when p ->> 'cat' = 'fri' then 'center' else 'vendor' end;
begin
  perform ims.need(me ->> 'role' = 'scm', 'Only the SCM team can do this.');
  perform ims.need(k in ('D', 'R') and p ->> 'cat' in ('bio', 'fri'), 'Check the request.');
  if pid is not null then
    m := ims.move(pid);
    perform ims.need(m.type = k and m.status = 'wait' and not m.data ? 'pick', 'This has already moved, so it cannot be changed.');
  end if;
  perform ims.need(exists (select 1 from ims.projects where id = p ->> 'project'), 'Choose the project.');
  perform ims.need(case when one = 'center' then exists (select 1 from ims.centers where id = p ->> 'party')
    else exists (select 1 from ims.vendors where id = p ->> 'party') end, 'Choose the ' || one || '.');
  for x in select * from jsonb_array_elements(coalesce(p -> 'lines', '[]')) loop
    perform ims.need(exists (select 1 from ims.items where id = x ->> 'item' and cat = p ->> 'cat'), 'Choose an item on every line.');
    q := ims.q(x ->> 'qty');
    perform ims.need(q > 0, 'Enter a quantity above 0 for ' || ims.item_name(x ->> 'item') || '.');
    perform ims.need(not (x ->> 'item' = any (seen)), ims.item_name(x ->> 'item') || ' is listed twice. Put it on one line.');
    seen := seen || (x ->> 'item');
    f := case when k = 'D' then ims.free_wh(x ->> 'item', pid) else ims.free_party(p ->> 'cat', p ->> 'project', p ->> 'party', x ->> 'item', pid) end;
    perform ims.need(q <= f, 'Only ' || f || ' of ' || ims.item_name(x ->> 'item') || case when k = 'D' then ' are free to dispatch.' else ' can be recovered.' end);
    ls := ls || jsonb_build_object('item', x ->> 'item', 'qty', q);
  end loop;
  perform ims.need(jsonb_array_length(ls) between 1 and 50, 'Enter a quantity.');
  co := jsonb_build_object('name', ims.txt(p -> 'cons', 'name'), 'phone', ims.txt(p -> 'cons', 'phone'), 'addr', ims.txt(p -> 'cons', 'addr'));
  perform ims.need(co ->> 'name' <> '' and co ->> 'addr' <> '' and length(ims.digits(co ->> 'phone')) > 6,
    'Enter the ' || case when k = 'D' then 'consignee' else 'pick up contact' end || ' name, phone and address.');
  d := jsonb_build_object('lines', ls, 'cons', co, 'note', ims.txt(p, 'note'));
  if pid is null then
    pid := ims.next_id(k);
    insert into ims.moves (id, type, cat, project, party, status, need, data)
      values (pid, k, p ->> 'cat', p ->> 'project', p ->> 'party', 'wait', nullif(p ->> 'need', '')::date, d);
  else
    update ims.moves set cat = p ->> 'cat', project = p ->> 'project', party = p ->> 'party', need = nullif(p ->> 'need', '')::date, data = data || d where id = pid;
  end if;
  return pid || ' sent to warehouse.';
end $$;

-- Warehouse: pack a dispatch and assign the rider
create function ims.send(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare m ims.moves := ims.move(p ->> 'id'); x jsonb; q int; n int := 0; ls jsonb := '[]'; dt date := nullif(p ->> 'date', '')::date;
begin
  perform ims.need(me ->> 'role' = 'wh', 'Only the warehouse can confirm.');
  perform ims.need(m.type = 'D' and m.status = 'wait', 'This was already closed.');
  for x in select * from jsonb_array_elements(m.data -> 'lines') loop
    q := ims.q(p -> 'q' ->> (x ->> 'item'));
    perform ims.need(q <= (x ->> 'qty')::int, ims.item_name(x ->> 'item') || ': only ' || (x ->> 'qty') || ' were asked for.');
    perform ims.need(q <= ims.in_wh(x ->> 'item'), ims.item_name(x ->> 'item') || ': only ' || ims.in_wh(x ->> 'item') || ' in warehouse.');
    n := n + q; ls := ls || (x || jsonb_build_object('sent', q));
  end loop;
  perform ims.need(n > 0, 'Nothing is marked as sent.');
  perform ims.need(dt is not null and dt <= ims.today(), 'Check the dispatch date.');
  update ims.moves set status = 'done', date = dt, data = data || jsonb_build_object('lines', ls, 'acc', ims.rider(p),
    'eta', jsonb_build_object('pick', ims.eta(p)), 'courier', ims.txt(p, 'courier'), 'ref', ims.txt(p, 'ref'), 'serial', ims.txt(p, 'serial')) where id = m.id;
  return m.id || ' dispatched. Rider assigned.';
end $$;

create function ims.assign(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare m ims.moves := ims.move(p ->> 'id'); begin
  perform ims.need(me ->> 'role' = 'wh', 'Only the warehouse assigns riders.');
  perform ims.need(not m.data ? 'pick' and ((m.type = 'R' and m.status = 'wait') or (m.type = 'D' and m.status = 'done')), 'This has already been picked up.');
  update ims.moves set data = data || jsonb_build_object('acc', ims.rider(p), 'eta', jsonb_build_object('pick', ims.eta(p))) where id = m.id;
  return 'Rider assigned.';
end $$;

-- Field team
create function ims.picked(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare m ims.moves := ims.my_job(me, p ->> 'id'); x jsonb; q int; n int := 0; ls jsonb := '[]'; e bigint := ims.eta(p);
begin
  perform ims.need(not m.data ? 'pick', 'Already picked up.');
  if m.type = 'R' then
    for x in select * from jsonb_array_elements(m.data -> 'lines') loop
      q := ims.q(p -> 'q' ->> (x ->> 'item'));
      perform ims.need(q <= (x ->> 'qty')::int, ims.item_name(x ->> 'item') || ': the most possible is ' || (x ->> 'qty') || '.');
      n := n + q; ls := ls || (x || jsonb_build_object('pick', q));
    end loop;
    perform ims.need(n > 0, 'Enter at least one quantity.');
  else ls := m.data -> 'lines'; end if;
  update ims.moves set data = data || jsonb_build_object('lines', ls, 'pick', jsonb_build_object('at', ims.ms(), 'person', ims.txt(p, 'person')),
    'eta', coalesce(data -> 'eta', '{}') || jsonb_build_object('drop', e, 'drop0', e)) where id = m.id;
  perform ims.new_code(m.id);
  return 'Picked up. A one-time code is ready for the receiver.';
end $$;

create function ims.retime(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare m ims.moves := ims.my_job(me, p ->> 'id'); begin
  perform ims.need(m.data ? 'pick' and not m.data ? 'drop', 'Mark the pick up first.');
  update ims.moves set data = jsonb_set(data, '{eta,drop}', to_jsonb(ims.eta(p))) where id = m.id;
  return 'Drop time changed.';
end $$;

-- Returns an error instead of raising one, so that a wrong try is still counted
create function ims.handover(me jsonb, p jsonb) returns jsonb language plpgsql set search_path = '' as $$
declare m ims.moves := ims.my_job(me, p ->> 'id'); again boolean; c ims.codes; x jsonb; q int; mx int; n int := 0; ls jsonb := '[]';
  step jsonb := jsonb_build_object('at', ims.ms(), 'person', ims.txt(p, 'person'), 'note', ims.txt(p, 'note')); d jsonb;
begin
  again := m.type = 'D' and m.data ? 'arr';
  perform ims.need(again or (m.data ? 'pick' and not m.data ? 'drop'), 'Mark the pick up first.');
  if m.type = 'D' then
    for x in select * from jsonb_array_elements(m.data -> 'lines') loop
      mx := (x ->> 'sent')::int - coalesce((x ->> 'got')::int, 0);
      q := case when mx > 0 then ims.q(p -> 'q' ->> (x ->> 'item')) else 0 end;
      perform ims.need(q <= mx, ims.item_name(x ->> 'item') || ': the most possible is ' || mx || '.');
      n := n + q; ls := ls || (x || jsonb_build_object('got', coalesce((x ->> 'got')::int, 0) + q));
    end loop;
    perform ims.need(n > 0, 'Enter at least one quantity.');
  end if;
  perform ims.need(step ->> 'person' <> '', 'Enter who received it.');
  perform ims.need(ims.txt(p, 'code') <> '', 'Enter the one-time code.');
  select * into c from ims.codes where move = m.id;
  perform ims.need(c.move is not null, 'There is no code for this job.');
  if ims.txt(p, 'code') <> c.code then
    if c.tries >= 4 then
      perform ims.new_code(m.id);
      return jsonb_build_object('error', 'Wrong code 5 times. The receiver now has a new code.');
    end if;
    update ims.codes set tries = tries + 1 where move = m.id;
    return jsonb_build_object('error', 'Wrong code. ' || (4 - c.tries) || ' tries left.');
  end if;
  d := m.data;
  if m.type = 'D' then
    d := d || jsonb_build_object('lines', ls, 'arr', step, 'hand', coalesce(d -> 'hand', '[]') || jsonb_build_object('at', step -> 'at', 'person', step -> 'person', 'qty', n));
  end if;
  if not d ? 'drop' then d := d || jsonb_build_object('drop', step); end if;
  update ims.moves set data = d where id = m.id;
  if m.type = 'D' and ims.short(d) > 0 then perform ims.new_code(m.id); else delete from ims.codes where move = m.id; end if;
  return jsonb_build_object('msg', 'Handover complete.');
end $$;

create function ims.located(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare m ims.moves := ims.my_job(me, p ->> 'id'); la float8 := (p ->> 'lat')::float8; ln float8 := (p ->> 'lng')::float8; pl text := nullif(ims.txt(p, 'text'), '');
begin
  perform ims.need(not m.data ? 'drop', 'This job is already dropped.');
  perform ims.need(pl is not null or (la between -90 and 90 and ln between -180 and 180), 'Enter where you are.');
  insert into ims.track (move, lat, lng, acc, place) values (m.id, case when pl is null then la end, case when pl is null then ln end, (p ->> 'acc')::float8, pl);
  return 'Location shared.';
end $$;

-- Vendor
create function ims.ready(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare m ims.moves := ims.move(p ->> 'id'); begin
  perform ims.need(me ->> 'role' = 'ven' and m.cat = 'bio' and m.party = me ->> 'id' and m.type = 'R' and m.status = 'wait' and not m.data ? 'pick', 'This is not waiting for pick up.');
  update ims.moves set data = data || jsonb_build_object('ready', ims.ms()) where id = m.id;
  return 'The rider and SCM can see it is ready.';
end $$;

-- Warehouse: count what came back
create function ims.counted(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare m ims.moves := ims.move(p ->> 'id'); x jsonb; g int; b int; n int := 0; ls jsonb := '[]'; dt date := nullif(p ->> 'date', '')::date;
begin
  perform ims.need(me ->> 'role' = 'wh', 'Only the warehouse can confirm.');
  perform ims.need(m.type = 'R' and m.status = 'wait', 'This was already closed.');
  perform ims.need(m.data ? 'drop', 'The rider must first hand it over with the one-time code.');
  for x in select * from jsonb_array_elements(m.data -> 'lines') loop
    g := ims.q(p -> 'q' ->> (x ->> 'item')); b := ims.q(p -> 'd' ->> (x ->> 'item'));
    perform ims.need(g + b <= (x ->> 'qty')::int, ims.item_name(x ->> 'item') || ': good and damaged add up to more than ' || (x ->> 'qty') || '.');
    n := n + g + b; ls := ls || (x || jsonb_build_object('good', g, 'dmg', b));
  end loop;
  perform ims.need(n > 0, 'Nothing is marked as received.');
  perform ims.need(dt is not null and dt <= ims.today(), 'Check the received date.');
  update ims.moves set status = 'done', date = dt, data = data || jsonb_build_object('lines', ls, 'ref', ims.txt(p, 'ref'), 'serial', ims.txt(p, 'serial'), 'arr', jsonb_build_object('at', ims.ms())) where id = m.id;
  return m.id || ' received.';
end $$;

-- Lists, stock and users
create function ims.stock_change(i text, q int, why text) returns void language sql set search_path = '' as $$
  insert into ims.moves (id, type, status, date, data) values (ims.next_id('S'), 'S', 'done', ims.today(),
    jsonb_build_object('note', why, 'lines', jsonb_build_array(jsonb_build_object('item', i, 'qty', q)))) $$;
create function ims.adjust(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare q int := ims.q(p ->> 'qty'); i text := p ->> 'item'; f int; begin
  perform ims.need(me ->> 'role' in ('scm', 'adm'), 'Only the SCM team or an admin can do this.');
  perform ims.need(exists (select 1 from ims.items where id = i) and q > 0, 'Enter a whole quantity above 0.');
  f := ims.free_wh(i);
  perform ims.need(p ->> 'dir' = 'add' or q <= f, 'Only ' || f || ' are free to reduce.');
  perform ims.need(ims.txt(p, 'note') <> '', 'Enter a reason.');
  perform ims.stock_change(i, case when p ->> 'dir' = 'add' then q else -q end, ims.txt(p, 'note'));
  return 'Stock updated.';
end $$;
create function ims.last_admin(i text) returns boolean language sql stable set search_path = '' as $$
  select exists (select 1 from ims.staff where id = i and role = 'adm' and not off) and not exists (select 1 from ims.staff where id <> i and role = 'adm' and not off) $$;
create function ims.save_staff(me jsonb, p jsonb, r text) returns text language plpgsql set search_path = '' as $$
declare i text := nullif(p ->> 'id', ''); e text := nullif(lower(ims.txt(p, 'email')), ''); o ims.staff; cur ims.staff;
begin
  perform ims.need(me ->> 'role' = 'adm' or (me ->> 'role' = 'scm' and r = 'field'), 'Only an admin can manage users.');
  perform ims.need(ims.txt(p, 'name') <> '', 'Enter a name.');
  perform ims.need(r in ('adm', 'scm', 'wh', 'field'), 'Choose the role.');
  perform ims.need(e is not null or r = 'field', 'Enter the email address.');
  perform ims.need(e is null or e ~ '^[^\s@]+@[^\s@]+\.[^\s@]+$', 'Check the email address.');
  perform ims.need(r <> 'field' or length(ims.digits(p ->> 'phone')) > 6, 'Enter the phone number. Receivers see it.');
  select * into o from ims.staff where email = e and id is distinct from i;
  perform ims.need(o.id is null, e || ' already belongs to ' || coalesce(o.name, '') || '. One person can have only one role.');
  if i is null then insert into ims.staff (name, email, role, phone) values (ims.txt(p, 'name'), e, r, ims.txt(p, 'phone'));
  else
    select * into cur from ims.staff where id = i;
    perform ims.need(cur.id is not null and (cur.role = 'field') = (r = 'field'), 'A field team member cannot be moved to another role. Add a new user instead.');
    perform ims.need(r = cur.role or not ims.last_admin(i), 'This is the only admin. Add another admin first.');
    update ims.staff set name = ims.txt(p, 'name'), email = e, role = r, phone = ims.txt(p, 'phone') where id = i;
  end if;
  return 'Saved.';
end $$;
create function ims.switch(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare s ims.staff; begin
  perform ims.need(me ->> 'role' = 'adm', 'Only an admin can manage users.');
  select * into s from ims.staff where id = p ->> 'id';
  perform ims.need(s.id is not null, 'This user was not found.');
  perform ims.need(not ims.last_admin(s.id), 'This is the only admin. Add another admin first.');
  perform ims.need(s.off or not exists (select 1 from ims.moves where data #>> '{acc,rider}' = s.id and not data ? 'drop' and
    ((type = 'R' and status = 'wait') or (type = 'D' and status = 'done' and not data ? 'arr'))), s.name || ' still has open jobs. Ask the warehouse to change the rider, or wait for the drop.');
  update ims.staff set off = not s.off where id = s.id;
  return s.name || case when s.off then ' is switched on.' else ' is switched off.' end;
end $$;
create function ims.save_master(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare l text := p ->> 'list'; i text := nullif(p ->> 'id', ''); n text := left(ims.txt(p, 'name'), 80); ph text := ims.txt(p, 'phone');
  lo text := ims.txt(p, 'loc'); q int; begin
  perform ims.need(me ->> 'role' in ('scm', 'adm'), 'Only the SCM team or an admin can do this.');
  if l = 'riders' then return ims.save_staff(me, p, 'field'); end if;
  perform ims.need(n <> '', 'Enter a name.');
  perform ims.need(lo = '' or lo ~ '^-?\d{1,2}(\.\d+)?\s*,\s*-?\d{1,3}(\.\d+)?$', 'Write the location as latitude, longitude.');
  if l = 'projects' then
    if i is null then insert into ims.projects (name) values (n); else update ims.projects set name = n where id = i; end if;
  elsif l = 'items' then
    q := ims.q(p ->> 'qty');
    if i is null then
      insert into ims.items (name, cat) values (n, p ->> 'cat') returning id into i;
      if q > 0 then perform ims.stock_change(i, q, 'Opening stock'); end if;
    else update ims.items set name = n where id = i; end if;
  elsif l = 'vendors' then
    perform ims.need(length(ims.digits(ph)) = 10, 'Enter the 10-digit mobile number. The vendor logs in with it.');
    if i is null then insert into ims.vendors (name, contact, phone, addr, loc) values (n, ims.txt(p, 'contact'), ph, ims.txt(p, 'addr'), lo);
    else update ims.vendors set name = n, contact = ims.txt(p, 'contact'), phone = ph, addr = ims.txt(p, 'addr'), loc = lo where id = i; end if;
  elsif l = 'centers' then
    perform ims.need(ims.txt(p, 'contact') <> '' and ims.txt(p, 'addr') <> '' and length(ims.digits(ph)) = 10, 'Enter the superintendent name, 10-digit mobile number and center address.');
    if i is null then insert into ims.centers (name, contact, phone, addr, loc) values (n, ims.txt(p, 'contact'), ph, ims.txt(p, 'addr'), lo);
    else update ims.centers set name = n, contact = ims.txt(p, 'contact'), phone = ph, addr = ims.txt(p, 'addr'), loc = lo where id = i; end if;
  elsif l = 'sites' then update ims.sites set name = n, loc = lo where id = i;
  else raise exception 'Unknown list.'; end if;
  return 'Saved.';
exception when unique_violation then
  if sqlerrm like '%vendors_mobile%' then raise exception 'Another vendor already uses this mobile number.'; end if;
  raise exception '% is already on the list.', n;
end $$;
create function ims.remove(me jsonb, p jsonb) returns text language plpgsql set search_path = '' as $$
declare l text := p ->> 'list'; i text := p ->> 'id'; begin
  perform ims.need(me ->> 'role' in ('scm', 'adm'), 'Only the SCM team or an admin can do this.');
  perform ims.need(not exists (select 1 from ims.moves where project = i or party = i or data #>> '{acc,rider}' = i)
    and not exists (select 1 from ims.lines where item = i), 'This is already used in a movement, so it cannot be removed.');
  if l = 'projects' then delete from ims.projects where id = i; elsif l = 'items' then delete from ims.items where id = i;
  elsif l = 'vendors' then delete from ims.vendors where id = i; elsif l = 'centers' then delete from ims.centers where id = i;
  elsif l = 'riders' then delete from ims.staff where id = i and role = 'field'; else raise exception 'Unknown list.'; end if;
  return 'Removed.';
end $$;

create function public.ims_do(action text, p jsonb) returns jsonb language plpgsql security definer set search_path = '' as $$
declare me jsonb := ims.who(); r text; j jsonb; m ims.moves; begin
  perform ims.need(me is not null, 'Your access is not set up or was switched off. Ask the admin.');
  if action = 'located' then return jsonb_build_object('msg', ims.located(me, p)); end if;
  perform pg_advisory_xact_lock(726001);  -- one change at a time, so two people cannot use the same stock
  case action
    when 'request' then r := ims.request(me, p);   when 'send' then r := ims.send(me, p);
    when 'assign' then r := ims.assign(me, p);     when 'picked' then r := ims.picked(me, p);
    when 'retime' then r := ims.retime(me, p);     when 'ready' then r := ims.ready(me, p);
    when 'counted' then r := ims.counted(me, p);   when 'adjust' then r := ims.adjust(me, p);
    when 'user' then r := ims.save_staff(me, p, p ->> 'role');  when 'switch' then r := ims.switch(me, p);
    when 'master' then r := ims.save_master(me, p);  when 'remove' then r := ims.remove(me, p);
    when 'handover' then j := ims.handover(me, p);
    when 'cancel' then
      m := ims.move(p ->> 'id');
      perform ims.need(me ->> 'role' = 'scm', 'Only the SCM team can do this.');
      perform ims.need(m.type <> 'S' and m.status = 'wait' and not m.data ? 'pick', 'This has already moved, so it cannot be cancelled.');
      update ims.moves set status = 'void' where id = m.id;
      r := m.id || ' cancelled.';
    else raise exception 'Unknown action.';
  end case;
  j := coalesce(j, jsonb_build_object('msg', r));
  insert into ims.log (who, name, role, action, detail) values (me ->> 'id', me ->> 'name', me ->> 'role', action, (p - 'code') || jsonb_build_object('result', coalesce(j ->> 'msg', j ->> 'error')));
  return j;
end $$;

create function public.ims_load() returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare me jsonb := ims.who(); r text; i text; every boolean; tx jsonb; begin
  if me is null then return null; end if;
  r := me ->> 'role'; i := me ->> 'id'; every := r in ('adm', 'scm', 'wh');
  select coalesce(jsonb_agg(m.data || jsonb_build_object('id', m.id, 'type', m.type, 'cat', m.cat, 'project', m.project, 'party', m.party,
      'status', m.status, 'raised', m.raised, 'date', m.date, 'need', m.need)
      || case when c.move is not null and ((m.type = 'D' and r in ('ven', 'adm')) or (m.type = 'R' and r = 'wh')) then jsonb_build_object('code', c.code) else '{}' end
      || jsonb_build_object('track', coalesce((select jsonb_agg(jsonb_build_object('at', t.at, 'lat', t.lat, 'lng', t.lng, 'acc', t.acc, 'place', t.place) order by t.id)
           from (select * from ims.track where move = m.id order by id desc limit 30) t), '[]')) order by m.created_at, m.id), '[]')
    into tx from ims.moves m left join ims.codes c on c.move = m.id
    where every or (r = 'field' and m.data #>> '{acc,rider}' = i) or (r = 'ven' and m.cat = 'bio' and m.party = i and not (m.type = 'D' and m.status <> 'done'));
  return jsonb_build_object('me', me, 'tx', tx,
    'items', (select coalesce(jsonb_agg(to_jsonb(x) order by x.name), '[]') from ims.items x where every or exists (select 1 from jsonb_array_elements(tx) t, jsonb_array_elements(t -> 'lines') l where l ->> 'item' = x.id)),
    'projects', (select coalesce(jsonb_agg(to_jsonb(x) order by x.name), '[]') from ims.projects x where every or exists (select 1 from jsonb_array_elements(tx) t where t ->> 'project' = x.id)),
    'vendors', (select coalesce(jsonb_agg(to_jsonb(x) order by x.name), '[]') from ims.vendors x where every or (r = 'ven' and x.id = i) or (r = 'field' and exists (select 1 from jsonb_array_elements(tx) t where t ->> 'party' = x.id))),
    'centers', (select coalesce(jsonb_agg(to_jsonb(x) order by x.name), '[]') from ims.centers x where every or (r = 'field' and exists (select 1 from jsonb_array_elements(tx) t where t ->> 'party' = x.id))),
    'sites', (select jsonb_agg(to_jsonb(x)) from ims.sites x),
    'riders', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name, 'phone', x.phone, 'off', x.off) || case when r in ('adm', 'scm') then jsonb_build_object('email', x.email) else '{}' end order by x.name), '[]')
      from ims.staff x where x.role = 'field' and (every or x.id = i or (r = 'ven' and exists (select 1 from jsonb_array_elements(tx) t where t #>> '{acc,rider}' = x.id)))),
    'users', case when r = 'adm' then (select coalesce(jsonb_agg(to_jsonb(x) order by x.name), '[]') from ims.staff x where x.role <> 'field') else '[]' end);
end $$;

revoke all on all functions in schema ims from public;
revoke all on function public.ims_do(text, jsonb), public.ims_load() from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on function public.ims_do(text, jsonb), public.ims_load() from anon;
  end if;
end $$;
grant execute on function public.ims_do(text, jsonb), public.ims_load() to authenticated;
