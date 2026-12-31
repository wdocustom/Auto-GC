-- Auto-GC core: tables, company isolation, financial views.
create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to authenticated, service_role;

create or replace function private.add_workdays(d date, n int) returns date
language plpgsql immutable set search_path = '' as $$
declare r date := d; i int := 0;
begin
  if d is null then return null; end if;
  while extract(isodow from r) > 5 loop r := r + 1; end loop;
  while i < n loop
    r := r + 1;
    if extract(isodow from r) <= 5 then i := i + 1; end if;
  end loop;
  return r;
end $$;

create table public.orgs (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(name) between 1 and 200),
  tz text not null default 'America/Chicago',
  sms_number text unique,
  reply_email text,
  created_at timestamptz not null default now()
);
create table public.members (
  org_id uuid not null references public.orgs on delete cascade,
  user_id uuid not null references auth.users on delete cascade,
  role text not null check (role in ('owner','pm','field')),
  email text,
  primary key (org_id, user_id)
);
create index on public.members (user_id);
create table public.invites (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.orgs on delete cascade,
  email text not null check (email = lower(email)),
  role text not null check (role in ('pm','field')),
  unique (org_id, email)
);
create table public.contacts (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.orgs on delete cascade,
  kind text not null default 'sub' check (kind in ('client','sub','vendor')),
  name text not null,
  person text,
  trade text,
  email text,
  phone text,
  license_no text,
  coi_expires date,
  notes text,
  created_at timestamptz not null default now(),
  unique (id, org_id)
);
create table public.jobs (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.orgs on delete cascade,
  name text not null,
  kind text not null default 'remodel' check (kind in ('custom_home','remodel','commercial')),
  status text not null default 'estimating' check (status in ('lead','estimating','active','paused','complete')),
  address text,
  client_id uuid,
  scope text,
  start_date date,
  contract_amount numeric(14,2),
  contract_signed_at timestamptz,
  retainage_pct numeric(5,2) not null default 0 check (retainage_pct between 0 and 100),
  agent_rules text,
  agents_paused boolean not null default false,
  portal_token uuid not null unique default gen_random_uuid(),
  site_token uuid not null unique default gen_random_uuid(),
  created_at timestamptz not null default now(),
  unique (id, org_id),
  foreign key (client_id, org_id) references public.contacts (id, org_id) on delete set null (client_id)
);
create table public.change_orders (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  number int not null,
  title text not null,
  description text,
  cost numeric(14,2) not null default 0,
  price numeric(14,2) not null default 0,
  days int not null default 0,
  status text not null default 'draft' check (status in ('draft','sent','approved','declined')),
  decided_by text, decided_at timestamptz,
  created_at timestamptz not null default now(),
  unique (id, org_id), unique (job_id, number),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade
);
create table public.budget_lines (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  change_order_id uuid references public.change_orders on delete cascade,
  code text, name text not null, trade text,
  qty numeric(12,2) not null default 1,
  unit text not null default 'ls',
  unit_cost numeric(14,2) not null default 0,
  markup_pct numeric(6,2) not null default 20,
  cost numeric(14,2) generated always as (round(qty * unit_cost, 2)) stored,
  price numeric(14,2) generated always as (round(qty * unit_cost * (1 + markup_pct / 100), 2)) stored,
  sort int not null default 0,
  created_at timestamptz not null default now(),
  unique (id, org_id),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade
);
create table public.tasks (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  name text not null, trade text,
  contact_id uuid,
  start_date date not null default current_date,
  days int not null default 1 check (days between 1 and 1000),
  end_date date generated always as (private.add_workdays(start_date, days - 1)) stored,
  lead_days int not null default 3 check (lead_days between 0 and 365),
  pct int not null default 0 check (pct between 0 and 100),
  status text not null default 'todo' check (status in ('todo','doing','blocked','done')),
  done_on date,
  depends_on uuid[] not null default '{}',
  inspection boolean not null default false,
  sort int not null default 0,
  created_at timestamptz not null default now(),
  unique (id, org_id),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade,
  foreign key (contact_id, org_id) references public.contacts (id, org_id) on delete set null (contact_id)
);
create table public.bids (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  contact_id uuid not null, line_id uuid,
  scope text not null,
  amount numeric(14,2) check (amount >= 0),
  due date,
  status text not null default 'requested' check (status in ('requested','received','awarded','declined')),
  notes text,
  created_at timestamptz not null default now(),
  unique (id, org_id),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade,
  foreign key (contact_id, org_id) references public.contacts (id, org_id) on delete cascade,
  foreign key (line_id, org_id) references public.budget_lines (id, org_id) on delete set null (line_id)
);
create table public.commitments (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  contact_id uuid, line_id uuid, bid_id uuid references public.bids on delete set null,
  title text not null,
  amount numeric(14,2) not null check (amount >= 0),
  created_at timestamptz not null default now(),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade,
  foreign key (contact_id, org_id) references public.contacts (id, org_id) on delete set null (contact_id),
  foreign key (line_id, org_id) references public.budget_lines (id, org_id) on delete set null (line_id)
);
create table public.costs (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  contact_id uuid, line_id uuid,
  title text not null, ref text,
  amount numeric(14,2) not null,
  bill_date date not null default current_date, due date,
  status text not null default 'pending' check (status in ('pending','approved','paid','rejected')),
  created_at timestamptz not null default now(),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade,
  foreign key (contact_id, org_id) references public.contacts (id, org_id) on delete set null (contact_id),
  foreign key (line_id, org_id) references public.budget_lines (id, org_id) on delete set null (line_id)
);
create table public.invoices (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  number int not null,
  title text not null,
  amount numeric(14,2) not null check (amount >= 0),
  retainage numeric(14,2) not null default 0,
  paid numeric(14,2) not null default 0,
  due date,
  status text not null default 'draft' check (status in ('draft','sent','paid','void')),
  created_at timestamptz not null default now(),
  unique (job_id, number),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade
);
create table public.daily_logs (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  log_date date not null default current_date,
  crew int, weather text, notes text not null, author text,
  created_at timestamptz not null default now(),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade
);
-- One table for everything that is "a thing someone has to close out".
create table public.items (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  kind text not null default 'todo' check (kind in ('todo','punch','rfi','selection','submittal','permit','safety','warranty')),
  title text not null, body text, answer text,
  contact_id uuid, due date,
  done boolean not null default false,
  created_at timestamptz not null default now(),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade,
  foreign key (contact_id, org_id) references public.contacts (id, org_id) on delete set null (contact_id)
);
create table public.files (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  path text not null unique, name text not null, mime text,
  created_at timestamptz not null default now(),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade
);
create table public.messages (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.orgs on delete cascade,
  job_id uuid, contact_id uuid,
  direction text not null check (direction in ('in','out')),
  channel text not null check (channel in ('sms','email','site','portal')),
  subject text, body text not null,
  address text, sender text,
  status text not null check (status in ('new','handled','queued','sending','sent','failed')),
  intent text, note text, external_id text unique,
  created_at timestamptz not null default now(),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade,
  foreign key (contact_id, org_id) references public.contacts (id, org_id) on delete set null (contact_id)
);
create table public.updates (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null, job_id uuid not null,
  title text not null, body text not null,
  created_at timestamptz not null default now(),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade
);
create table public.approvals (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.orgs on delete cascade,
  job_id uuid,
  kind text not null check (kind in ('send_message','client_update','award_bid','change_order','bill','invoice','schedule_shift','alert')),
  severity text not null default 'normal' check (severity in ('low','normal','high','critical')),
  title text not null, summary text,
  facts text,                       -- written by the database from the real record, never by an agent
  payload jsonb not null default '{}',
  amount numeric(14,2),
  source text not null,
  dedupe text,
  status text not null default 'pending' check (status in ('pending','approved','rejected','auto')),
  decided_by uuid, decided_at timestamptz,
  created_at timestamptz not null default now(),
  unique (org_id, dedupe),
  foreign key (job_id, org_id) references public.jobs (id, org_id) on delete cascade
);
create table public.automations (
  org_id uuid not null references public.orgs on delete cascade,
  key text not null,
  mode text not null default 'ask' check (mode in ('off','ask','auto')),
  primary key (org_id, key)
);
create table public.agent_keys (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.orgs on delete cascade,
  name text not null, hash text not null unique, hint text not null,
  last_used timestamptz, created_at timestamptz not null default now()
);
create table public.agent_log (
  id bigint generated always as identity primary key,
  org_id uuid not null references public.orgs on delete cascade,
  job_id uuid, agent text not null, action text not null, detail jsonb,
  created_at timestamptz not null default now()
);

