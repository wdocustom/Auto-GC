-- Business rules: effects, scheduling, approvals, templates, automations, agents, portal.

---------- effects that follow a status change, whoever makes it
create or replace function private.co_effect() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.status = 'approved' and old.status <> 'approved' then
    new.decided_at := now();
    insert into public.budget_lines (job_id, org_id, change_order_id, code, name, unit_cost, markup_pct, sort)
    values (new.job_id, new.org_id, new.id, 'CO-' || new.number, new.title, new.cost, 0, 9000 + new.number);
  elsif old.status = 'approved' then
    raise exception 'An approved change order can''t be edited. Create a new one.';
  end if;
  return new;
end $$;
create trigger co_effect before update on public.change_orders for each row execute function private.co_effect();

create or replace function private.bid_effect() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.status = 'awarded' and old.status <> 'awarded' then
    if new.amount is null then raise exception 'This bid has no price yet.'; end if;
    insert into public.commitments (job_id, org_id, contact_id, line_id, bid_id, title, amount)
    values (new.job_id, new.org_id, new.contact_id, new.line_id, new.id, new.scope, new.amount);
    if new.line_id is not null then
      update public.bids set status = 'declined'
      where line_id = new.line_id and id <> new.id and status in ('requested','received');
    end if;
  elsif new.status = 'requested' and new.amount is not null and old.amount is null then
    new.status := 'received';
  end if;
  return new;
end $$;
create trigger bid_effect before update on public.bids for each row execute function private.bid_effect();

---------- schedule
create or replace function private.cascade(j uuid) returns int
language plpgsql security definer set search_path = '' as $$
declare r record; moved uuid[] := '{}'; changed boolean; pass int := 0;
begin
  loop
    changed := false; pass := pass + 1;
    if pass > 300 then raise exception 'The schedule has a loop: a task depends on itself.'; end if;
    for r in
      select t.id, max(private.add_workdays(d.end_date, 1)) as earliest
      from public.tasks t join public.tasks d on d.id = any(t.depends_on) and d.job_id = j and d.status <> 'done'
      where t.job_id = j and t.status not in ('done','doing')
      group by t.id, t.start_date having max(private.add_workdays(d.end_date, 1)) > t.start_date
    loop
      update public.tasks set start_date = r.earliest where id = r.id;
      moved := array_append(moved, r.id); changed := true;
    end loop;
    exit when not changed;
  end loop;
  return (select count(distinct x) from unnest(moved) x);
end $$;

create or replace function public.move_task(p_task uuid, p_start date, p_days int) returns int
language plpgsql security definer set search_path = '' as $$
declare t public.tasks;
begin
  select * into t from public.tasks where id = p_task;
  if not private.is_member(t.org_id) then raise exception 'Not allowed' using errcode = '42501'; end if;
  update public.tasks set start_date = private.add_workdays(p_start, 0), days = p_days where id = p_task;
  return private.cascade(t.job_id);
end $$;

create or replace function private.downstream(p_task uuid) returns table (id uuid)
language sql stable set search_path = '' as $$
  with recursive d as (
    select t.id, t.job_id from public.tasks t where t.id = p_task
    union
    select t.id, t.job_id from public.tasks t join d on t.job_id = d.job_id and d.id = any(t.depends_on)
  ) select d.id from d join public.tasks t on t.id = d.id where d.id <> p_task and t.status <> 'done'
$$;

---------- approvals
create or replace function private.money(n numeric) returns text
language sql immutable set search_path = '' as $$ select '$' || trim(to_char(n, 'FM999,999,999,990.00')) $$;

-- What the approver is really agreeing to, read from the record itself.
create or replace function private.facts(o uuid, k text, p jsonb, out facts text, out amt numeric)
language plpgsql stable security definer set search_path = '' as $$
declare r record;
begin
  if k = 'award_bid' then
    select b.*, c.name as sub, l.cost as budget into r from public.bids b join public.contacts c on c.id = b.contact_id
      left join public.budget_lines l on l.id = b.line_id
      where b.id = (p->>'bid_id')::uuid and b.org_id = o and b.status in ('requested','received') and b.amount is not null;
    if found then amt := r.amount; facts := r.sub || ' · ' || r.scope || ' · ' || private.money(r.amount) || coalesce(' · budget ' || private.money(r.budget), ''); end if;
  elsif k = 'change_order' then
    select * into r from public.change_orders where id = (p->>'change_order_id')::uuid and org_id = o and status = 'draft';
    if found then amt := r.price; facts := 'CO-' || r.number || ' ' || r.title || ' · client pays ' || private.money(r.price) || ' · costs you ' || private.money(r.cost) || ' · ' || r.days || ' days'; end if;
  elsif k = 'bill' then
    select b.*, c.name as sub into r from public.costs b left join public.contacts c on c.id = b.contact_id
      where b.id = (p->>'cost_id')::uuid and b.org_id = o and b.status = 'pending';
    if found then amt := r.amount; facts := coalesce(r.sub, 'No vendor') || ' · ' || r.title || coalesce(' #' || r.ref, '') || ' · ' || private.money(r.amount); end if;
  elsif k = 'invoice' then
    select i.*, c.name as client into r from public.invoices i join public.jobs j on j.id = i.job_id left join public.contacts c on c.id = j.client_id
      where i.id = (p->>'invoice_id')::uuid and i.org_id = o and i.status = 'draft';
    if found then amt := r.amount - r.retainage; facts := coalesce(r.client, 'No client set') || ' · Invoice ' || r.number || ' ' || r.title || ' · due now ' || private.money(amt); end if;
  elsif k = 'schedule_shift' then
    select t.*, (select count(*) from private.downstream(t.id)) as n into r from public.tasks t
      where t.id = (p->>'task_id')::uuid and t.org_id = o and t.status <> 'done' and (p->>'days')::int between 1 and 250;
    if found then facts := r.name || ' runs ' || (p->>'days') || ' workdays longer, to ' || to_char(private.add_workdays(r.start_date, r.days - 1 + (p->>'days')::int), 'Mon FMDD') || ' · ' || r.n || ' later tasks follow it'; end if;
  elsif k = 'send_message' then
    select * into r from public.contacts where id = (p->>'contact_id')::uuid and org_id = o;
    if found and p->>'channel' in ('sms','email') and coalesce(p->>'body','') <> '' then
      facts := case p->>'channel' when 'sms' then 'Text to ' else 'Email to ' end || r.name || ' · ' ||
        coalesce(case p->>'channel' when 'sms' then r.phone else r.email end, 'no ' || case p->>'channel' when 'sms' then 'phone' else 'email' end || ' on file');
    end if;
  elsif k = 'client_update' then
    if coalesce(p->>'body','') <> '' then facts := 'Shows on the client portal'; end if;
  elsif k = 'alert' then facts := '';
  end if;
  if facts is null then raise exception 'Nothing matches this % request, or it was already handled.', replace(k,'_',' '); end if;
