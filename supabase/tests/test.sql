\set ON_ERROR_STOP 1
create function pg_temp.ok(c boolean, m text) returns void language plpgsql as $$ begin if c is not true then raise exception 'FAIL: %', m; end if; raise notice 'ok   %', m; end $$;
create function pg_temp.fails(q text, m text) returns void language plpgsql as $$ begin
  begin execute q; exception when others then raise notice 'ok   % [%]', m, left(sqlerrm,70); return; end; raise exception 'FAIL (should have been refused): %', m; end $$;

select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000001',false);
select id as org from public.orgs limit 1 \gset
select id as j1, portal_token as pt, site_token as st from public.jobs where name='Whitlock Kitchen' \gset
select id as j3 from public.jobs where name='Alvarez Residence' \gset
select public.create_agent_key(:'org','Grok Bot') as key \gset

-- automations: right things, once
select pg_temp.ok((select count(*) from approvals where dedupe like 'slip:%')=1,'late task raised one schedule request');
select pg_temp.ok((select count(*) from approvals where dedupe like 'bid:%')=1,'unanswered bid chased');
select pg_temp.ok((select count(*) from approvals where dedupe like 'coi:%')=1,'expiring insurance flagged');
select pg_temp.ok((select count(*) from approvals where dedupe like 'over:%')=1,'framing overrun flagged');
select pg_temp.ok((select count(*) from approvals where dedupe like 'inv:%')=1,'overdue invoice chased');
select pg_temp.ok(public.run_now(:'org')=0,'second run adds nothing');
select pg_temp.ok((select count(*) from messages where direction='out')=0,'nothing sent without approval');

-- isolation
set role authenticated;
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000002',false);
select pg_temp.ok((select count(*) from jobs)+(select count(*) from tasks)+(select count(*) from contacts)+(select count(*) from approvals)+(select count(*) from job_financials)=0,'stranger sees nothing');
select pg_temp.fails(format('insert into daily_logs (job_id,notes) values (%L,''x'')',:'j1'),'stranger cannot write a log');
select pg_temp.fails(format('select run_now(%L)',:'org'),'stranger cannot run automations');
select pg_temp.fails('select agent_call(''x'',''briefing'',''{}'')','signed-in users cannot call the agent function');
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000003',false);
select pg_temp.ok((select count(*) from tasks)>0 and (select count(*) from crew_jobs())=3,'crew sees schedule');
select pg_temp.ok((select count(*) from costs)+(select count(*) from invoices)+(select count(*) from budget_lines)+(select count(*) from approvals)+(select count(*) from jobs)=0,'crew sees no money');
insert into daily_logs (job_id,notes) values (:'j1','crew log');
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000001',false);
select pg_temp.fails('select hash from agent_keys','owner cannot read key hashes');
select pg_temp.fails('update approvals set status=''approved''','approvals change only through decide()');
reset role;
set role anon;
select pg_temp.fails('select * from public.jobs','anonymous cannot read tables');
select pg_temp.ok(public.portal(:'pt')->>'job'='Whitlock Kitchen','portal link opens');
select pg_temp.ok(public.portal(gen_random_uuid()) is null,'wrong portal link gets nothing');
select pg_temp.ok(public.portal(:'pt')::text not like '%1450%','portal hides our cost');
select public.post_note(:'st','Ray','Fitting arrived');
reset role;