do $$ declare t text; begin
  foreach t in array array['budget_lines','tasks','bids','commitments','costs','daily_logs','items','files','updates','messages','approvals'] loop
    execute format('create index on public.%I (job_id)', t);
    execute format('create index on public.%I (org_id)', t);
  end loop;
end $$;
create index on public.contacts (org_id);
create index on public.jobs (org_id);
create index on public.change_orders (org_id);
create index on public.invoices (org_id);
create index on public.agent_log (org_id, id desc);
create index on public.messages (status) where status = 'queued';

-- Fill org, numbers and derived fields.
create or replace function private.fill() returns trigger
language plpgsql security definer set search_path = '' as $$
declare j public.jobs;
begin
  if new.job_id is not null then
    select * into j from public.jobs where id = new.job_id;
    if new.org_id is null then new.org_id := j.org_id; end if;
  end if;
  if tg_table_name in ('change_orders','invoices') then
    if new.number is null then
      perform 1 from public.jobs where id = new.job_id for update;
      execute format('select coalesce(max(number),0)+1 from public.%I where job_id=$1', tg_table_name) into new.number using new.job_id;
    end if;
  end if;
  if tg_table_name = 'invoices' then
    new.retainage := round(new.amount * coalesce(j.retainage_pct,0) / 100, 2);
  end if;
  return new;