end $$;

create or replace function private.queue_message(o uuid, j uuid, c uuid, ch text, subj text, b text) returns void
language plpgsql security definer set search_path = '' as $$
declare r public.contacts; addr text;
begin
  select * into r from public.contacts where id = c and org_id = o;
  addr := nullif(case ch when 'sms' then r.phone else r.email end, '');
  if addr is null then raise exception '% has no % on file.', coalesce(r.name,'This contact'), case ch when 'sms' then 'phone number' else 'email address' end; end if;
  insert into public.messages (org_id, job_id, contact_id, direction, channel, subject, body, address, status)
  values (o, j, c, 'out', ch, subj, b, addr, 'queued');
end $$;

create or replace function private.execute(a public.approvals) returns void
language plpgsql security definer set search_path = '' as $$
declare f record; t record; cl record; n int;
begin
  select * into f from private.facts(a.org_id, a.kind, a.payload);
  if f.amt is distinct from a.amount or (a.kind in ('award_bid','change_order','bill','invoice','send_message') and f.facts is distinct from a.facts) then raise exception 'The details changed after this was requested. Reject it and ask again.'; end if;
  case a.kind
  when 'send_message' then
    perform private.queue_message(a.org_id, a.job_id, (a.payload->>'contact_id')::uuid, a.payload->>'channel', a.payload->>'subject', a.payload->>'body');
  when 'client_update' then
    insert into public.updates (org_id, job_id, title, body) values (a.org_id, a.job_id, coalesce(a.payload->>'title', a.title), a.payload->>'body');
  when 'award_bid' then update public.bids set status = 'awarded' where id = (a.payload->>'bid_id')::uuid;
  when 'change_order' then update public.change_orders set status = 'sent' where id = (a.payload->>'change_order_id')::uuid;
  when 'bill' then update public.costs set status = 'approved' where id = (a.payload->>'cost_id')::uuid;
  when 'invoice' then update public.invoices set status = 'sent', due = coalesce(due, current_date + 14) where id = (a.payload->>'invoice_id')::uuid;
  when 'schedule_shift' then
    create temp table if not exists _before (id uuid, start_date date) on commit drop;
    delete from _before where true;
    insert into _before select id, start_date from public.tasks where job_id = a.job_id;
    update public.tasks set days = days + (a.payload->>'days')::int where id = (a.payload->>'task_id')::uuid;
    perform private.cascade(a.job_id);
    for t in select x.*, b.start_date as was, c.phone, j.name as job from public.tasks x join _before b on b.id = x.id
        join public.contacts c on c.id = x.contact_id join public.jobs j on j.id = x.job_id
        where x.start_date <> b.start_date and nullif(c.phone,'') is not null
    loop
      perform private.queue_message(a.org_id, a.job_id, t.contact_id, 'sms', null,
        t.job || ': ' || t.name || ' moved from ' || to_char(t.was,'Mon FMDD') || ' to ' || to_char(t.start_date,'Mon FMDD') || '. Reply OK to confirm or tell us if that is a problem.');
    end loop;
  when 'alert' then null;
  end case;
  -- Tell the client when something is waiting for them.
  if a.kind in ('change_order','invoice','client_update') then
    select c.id, c.email, j.name into cl from public.jobs j join public.contacts c on c.id = j.client_id where j.id = a.job_id;
    if nullif(cl.email,'') is not null then
      perform private.queue_message(a.org_id, a.job_id, cl.id, 'email',
        cl.name || ': ' || case a.kind when 'change_order' then 'change order to review' when 'invoice' then 'new invoice' else 'project update' end,
        case a.kind when 'client_update' then a.payload->>'body' else f.facts end || E'\n\nView it here: {portal}');
    end if;
  end if;
end $$;

create or replace function private.propose(o uuid, j uuid, k text, ttl text, summ text, p jsonb, sev text, src text, dd text, m text default 'ask') returns uuid
language plpgsql security definer set search_path = '' as $$
declare f record; a public.approvals;
begin
  if dd is not null and exists (select 1 from public.approvals where org_id = o and dedupe = dd) then return null; end if;
  select * into f from private.facts(o, k, p);
  insert into public.approvals (org_id, job_id, kind, severity, title, summary, facts, payload, amount, source, dedupe)
  values (o, j, k, coalesce(sev,'normal'), ttl, summ, f.facts, p, f.amt, src, dd) returning * into a;
  -- Only messages, updates and schedule moves can ever run on their own. Money always waits.
  if m = 'auto' and k in ('send_message','client_update','schedule_shift') then
    begin
      perform private.execute(a);
      update public.approvals set status = 'auto', decided_at = now() where id = a.id;
    exception when others then
      update public.approvals set summary = coalesce(summary || E'\n','') || 'Could not run by itself: ' || sqlerrm where id = a.id;
    end;
  end if;
  return a.id;
end $$;