-- agent limits
create temp table k as select :'key'::text as v;
select pg_temp.fails('select public.agent_call(''agc_bad'',''briefing'',''{}'')','bad key refused');
select pg_temp.ok(jsonb_array_length(public.agent_call(:'key','briefing','{}')->'jobs')=3,'briefing works');
select pg_temp.ok(public.agent_call(:'key','briefing','{}')::text not like '%portal_token%','agent never sees portal links');
select pg_temp.fails(format('select public.agent_call(%L,''create_record'',''{"table":"approvals","data":{}}'')',:'key'),'agent cannot write approvals');
select pg_temp.fails(format('select public.agent_call(%L,''update_record'',%L)',:'key',jsonb_build_object('table','bids','id',(select id from bids where amount=14800),'data','{"status":"awarded"}'::jsonb)),'agent cannot award a bid');
select pg_temp.fails(format('select public.agent_call(%L,''update_record'',%L)',:'key',jsonb_build_object('table','contacts','id',(select id from contacts where name like 'Copper%'),'data','{"phone":"+1999"}'::jsonb)),'agent cannot change a phone number');
select pg_temp.fails(format('select public.agent_call(%L,''create_record'',%L)',:'key',jsonb_build_object('table','budget_lines','data',jsonb_build_object('job_id',:'j1','name','x'))),'agent cannot edit a signed budget');
select pg_temp.ok(public.agent_call(:'key','create_record',jsonb_build_object('table','costs','data',jsonb_build_object('job_id',:'j1','title','Fittings','amount',84.5,'status','paid')))->>'status'='pending','agent bill stays pending even if it says paid');
select pg_temp.ok(public.agent_call(:'key','create_record','{"table":"jobs","use_template":true,"data":{"name":"Agent job","kind":"remodel"}}')->>'name'='Agent job','agent can create a job with a schedule');
select pg_temp.ok((select count(*) from tasks t join jobs j on j.id=t.job_id where j.name='Agent job')=16,'template built 16 tasks');
update jobs set agents_paused=true where id=:'j3';
select pg_temp.fails(format('select public.agent_call(%L,''create_record'',%L)',:'key',jsonb_build_object('table','items','data',jsonb_build_object('job_id',:'j3','title','x'))),'paused job refuses agents');
update jobs set agents_paused=false where id=:'j3';

-- approvals do the work
select id as a from approvals where dedupe like 'slip:%' \gset
select end_date as before from tasks where job_id=:'j1' and name='Punch list and clean' \gset
select public.decide(:'a',true);
select pg_temp.ok((select end_date from tasks where job_id=:'j1' and name='Punch list and clean')>:'before','finish date moved');
select pg_temp.ok((select bool_and(t.start_date>d.end_date) from tasks t join tasks d on d.id=any(t.depends_on) and d.status<>'done' where t.job_id=:'j1' and t.status='todo'),'no task starts before the one it waits on');
select pg_temp.ok((select count(*) from messages where direction='out' and status='queued')>0,'affected subs got texts queued');
select pg_temp.fails(format('select public.decide(%L,true)',:'a'),'cannot approve twice');
select id as a from approvals where kind='award_bid' \gset
select public.decide(:'a',true);
select pg_temp.ok((select count(*) from commitments where amount=14800)=1 and (select status from bids where amount is null)='declined','award makes one commitment and closes the other bid');
select id as a from approvals where kind='change_order' \gset
update change_orders set price=9999;
select pg_temp.fails(format('select public.decide(%L,true)',:'a'),'changed price blocks approval');
update change_orders set price=1885;
select public.decide(:'a',true);
select contract as c0 from job_financials where job_id=:'j1' \gset
select id as co from change_orders limit 1 \gset
set role anon; select public.portal_decide(:'pt',:'co',true,'Dana Whitlock'); reset role;
select pg_temp.ok((select contract from job_financials where job_id=:'j1')=:c0+1885,'signed change order raises the contract');
select pg_temp.fails('update public.change_orders set price=1','approved change order is locked');
select pg_temp.ok((select retainage from invoices where title='Mobilization')=2400,'10% retainage held');
update automations set mode='auto' where key='bid_chase';
insert into bids (job_id,contact_id,scope,due) select :'j3',id,'Framing',current_date from contacts where name like 'True%';
select public.run_now(:'org');
select pg_temp.ok((select status from approvals where dedupe like 'bid:%' order by created_at desc limit 1)='auto','auto mode sends a bid chase by itself');
select pg_temp.fails(format('update tasks set depends_on=array[id] where job_id=%L and name=''Paint''; select private.cascade(%L)',:'j1',:'j1'),'schedule loop refused');