end $$;
do $$ declare t text; begin
  foreach t in array array['budget_lines','tasks','bids','commitments','costs','daily_logs','items','files','updates','change_orders','invoices'] loop
    execute format('create trigger fill before insert on public.%I for each row execute function private.fill()', t);
  end loop;
end $$;

create or replace function private.task_status() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.status = 'done' then
    new.pct := 100; new.done_on := coalesce(new.done_on, current_date);
  else
    new.done_on := null;
    if new.pct = 100 then new.pct := 95; end if;
    if new.pct > 0 and new.status = 'todo' then new.status := 'doing'; end if;
  end if;
  return new;
end $$;
create trigger task_status before insert or update on public.tasks for each row execute function private.task_status();
create or replace function private.task_gone() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  update public.tasks set depends_on = array_remove(depends_on, old.id) where job_id = old.job_id and old.id = any(depends_on);
  return null;
end $$;
create trigger task_gone after delete on public.tasks for each row execute function private.task_gone();

-- Access: field crew see work, not money.
create or replace function private.role_in(o uuid) returns text
language sql stable security definer set search_path = '' as
$$ select role from public.members where org_id = o and user_id = auth.uid() $$;
create or replace function private.is_member(o uuid) returns boolean
language sql stable security definer set search_path = '' as $$ select private.role_in(o) is not null $$;
create or replace function private.is_manager(o uuid) returns boolean
language sql stable security definer set search_path = '' as $$ select coalesce(private.role_in(o) in ('owner','pm'), false) $$;
revoke all on all functions in schema private from public;
grant execute on function private.role_in(uuid), private.is_member(uuid), private.is_manager(uuid), private.add_workdays(date,int), private.task_status() to authenticated, service_role;