create or replace function public.decide(p_id uuid, p_approve boolean, p_body text default null) returns void
language plpgsql security definer set search_path = '' as $$
declare a public.approvals;
begin
  select * into a from public.approvals where id = p_id for update;
  if a.id is null or not private.is_manager(a.org_id) then raise exception 'Not allowed' using errcode = '42501'; end if;
  if a.status <> 'pending' then raise exception 'This was already decided.'; end if;
  if p_approve then
    if p_body is not null and a.kind in ('send_message','client_update') then a.payload := a.payload || jsonb_build_object('body', p_body); end if;
    perform private.execute(a);
  end if;
  update public.approvals set status = case when p_approve then 'approved' else 'rejected' end, payload = a.payload,
    decided_by = auth.uid(), decided_at = now() where id = p_id;
end $$;

-- Humans use the same queue-free path for their own sends.
create or replace function public.request(p_kind text, p_job uuid, p_title text, p_payload jsonb) returns uuid
language plpgsql security definer set search_path = '' as $$
declare o uuid;
begin
  select org_id into o from public.jobs where id = p_job;
  if not private.is_manager(o) then raise exception 'Not allowed' using errcode = '42501'; end if;
  return private.propose(o, p_job, p_kind, p_title, null, p_payload, 'normal', 'You', null);
end $$;

---------- company setup
create or replace function public.create_org(p_name text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare o uuid; e text;
begin
  if auth.uid() is null then raise exception 'Sign in first' using errcode = '42501'; end if;
  if (select count(*) from public.members where user_id = auth.uid() and role = 'owner') >= 3 then raise exception 'Company limit reached.'; end if;
  select email into e from auth.users where id = auth.uid();
  insert into public.orgs (name, reply_email) values (p_name, e) returning id into o;
  insert into public.members values (o, auth.uid(), 'owner', e);
  insert into public.automations (org_id, key) select o, k from unnest(array['bid_chase','start_confirm','slip','insurance','overrun','invoice_chase','weekly_update','log_reminder']) k;
  return o;
end $$;
create or replace function public.accept_invites() returns int
language plpgsql security definer set search_path = '' as $$
declare e text; n int;
begin
  select lower(email) into e from auth.users where id = auth.uid() and email_confirmed_at is not null;
  if e is null then return 0; end if;
  insert into public.members select org_id, auth.uid(), role, e from public.invites where email = e on conflict do nothing;
  get diagnostics n = row_count;
  delete from public.invites where email = e;
  return n;
end $$;
create or replace function public.create_agent_key(p_org uuid, p_name text) returns text
language plpgsql security definer set search_path = '' as $$
declare k text := 'agc_' || replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
begin
  if private.role_in(p_org) is distinct from 'owner' then raise exception 'Only an owner can do this' using errcode = '42501'; end if;
  insert into public.agent_keys (org_id, name, hash, hint) values (p_org, p_name, encode(sha256(k::bytea),'hex'), right(k,4));
  return k;
end $$;

---------- job templates: key|name|trade|workdays|after|lead days|I = inspection
create or replace function private.template(k text) returns text language sql immutable set search_path = '' as $$
select case k
when 'remodel' then 'permit|Permits and approvals|Admin|10||0|
demo|Demolition|Demo|3|permit|5|
frame|Framing changes|Framing|4|demo|7|
plumb|Plumbing rough-in|Plumbing|3|frame|10|
elec|Electrical rough-in|Electrical|3|frame|10|
hvac|HVAC rough-in|HVAC|2|frame|10|
rough|Rough inspection|Admin|1|plumb,elec,hvac|3|I
insul|Insulation|Insulation|1|rough|5|
dry|Drywall|Drywall|6|insul|7|
cab|Cabinets and trim|Carpentry|5|dry|21|
tops|Countertops|Countertops|2|cab|14|
tile|Tile and flooring|Flooring|5|dry|10|
paint|Paint|Painting|4|cab,tile|7|
fix|Fixtures and finish MEP|Plumbing|3|tops,paint|7|
final|Final inspection|Admin|1|fix|3|I
punch|Punch list and clean|General|3|final|3|'
when 'custom_home' then 'permit|Permits and approvals|Admin|20||0|
site|Site prep and excavation|Excavation|5|permit|10|
foot|Footings|Concrete|3|site|10|
footi|Footing inspection|Admin|1|foot|2|I
found|Foundation walls and slab|Concrete|10|footi|7|
frame|Framing|Framing|20|found|14|
roof|Roofing|Roofing|5|frame|14|
win|Windows and exterior doors|Windows|3|frame|45|
plumb|Plumbing rough-in|Plumbing|7|roof|14|
elec|Electrical rough-in|Electrical|7|roof|14|
hvac|HVAC rough-in|HVAC|7|roof|14|
rough|Framing and rough inspection|Admin|2|plumb,elec,hvac,win|3|I
ext|Siding and exterior|Siding|12|win,roof|14|
insul|Insulation|Insulation|3|rough|7|
dry|Drywall|Drywall|12|insul|10|
cab|Cabinets, doors and trim|Carpentry|12|dry|45|
tile|Tile and flooring|Flooring|10|dry|21|
tops|Countertops|Countertops|3|cab|21|
paint|Interior paint|Painting|8|cab|10|
fix|Fixtures and finish MEP|Plumbing|7|tops,paint,tile|14|
land|Driveway and landscaping|Landscaping|7|ext|14|
final|Final inspection and occupancy|Admin|2|fix,land|3|I
punch|Punch list and walkthrough|General|5|final|3|'
when 'commercial' then 'pre|Preconstruction and submittals|Admin|15||0|
permit|Permits|Admin|15|pre|0|
mob|Mobilize and protect|General|2|permit|7|
demo|Demolition|Demo|5|mob|10|
frame|Metal framing|Framing|8|demo|14|
sprink|Fire sprinkler rough|Fire protection|5|frame|21|
plumb|Plumbing rough-in|Plumbing|5|frame|14|
elec|Electrical and low voltage rough|Electrical|8|frame|14|
hvac|HVAC rough-in|HVAC|8|frame|21|
above|In-wall and above-ceiling inspection|Admin|2|sprink,plumb,elec,hvac|3|I
dry|Drywall|Drywall|8|above|10|
ceil|Ceiling grid and tile|Ceilings|5|dry|14|
paint|Paint|Painting|5|dry|10|
floor|Flooring|Flooring|5|paint|21|
mill|Doors, millwork and glazing|Carpentry|6|paint|45|
fix|Finish MEP and fire alarm|Electrical|6|ceil,mill|14|
final|Final inspections and occupancy|Admin|3|fix,floor|5|I
close|Punch, closeout and turnover|General|5|final|3|'
end $$;

create or replace function private.apply_template(j uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare job public.jobs; ln text; f text[]; ids jsonb := '{}'; tid uuid; n int := 0; deps uuid[];
begin
  select * into job from public.jobs where id = j;
  if exists (select 1 from public.tasks where job_id = j) or exists (select 1 from public.budget_lines where job_id = j) then
    raise exception 'This job already has a schedule or budget.';
  end if;
  foreach ln in array string_to_array(private.template(job.kind), E'\n') loop
    f := string_to_array(ln, '|'); n := n + 1;
    select coalesce(array_agg((ids->>d)::uuid), '{}') into deps from unnest(string_to_array(nullif(f[5],''), ',')) d;
    insert into public.tasks (org_id, job_id, name, trade, days, lead_days, depends_on, start_date, inspection, sort)
    values (job.org_id, j, f[2], f[3], f[4]::int, f[6]::int, deps, private.add_workdays(coalesce(job.start_date, current_date), 0), f[7] = 'I', n)
    returning id into tid;
    ids := ids || jsonb_build_object(f[1], tid);
    if f[7] <> 'I' then
      insert into public.budget_lines (org_id, job_id, code, name, trade, sort) values (job.org_id, j, lpad((n*10)::text,3,'0'), f[2], f[3], n);
    end if;
  end loop;
  perform private.cascade(j);
end $$;
create or replace function public.apply_template(p_job uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_manager((select org_id from public.jobs where id = p_job)) then raise exception 'Not allowed' using errcode = '42501'; end if;
  perform private.apply_template(p_job);
end $$;

---------- automations
create or replace function private.run_automations(o uuid) returns int
language plpgsql security definer set search_path = '' as $$
declare m jsonb; r record; today date; org public.orgs; n0 int; wk text; body text; late int;
begin
  select * into org from public.orgs where id = o;
  today := (now() at time zone org.tz)::date; wk := to_char(today,'IYYY-IW');
  select jsonb_object_agg(key, mode) into m from public.automations where org_id = o;
  select count(*) into n0 from public.approvals where org_id = o;

  if m->>'bid_chase' <> 'off' then for r in
    select b.*, c.name sub, c.person, c.phone, c.email, j.name job from public.bids b join public.contacts c on c.id=b.contact_id join public.jobs j on j.id=b.job_id
    where b.org_id=o and b.status='requested' and not j.agents_paused and j.status in ('estimating','active')
      and (b.due <= today + 1 or b.created_at < now() - interval '3 days') and coalesce(nullif(c.phone,''),nullif(c.email,'')) is not null
  loop perform private.propose(o, r.job_id, 'send_message', 'Chase '||r.sub||' for a bid', 'Asked '||to_char(r.created_at,'Mon FMDD')||coalesce(', due '||to_char(r.due,'Mon FMDD'),'')||', no price yet.',
    jsonb_build_object('contact_id',r.contact_id,'channel',case when nullif(r.phone,'') is null then 'email' else 'sms' end,'subject','Bid: '||r.job,
      'body','Hi '||coalesce(r.person,r.sub)||', checking on your bid for '||r.scope||' at '||r.job||'. Can you get us a price'||case when r.due>=today then ' by '||to_char(r.due,'Mon FMDD') else ' this week' end||'? If you are passing, just let us know.'),
    'normal','Bid follow-up','bid:'||r.id||':'||wk, m->>'bid_chase'); end loop; end if;

  if m->>'start_confirm' <> 'off' then for r in
    select t.*, c.name sub, c.person, c.phone, c.email, j.name job, j.address from public.tasks t join public.contacts c on c.id=t.contact_id join public.jobs j on j.id=t.job_id
    where t.org_id=o and t.status='todo' and j.status='active' and not j.agents_paused and t.start_date between today and today + t.lead_days
      and coalesce(nullif(c.phone,''),nullif(c.email,'')) is not null
  loop perform private.propose(o, r.job_id, 'send_message', 'Confirm '||r.sub||' for '||r.name, 'Starts '||to_char(r.start_date,'Dy Mon FMDD')||'.',
    jsonb_build_object('contact_id',r.contact_id,'channel',case when nullif(r.phone,'') is null then 'email' else 'sms' end,'subject','Schedule: '||r.job,
      'body','Hi '||coalesce(r.person,r.sub)||', you are on the schedule for '||r.name||' at '||r.job||coalesce(', '||r.address,'')||', starting '||to_char(r.start_date,'Dy Mon FMDD')||' for '||r.days||' day'||case when r.days=1 then '' else 's' end||'. Reply YES to confirm or tell us what works.'),
    'normal','Start confirmation','start:'||r.id||':'||r.start_date, m->>'start_confirm'); end loop; end if;

  if m->>'slip' <> 'off' then for r in
    select t.*, j.name job from public.tasks t join public.jobs j on j.id=t.job_id
    where t.org_id=o and t.status<>'done' and t.end_date < today and j.status='active' and not j.agents_paused
      and not exists (select 1 from public.tasks d where d.id = any(t.depends_on) and d.status<>'done')
  loop
    select count(*) into late from generate_series(r.end_date + 1, today, interval '1 day') g where extract(isodow from g) <= 5;
    late := late + greatest(1, ceil(r.days * (100 - r.pct) / 100.0)::int);  -- plus the work still left
    if late between 1 and 250 then
      perform private.propose(o, r.job_id, 'schedule_shift', r.name||' is running late', 'Was due '||to_char(r.end_date,'Mon FMDD')||', now '||r.pct||'% done. This moves the later tasks and texts any subs affected.',
        jsonb_build_object('task_id',r.id,'days',late), 'high','Schedule watch','slip:'||r.id||':'||r.end_date, m->>'slip');
    end if;
  end loop; end if;

  if m->>'insurance' <> 'off' then for r in
    select c.* from public.contacts c where c.org_id=o and c.kind='sub' and c.coi_expires <= today + 14
      and exists (select 1 from public.tasks t join public.jobs j on j.id=t.job_id where t.contact_id=c.id and t.status<>'done' and j.status='active' and not j.agents_paused)
  loop
    if coalesce(nullif(r.email,''),nullif(r.phone,'')) is null then
      perform private.propose(o, null, 'alert', r.name||' insurance '||case when r.coi_expires<today then 'has expired' else 'expires soon' end, 'Certificate date '||to_char(r.coi_expires,'Mon FMDD')||'. No phone or email on file to chase it.', '{}','high','Insurance watch','coi:'||r.id||':'||r.coi_expires);
    else
      perform private.propose(o, null, 'send_message', r.name||' insurance '||case when r.coi_expires<today then 'has expired' else 'expires soon' end, 'Certificate date '||to_char(r.coi_expires,'Mon FMDD')||', with work still scheduled.',
        jsonb_build_object('contact_id',r.id,'channel',case when nullif(r.email,'') is null then 'sms' else 'email' end,'subject','Updated insurance certificate needed',
          'body','Hi '||coalesce(r.person,r.name)||', our copy of your insurance certificate '||case when r.coi_expires<today then 'expired ' else 'expires ' end||to_char(r.coi_expires,'Mon FMDD')||'. Please send a current one before your next day on site. Thank you.'),
        case when r.coi_expires<today then 'high' else 'normal' end,'Insurance watch','coi:'||r.id||':'||r.coi_expires||case when r.coi_expires<today then ':x' else '' end, m->>'insurance');
    end if;
  end loop; end if;

  if m->>'overrun' <> 'off' then for r in
    select l.name, f.*, j.name job from public.line_financials f join public.budget_lines l on l.id=f.id join public.jobs j on j.id=f.job_id
    where f.org_id=o and j.status in ('active','estimating') and f.budget > 0 and greatest(f.committed,f.actual) > f.budget * 1.02
  loop perform private.propose(o, r.job_id, 'alert', r.name||' is over budget', private.money(greatest(r.committed,r.actual))||' against a budget of '||private.money(r.budget)||' ('||private.money(greatest(r.committed,r.actual)-r.budget)||' over). If the client changed the scope, this may be a change order.',
    jsonb_build_object('line_id',r.id),'high','Cost watch','over:'||r.id||':'||greatest(r.committed,r.actual)); end loop; end if;

  if m->>'invoice_chase' <> 'off' then for r in
    select i.*, c.id cid, c.name client, c.person, c.email, c.phone, j.name job from public.invoices i join public.jobs j on j.id=i.job_id join public.contacts c on c.id=j.client_id
    where i.org_id=o and i.status='sent' and i.due < today and i.paid < i.amount - i.retainage and not j.agents_paused and coalesce(nullif(c.email,''),nullif(c.phone,'')) is not null
  loop perform private.propose(o, r.job_id, 'send_message', 'Invoice '||r.number||' is '||(today-r.due)||' days overdue', private.money(r.amount-r.retainage-r.paid)||' still open.',
    jsonb_build_object('contact_id',r.cid,'channel',case when nullif(r.email,'') is null then 'sms' else 'email' end,'subject',r.job||': invoice '||r.number,
      'body','Hi '||coalesce(r.person,r.client)||', a reminder that invoice '||r.number||' for '||r.job||' was due '||to_char(r.due,'Mon FMDD')||', with '||private.money(r.amount-r.retainage-r.paid)||' open. If it is already on the way, thank you. Any questions, just reply.'),
    'normal','Invoice follow-up','inv:'||r.id||':'||wk, m->>'invoice_chase'); end loop; end if;

  if m->>'weekly_update' <> 'off' and extract(isodow from today) = 5 then for r in
    select j.* from public.jobs j where j.org_id=o and j.status='active' and not j.agents_paused
  loop
    select concat_ws(E'\n\n',
      'Finished this week: '||(select string_agg(name, ', ' order by done_on) from public.tasks where job_id=r.id and status='done' and done_on > today-7)||'.',
      'Under way: '||(select string_agg(name||' ('||pct||'%)', ', ' order by start_date) from public.tasks where job_id=r.id and status='doing')||'.',
      'Coming up: '||(select string_agg(name||' '||to_char(start_date,'Mon FMDD'), ', ' order by start_date) from public.tasks where job_id=r.id and status='todo' and start_date between today and today+10)||'.',
      'We need from you: '||(select string_agg(title, ', ' order by due) from public.items where job_id=r.id and kind='selection' and not done)||'.') into body;
    if body <> '' then perform private.propose(o, r.id, 'client_update', 'Weekly update for '||r.name, 'Written from this week''s schedule. Edit before sending.', jsonb_build_object('title','Week of '||to_char(today-4,'Mon FMDD'),'body',body),'normal','Weekly update','week:'||r.id||':'||wk, m->>'weekly_update'); end if;
  end loop; end if;

  if m->>'log_reminder' <> 'off' and extract(isodow from today) <= 5 and extract(hour from now() at time zone org.tz) >= 16 then for r in
    select j.* from public.jobs j where j.org_id=o and j.status='active' and not j.agents_paused
      and exists (select 1 from public.tasks where job_id=j.id and status='doing') and not exists (select 1 from public.daily_logs where job_id=j.id and log_date=today)
  loop perform private.propose(o, r.id, 'alert', 'No daily log today for '||r.name, 'Work is under way and nothing has been logged.', '{}','low','Daily log watch','log:'||r.id||':'||today); end loop; end if;

  -- Clear requests whose reason has gone away.
  update public.approvals a set status='rejected', decided_at=now(), summary=coalesce(a.summary,'')||' (Closed: no longer needed.)' where a.org_id=o and a.status='pending' and (
    (a.dedupe like 'bid:%' and exists (select 1 from public.bids b where b.id::text=split_part(a.dedupe,':',2) and b.status<>'requested')) or
    (a.dedupe like 'start:%' and exists (select 1 from public.tasks t where t.id::text=split_part(a.dedupe,':',2) and (t.status<>'todo' or t.start_date::text<>split_part(a.dedupe,':',3)))) or
    (a.dedupe like 'slip:%' and exists (select 1 from public.tasks t where t.id::text=split_part(a.dedupe,':',2) and (t.status='done' or t.end_date::text<>split_part(a.dedupe,':',3)))) or
    (a.dedupe like 'inv:%' and exists (select 1 from public.invoices i where i.id::text=split_part(a.dedupe,':',2) and i.status<>'sent')));
  return (select count(*) from public.approvals where org_id=o) - n0;
end $$;
create or replace function private.run_all() returns void language plpgsql security definer set search_path = '' as $$
declare r record; begin
  for r in select id from public.orgs loop
    begin perform private.run_automations(r.id);
    exception when others then insert into public.agent_log (org_id, agent, action, detail) values (r.id, 'Automations', 'error', jsonb_build_object('error', sqlerrm)); end;
  end loop;
end $$;
create or replace function public.run_now(p_org uuid) returns int
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_manager(p_org) then raise exception 'Not allowed' using errcode = '42501'; end if;
  return private.run_automations(p_org);
end $$;

---------- outside agents (Grok Bot, Claude, anything that speaks MCP)
create or replace function private.agent_cols(t text, creating boolean) returns text[] language sql immutable set search_path = '' as $$
select case t
  when 'jobs' then case when creating then '{name,kind,address,client_id,scope,start_date}' else '{address,scope,start_date}' end::text[]
  when 'contacts' then case when creating then '{kind,name,person,trade,email,phone,license_no,coi_expires,notes}' else '{person,trade,license_no,notes}' end::text[]
  when 'budget_lines' then '{job_id,code,name,trade,qty,unit,unit_cost,markup_pct,sort}'
  when 'tasks' then case when creating then '{job_id,name,trade,contact_id,start_date,days,lead_days,depends_on,inspection,sort}' else '{name,trade,contact_id,lead_days,pct,status}' end::text[]
  when 'bids' then case when creating then '{job_id,contact_id,line_id,scope,due,notes}' else '{amount,due,notes}' end::text[]
  when 'change_orders' then '{job_id,title,description,cost,price,days}'
  when 'costs' then '{job_id,contact_id,line_id,title,ref,amount,bill_date,due}'
  when 'invoices' then '{job_id,title,amount,due}'
  when 'daily_logs' then '{job_id,log_date,crew,weather,notes,author}'
  when 'items' then '{job_id,kind,title,body,answer,contact_id,due,done}'
end::text[] $$;

create or replace function public.agent_call(p_key text, p_tool text, p_args jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare k public.agent_keys; o uuid; j uuid; t text; cols text[]; res jsonb; cur jsonb; d jsonb; org public.orgs;
begin
  select * into k from public.agent_keys where hash = encode(sha256(p_key::bytea),'hex');
  if k.id is null then raise exception 'Unknown agent key' using errcode = '28000'; end if;
  update public.agent_keys set last_used = now() where id = k.id;
  o := k.org_id; t := p_args->>'table'; d := coalesce(p_args->'data','{}');
  select * into org from public.orgs where id = o;

  if p_tool = 'briefing' then
    return jsonb_build_object('company', org.name, 'today', (now() at time zone org.tz)::date,
      'jobs', (select coalesce(jsonb_agg(to_jsonb(j2) - 'portal_token' - 'site_token' || jsonb_build_object('money', to_jsonb(f))),'[]') from public.jobs j2 join public.job_financials f on f.job_id=j2.id where j2.org_id=o and j2.status<>'complete'),
      'new_messages', (select coalesce(jsonb_agg(jsonb_build_object('id',m.id,'job_id',m.job_id,'contact_id',m.contact_id,'from',coalesce(c.name,m.sender,m.address),'body',m.body,'at',m.created_at)),'[]') from public.messages m left join public.contacts c on c.id=m.contact_id where m.org_id=o and m.status='new'),
      'late_tasks', (select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'job_id',x.job_id,'name',x.name,'end_date',x.end_date,'pct',x.pct)),'[]') from public.tasks x join public.jobs jj on jj.id=x.job_id where x.org_id=o and jj.status='active' and x.status<>'done' and x.end_date<current_date),
      'waiting_for_approval', (select coalesce(jsonb_agg(jsonb_build_object('id',id,'kind',kind,'title',title,'facts',facts)),'[]') from public.approvals where org_id=o and status='pending'));
  elsif p_tool = 'get_job' then
    j := (p_args->>'job_id')::uuid;
    select to_jsonb(x) - 'portal_token' - 'site_token' into res from public.jobs x where id=j and org_id=o;
    if res is null then raise exception 'No such job'; end if;
    foreach t in array array['tasks','budget_lines','bids','change_orders','costs','invoices','items','daily_logs'] loop
      execute format('select coalesce(jsonb_agg(to_jsonb(x) - ''org_id'' - ''job_id'' order by x.created_at desc),''[]'') from (select * from public.%I where job_id=$1 order by created_at desc limit 200) x', t) into cur using j;
      res := res || jsonb_build_object(t, cur);
    end loop;
    return res || jsonb_build_object('money', (select to_jsonb(f) from public.job_financials f where f.job_id=j));
  elsif p_tool = 'find_contacts' then
    return (select coalesce(jsonb_agg(to_jsonb(c)-'org_id'),'[]') from (select * from public.contacts where org_id=o
      and (p_args->>'trade' is null or trade ilike '%'||(p_args->>'trade')||'%') and (p_args->>'search' is null or concat_ws(' ',name,person,email,phone) ilike '%'||(p_args->>'search')||'%') order by name limit 100) c);
  end if;

  -- Everything below writes.
  if t is not null and private.agent_cols(t, true) is null then raise exception 'Agents can''t write to %', t; end if;
  if p_tool = 'create_record' then
    j := (d->>'job_id')::uuid;
    if t not in ('jobs','contacts') and not exists (select 1 from public.jobs where id=j and org_id=o) then raise exception 'No such job'; end if;
  elsif p_tool = 'update_record' then
    execute format('select to_jsonb(x) from public.%I x where id=$1 and org_id=$2 for update', t) into cur using (p_args->>'id')::uuid, o;
    if cur is null then raise exception 'No such record'; end if;
    j := case when t='jobs' then (cur->>'id')::uuid else (cur->>'job_id')::uuid end;
    if t in ('change_orders','invoices') and cur->>'status' <> 'draft' then raise exception 'Only drafts can be edited'; end if;
    if t = 'costs' and cur->>'status' <> 'pending' then raise exception 'Only pending bills can be edited'; end if;
    if t = 'bids' and cur->>'status' not in ('requested','received') then raise exception 'This bid is closed'; end if;
  elsif p_tool = 'handle_message' then
    select job_id into j from public.messages where id=(p_args->>'id')::uuid and org_id=o;
  else
    j := (p_args->>'job_id')::uuid;
    if j is not null and not exists (select 1 from public.jobs where id=j and org_id=o) then raise exception 'No such job'; end if;
  end if;
  if exists (select 1 from public.jobs where id=j and agents_paused) then raise exception 'Agents are paused on this job'; end if;
  if t = 'budget_lines' and exists (select 1 from public.jobs where id=j and contract_amount is not null) then raise exception 'The contract is signed. Use a change order.'; end if;

  if p_tool = 'create_record' then
    select array_agg(c) into cols from unnest(private.agent_cols(t,true)) c where d ? c;
    if cols is null then raise exception 'No usable fields. Allowed: %', array_to_string(private.agent_cols(t,true), ', '); end if;
    execute format('insert into public.%I (org_id, %s) select $1, %s from jsonb_populate_record(null::public.%I, $2) returning to_jsonb(%I.*)',
      t, (select string_agg(quote_ident(c),',') from unnest(cols) c), (select string_agg(quote_ident(c),',') from unnest(cols) c), t, t) into res using o, d;
    if t = 'jobs' then
      j := (res->>'id')::uuid; res := res - 'portal_token' - 'site_token';
      if coalesce((p_args->>'use_template')::boolean, false) then perform private.apply_template(j); end if;
    end if;
    if t = 'tasks' then perform private.cascade(j); end if;
  elsif p_tool = 'update_record' then
    select array_agg(c) into cols from unnest(private.agent_cols(t,false)) c where d ? c and c <> 'job_id';
    if cols is null then raise exception 'No usable fields. Allowed: %', array_to_string(private.agent_cols(t,false), ', '); end if;
    execute format('update public.%I x set %s from jsonb_populate_record(null::public.%I, $1) n where x.id=$2 and x.org_id=$3 returning to_jsonb(x.*)',
      t, (select string_agg(format('%I = n.%I',c,c),',') from unnest(cols) c), t) into res using d, (p_args->>'id')::uuid, o;
    if t = 'jobs' then res := res - 'portal_token' - 'site_token'; end if;
  elsif p_tool = 'request_approval' then
    if p_args->>'kind' in ('award_bid','change_order','bill','invoice','schedule_shift') then
      -- the job comes from the record, not from what the agent says
      select x into j from (select job_id x from public.bids where id=(p_args->'payload'->>'bid_id')::uuid and org_id=o union all select job_id from public.change_orders where id=(p_args->'payload'->>'change_order_id')::uuid and org_id=o
        union all select job_id from public.costs where id=(p_args->'payload'->>'cost_id')::uuid and org_id=o union all select job_id from public.invoices where id=(p_args->'payload'->>'invoice_id')::uuid and org_id=o
        union all select job_id from public.tasks where id=(p_args->'payload'->>'task_id')::uuid and org_id=o) q limit 1;
      if exists (select 1 from public.jobs where id=j and agents_paused) then raise exception 'Agents are paused on this job'; end if;
    elsif p_args->>'kind' = 'client_update' and j is null then raise exception 'job_id is required';
    end if;
    res := jsonb_build_object('approval_id', private.propose(o, j, p_args->>'kind', left(p_args->>'title',200), p_args->>'summary', coalesce(p_args->'payload','{}'), p_args->>'severity', k.name,
      coalesce('agent:'||(p_args->>'dedupe_key'), null)), 'status', 'waiting for a person');
  elsif p_tool = 'handle_message' then
    update public.messages set status='handled', intent=p_args->>'intent', note=p_args->>'note' where id=(p_args->>'id')::uuid and org_id=o and direction='in' returning to_jsonb(messages.*) into res;
    if res is null then raise exception 'No such message'; end if;
  else raise exception 'Unknown tool %', p_tool;
  end if;
  insert into public.agent_log (org_id, job_id, agent, action, detail) values (o, j, k.name, p_tool || coalesce(' '||t,''), p_args - 'key');
  return res;
end $$;

---------- client portal and jobsite QR page: a private link is the only key
create or replace function public.portal(p_token uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('company', o.name, 'job', j.name, 'address', j.address, 'status', j.status,
    'tasks', (select coalesce(jsonb_agg(jsonb_build_object('name',name,'start',start_date,'end',end_date,'pct',pct,'status',status) order by start_date, sort),'[]') from public.tasks where job_id=j.id),
    'updates', (select coalesce(jsonb_agg(jsonb_build_object('title',title,'body',body,'at',created_at) order by created_at desc),'[]') from public.updates where job_id=j.id),
    'change_orders', (select coalesce(jsonb_agg(jsonb_build_object('id',id,'number',number,'title',title,'description',description,'price',price,'days',days,'status',status,'decided_by',decided_by) order by number desc),'[]') from public.change_orders where job_id=j.id and status<>'draft'),
    'invoices', (select coalesce(jsonb_agg(jsonb_build_object('number',number,'title',title,'amount',amount,'retainage',retainage,'paid',paid,'due',due,'status',status) order by number desc),'[]') from public.invoices where job_id=j.id and status in ('sent','paid')),
    'selections', (select coalesce(jsonb_agg(jsonb_build_object('id',id,'title',title,'body',body,'due',due,'answer',answer) order by due),'[]') from public.items where job_id=j.id and kind='selection'))
  from public.jobs j join public.orgs o on o.id=j.org_id where j.portal_token=p_token $$;
create or replace function public.portal_decide(p_token uuid, p_co uuid, p_approve boolean, p_name text) returns void
language plpgsql security definer set search_path = '' as $$
declare c public.change_orders;
begin
  if length(trim(coalesce(p_name,''))) < 2 then raise exception 'Type your full name.'; end if;
  select co.* into c from public.change_orders co join public.jobs j on j.id=co.job_id where co.id=p_co and j.portal_token=p_token and co.status='sent' for update of co;
  if c.id is null then raise exception 'This change order is not open.'; end if;
  update public.change_orders set status=case when p_approve then 'approved' else 'declined' end, decided_by=left(trim(p_name),120), decided_at=now() where id=c.id;
  perform private.propose(c.org_id, c.job_id, 'alert', 'Client '||case when p_approve then 'approved' else 'declined' end||' CO-'||c.number||' '||c.title, 'Signed "'||left(trim(p_name),120)||'" on the portal.'||case when p_approve and c.days>0 then ' It adds '||c.days||' workdays, so update the schedule.' else '' end, '{}', case when p_approve then 'normal' else 'high' end, 'Client portal', 'codec:'||c.id);
end $$;
create or replace function public.portal_select(p_token uuid, p_item uuid, p_answer text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.items i set answer=left(p_answer,1000), done=true from public.jobs j where j.id=i.job_id and j.portal_token=p_token and i.id=p_item and i.kind='selection' and not i.done;
  if not found then raise exception 'This selection is closed.'; end if;
end $$;
create or replace function public.post_note(p_token uuid, p_name text, p_body text) returns void
language plpgsql security definer set search_path = '' as $$
declare j public.jobs; ch text;
begin
  select * into j from public.jobs where portal_token=p_token or site_token=p_token;
  if j.id is null then raise exception 'This link is not active.'; end if;
  if length(trim(coalesce(p_body,''))) = 0 then raise exception 'Write a message first.'; end if;
  ch := case when j.portal_token=p_token then 'portal' else 'site' end;
  if (select count(*) from public.messages where job_id=j.id and channel in ('portal','site') and created_at > now() - interval '1 day') >= 60 then raise exception 'Too many messages today. Please call the office.'; end if;
  insert into public.messages (org_id, job_id, contact_id, direction, channel, body, sender, status)
  values (j.org_id, j.id, case ch when 'portal' then j.client_id end, 'in', ch, left(p_body,2000), left(p_name,120), 'new');
end $$;
create or replace function public.site_info(p_token uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('company',o.name,'job',j.name,'address',j.address,
    'tasks',(select coalesce(jsonb_agg(jsonb_build_object('name',name,'start',start_date,'end',end_date,'status',status) order by start_date),'[]') from public.tasks where job_id=j.id and status<>'done' and start_date<=current_date+14))
  from public.jobs j join public.orgs o on o.id=j.org_id where j.site_token=p_token $$;

---------- message transport (used only by the messaging function)
create or replace function public.claim_outbox(p_channels text[]) returns setof jsonb
language sql security definer set search_path = '' as $$
  with q as (select id from public.messages where status='queued' and channel = any(p_channels) order by created_at limit 20 for update skip locked),
  u as (update public.messages m set status='sending' from q where m.id=q.id returning m.*)
  select to_jsonb(u) || jsonb_build_object('from_number',o.sms_number,'company',o.name,'reply_email',o.reply_email,'portal_token',j.portal_token)
  from u join public.orgs o on o.id=u.org_id left join public.jobs j on j.id=u.job_id $$;
create or replace function public.receive_sms(p_to text, p_from text, p_body text, p_sid text) returns void
language plpgsql security definer set search_path = '' as $$
declare o uuid; c uuid; j uuid;
begin
  select id into o from public.orgs where sms_number=p_to; if o is null then return; end if;
  select id into c from public.contacts where org_id=o and right(regexp_replace(phone,'\D','','g'),10)=right(regexp_replace(p_from,'\D','','g'),10) limit 1;
  select job_id into j from public.messages where org_id=o and contact_id=c and direction='out' order by created_at desc limit 1;
  insert into public.messages (org_id, job_id, contact_id, direction, channel, body, address, status, external_id) values (o,j,c,'in','sms',left(p_body,4000),p_from,'new',p_sid) on conflict (external_id) do nothing;
end $$;

---------- who may call what
do $$ declare r record; begin
  for r in select p.oid::regprocedure f, p.proname, n.nspname from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='private' or (n.nspname='public' and p.proname in ('move_task','decide','request','create_org','accept_invites','create_agent_key','apply_template','run_now','agent_call','portal','portal_decide','portal_select','post_note','site_info','claim_outbox','receive_sms'))
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.f);
    execute format('grant execute on function %s to service_role', r.f);
    if r.proname in ('move_task','decide','request','create_org','accept_invites','create_agent_key','run_now') or (r.nspname='public' and r.proname='apply_template')
      or r.proname in ('role_in','is_member','is_manager','add_workdays') then execute format('grant execute on function %s to authenticated', r.f); end if;
    if r.proname in ('portal','portal_decide','portal_select','post_note','site_info') then execute format('grant execute on function %s to anon, authenticated', r.f); end if;
  end loop;
end $$;