revoke all on all tables in schema public from anon, authenticated;
do $$ declare t text; begin
  foreach t in array array['orgs','members','invites','contacts','jobs','change_orders','budget_lines','tasks','bids','commitments','costs','invoices','daily_logs','items','files','messages','updates','approvals','automations','agent_keys','agent_log'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
  -- whole team
  foreach t in array array['tasks','daily_logs','items','files'] loop
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('create policy team on public.%I for all to authenticated using (private.is_member(org_id)) with check (private.is_member(org_id))', t);
  end loop;
  -- managers only
  foreach t in array array['change_orders','budget_lines','bids','commitments','costs','invoices','messages','updates'] loop
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('create policy managers on public.%I for all to authenticated using (private.is_manager(org_id)) with check (private.is_manager(org_id))', t);
  end loop;
end $$;
grant select, insert, update, delete on public.contacts to authenticated;
create policy manage on public.contacts for all to authenticated using (private.is_manager(org_id)) with check (private.is_manager(org_id));
grant select, insert, update, delete on public.jobs to authenticated;
create policy manage on public.jobs for all to authenticated using (private.is_manager(org_id)) with check (private.is_manager(org_id));
grant select, update (name, tz, sms_number, reply_email) on public.orgs to authenticated;
create policy see on public.orgs for select to authenticated using (private.is_member(id));
create policy edit on public.orgs for update to authenticated using (private.role_in(id) = 'owner') with check (private.role_in(id) = 'owner');
grant select, delete on public.members to authenticated;
create policy see on public.members for select to authenticated using (private.is_member(org_id));
create policy remove on public.members for delete to authenticated using (private.role_in(org_id) = 'owner' and user_id <> auth.uid());
grant select, insert, delete on public.invites to authenticated;
create policy own on public.invites for all to authenticated using (private.role_in(org_id) = 'owner') with check (private.role_in(org_id) = 'owner');
grant select on public.approvals, public.agent_log to authenticated;
create policy see on public.approvals for select to authenticated using (private.is_manager(org_id));
create policy see on public.agent_log for select to authenticated using (private.is_manager(org_id));
grant select, update (mode) on public.automations to authenticated;
create policy see on public.automations for select to authenticated using (private.is_manager(org_id));
create policy edit on public.automations for update to authenticated using (private.role_in(org_id) = 'owner') with check (private.role_in(org_id) = 'owner');
grant select (id, org_id, name, hint, last_used, created_at), delete on public.agent_keys to authenticated;
create policy own on public.agent_keys for all to authenticated using (private.role_in(org_id) = 'owner') with check (private.role_in(org_id) = 'owner');

-- Field crew get a job list with no money, client or portal link in it.
create or replace function public.crew_jobs() returns table (id uuid, org_id uuid, name text, kind text, status text, address text, scope text, start_date date)
language sql stable security definer set search_path = '' as
$$ select id, org_id, name, kind, status, address, scope, start_date from public.jobs where private.is_member(org_id) $$;
revoke all on function public.crew_jobs() from public, anon;
grant execute on function public.crew_jobs() to authenticated, service_role;

create view public.line_financials with (security_invoker = true) as
select l.id, l.job_id, l.org_id, l.cost as budget,
  coalesce(c.amt,0) as committed, coalesce(a.amt,0) as actual,
  greatest(l.cost, coalesce(c.amt,0), coalesce(a.amt,0)) as projected
from public.budget_lines l
left join (select line_id, sum(amount) amt from public.commitments group by 1) c on c.line_id = l.id
left join (select line_id, sum(amount) amt from public.costs where status in ('approved','paid') group by 1) a on a.line_id = l.id;

create view public.job_financials with (security_invoker = true) as
select j.id as job_id, j.org_id,
  coalesce(b.cost,0) as budget,
  coalesce(j.contract_amount, b.base_price, 0)
    + coalesce((select sum(price) from public.change_orders where job_id=j.id and status='approved'),0) as contract,
  coalesce((select sum(amount) from public.commitments where job_id=j.id),0) as committed,
  coalesce((select sum(amount) from public.costs where job_id=j.id and status in ('approved','paid')),0) as actual,
  coalesce((select sum(amount) from public.costs where job_id=j.id and status='pending'),0) as pending_bills,
  coalesce((select sum(projected) from public.line_financials where job_id=j.id),0)
    + coalesce((select sum(amount) from public.costs where job_id=j.id and line_id is null and status in ('approved','paid')),0) as projected_cost,
  coalesce((select sum(amount) from public.invoices where job_id=j.id and status in ('sent','paid')),0) as invoiced,
  coalesce((select sum(paid) from public.invoices where job_id=j.id and status in ('sent','paid')),0) as received,
  coalesce((select sum(retainage) from public.invoices where job_id=j.id and status in ('sent','paid')),0) as retainage
from public.jobs j
left join (select l.job_id, sum(l.cost) cost,
    sum(l.price) filter (where l.change_order_id is null) base_price
  from public.budget_lines l group by l.job_id) b on b.job_id = j.id;
revoke all on public.line_financials, public.job_financials from anon, authenticated;
grant select on public.line_financials, public.job_financials to authenticated, service_role;
