-- Sample company used by tests and the demo. All names are invented.
insert into auth.users values ('00000000-0000-0000-0000-000000000001','owner@example.com',now()),('00000000-0000-0000-0000-000000000002','other@example.com',now()),('00000000-0000-0000-0000-000000000003','crew@example.com',now());
select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000001',false);
select public.create_org('Ridgeline Builders') as org \gset
insert into public.members values (:'org','00000000-0000-0000-0000-000000000003','field','crew@example.com');
insert into public.contacts (org_id,kind,name,person,trade,phone,email,coi_expires) values
(:'org','client','Dana Whitlock','Dana',null,'+15555550101','dana@example.com',null),
(:'org','client','Northside Dental Group','Marcus','', '+15555550102','marcus@example.com',null),
(:'org','client','Priya and Tom Alvarez','Priya',null,'+15555550103','priya@example.com',null),
(:'org','sub','Copperline Plumbing','Ray','Plumbing','+15555550111','ray@example.com',current_date+9),
(:'org','sub','Brightwire Electric','Lena','Electrical','+15555550112','lena@example.com',current_date+200),
(:'org','sub','True North Framing','Gus','Framing','+15555550113','gus@example.com',current_date+120),
(:'org','sub','Smoothwall Drywall','Ivy','Drywall','+15555550114','ivy@example.com',current_date+300),
(:'org','sub','Cedar and Main Cabinets','Owen','Carpentry','+15555550115','owen@example.com',current_date+90),
(:'org','sub','Volt and Sons','Teo','Electrical','+15555550116','teo@example.com',current_date+90);
insert into public.jobs (org_id,name,kind,status,address,scope,start_date,client_id,agent_rules)
 select :'org','Whitlock Kitchen','remodel','active','412 Alder St','Full kitchen remodel, open wall to dining room',private.add_workdays(current_date-33,0),id,'Dana prefers texts after 4pm.' from public.contacts where name='Dana Whitlock' returning id as j1 \gset
insert into public.jobs (org_id,name,kind,status,address,scope,start_date,client_id,retainage_pct)
 select :'org','Northside Dental Suite','commercial','active','88 Commerce Pkwy, Suite 4','2,400 sq ft dental tenant fit-out',private.add_workdays(current_date-20,0),id,10 from public.contacts where name like 'Northside%' returning id as j2 \gset
insert into public.jobs (org_id,name,kind,status,address,scope,start_date,client_id)
 select :'org','Alvarez Residence','custom_home','estimating','Lot 7, Heron Ridge','3,100 sq ft two-story custom home',private.add_workdays(current_date+45,0),id from public.contacts where name like 'Priya%' returning id as j3 \gset
select public.apply_template(:'j1'), public.apply_template(:'j2'), public.apply_template(:'j3');
update public.budget_lines l set unit_cost = v.c from (values ('Permits and approvals',1400),('Demolition',3200),('Framing changes',6800),('Plumbing rough-in',5400),('Electrical rough-in',5900),('HVAC rough-in',2100),('Insulation',1300),('Drywall',4600),('Cabinets and trim',21500),('Countertops',7200),('Tile and flooring',6400),('Paint',3800),('Fixtures and finish MEP',4900),('Punch list and clean',900)) v(n,c) where l.name=v.n and l.job_id=:'j1';
update public.budget_lines set unit_cost = 4000 + sort*1150 where job_id=:'j2';
update public.budget_lines set unit_cost = 6000 + (sort*7919 % 41)*1000 where job_id=:'j3';
update public.jobs set contract_amount=(select sum(price) from public.budget_lines where job_id=jobs.id), contract_signed_at=now()-interval '40 days' where id in (:'j1',:'j2');
update public.tasks t set contact_id=c.id from public.contacts c where c.kind='sub' and c.trade=t.trade and c.name<>'Volt and Sons' and t.job_id in (:'j1',:'j2');
update public.tasks set status='done', done_on=end_date where job_id=:'j1' and name in ('Permits and approvals','Demolition','Framing changes','HVAC rough-in');
update public.tasks set status='doing', pct=60 where job_id=:'j1' and name='Plumbing rough-in';
update public.tasks set status='doing', pct=80 where job_id=:'j1' and name='Electrical rough-in';
-- make plumbing three workdays late
update public.tasks set start_date=(select min(d)::date from (select g d from generate_series(current_date-12,current_date,interval '1 day') g where extract(isodow from g)<=5 order by g desc limit 9) z), days=5 where job_id=:'j1' and name in ('Plumbing rough-in');
update public.tasks set start_date=private.add_workdays(current_date-2,0), days=3 where job_id=:'j1' and name='Electrical rough-in';
update public.tasks set status='doing', pct=70 where job_id=:'j2' and name='Preconstruction and submittals';
update public.tasks set start_date=current_date-10, days=12 where job_id=:'j2' and name='Preconstruction and submittals';
select private.cascade(:'j1'), private.cascade(:'j2');
insert into public.bids (job_id,contact_id,line_id,scope,amount,due,status,created_at)
 select l.job_id,c.id,l.id,'Electrical rough-in',v.a,current_date-1,v.s,now()-interval '6 days' from public.budget_lines l, public.contacts c join (values ('Brightwire Electric',14800::numeric,'received'),('Volt and Sons',null,'requested')) v(n,a,s) on v.n=c.name where l.job_id=:'j3' and l.name='Electrical rough-in';
insert into public.commitments (job_id,contact_id,line_id,title,amount) select l.job_id,c.id,l.id,l.name,v.a from public.budget_lines l join (values ('Framing changes','True North Framing',7450),('Plumbing rough-in','Copperline Plumbing',5400),('Cabinets and trim','Cedar and Main Cabinets',20900)) v(n,s,a) on v.n=l.name join public.contacts c on c.name=v.s where l.job_id=:'j1';
insert into public.costs (job_id,contact_id,line_id,title,ref,amount,status,due) select l.job_id,c.id,l.id,'Framing, wall opening and header','2217',7450,'paid',current_date-5 from public.budget_lines l, public.contacts c where l.job_id=:'j1' and l.name='Framing changes' and c.name='True North Framing';
insert into public.costs (job_id,contact_id,line_id,title,ref,amount,status,due) select l.job_id,c.id,l.id,'Plumbing rough, first half','881',2700,'pending',current_date+10 from public.budget_lines l, public.contacts c where l.job_id=:'j1' and l.name='Plumbing rough-in' and c.name='Copperline Plumbing';
insert into public.invoices (job_id,title,amount,paid,due,status) values (:'j1','Deposit',22000,22000,current_date-30,'paid'),(:'j1','Rough-in draw',18000,0,current_date-4,'sent'),(:'j2','Mobilization',24000,0,current_date+12,'sent');
insert into public.change_orders (job_id,title,description,cost,price,days) values (:'j1','Relocate hidden vent stack','Vent stack found inside the opened wall. Reroute through the pantry chase.',1450,1885,2);
insert into public.daily_logs (job_id,log_date,crew,weather,notes,author) values (:'j1',current_date-1,4,'Clear','Electrical boxes set. Found a vent stack in the opened wall. Plumber waiting on a fitting.','Sam');
insert into public.items (job_id,kind,title,body,due) values (:'j1','selection','Choose backsplash tile','Pick from the three samples left on site.',current_date+5),(:'j1','todo','Order range hood',null,current_date+2),(:'j2','rfi','Confirm vacuum line routing with dental supplier',null,current_date+3),(:'j2','submittal','Sprinkler head layout',null,current_date+6);
insert into public.updates (job_id,title,body) values (:'j1','Framing is finished','The wall to the dining room is open and the new header is in.');
insert into public.messages (org_id,job_id,contact_id,direction,channel,body,address,status,created_at) select :'org',:'j1',id,'in','sms','Waiting on a 3in fitting, should wrap plumbing by Tuesday. Also that vent stack is gonna be extra',phone,'new',now()-interval '2 hours' from public.contacts where name like 'Copperline%';
select private.propose(:'org',:'j1','change_order','Send vent stack change order to Dana','Drafted from yesterday''s daily log and Ray''s text.',jsonb_build_object('change_order_id',(select id from public.change_orders limit 1)),'high','Office agent',null);
select private.propose(:'org',:'j1','bill','Approve Copperline bill 881','Matches half of their $5,400 commitment.',jsonb_build_object('cost_id',(select id from public.costs where ref='881')),'normal','Office agent',null);
select private.propose(:'org',:'j3','award_bid','Award electrical to Brightwire','Only price in so far. Volt and Sons has not replied.',jsonb_build_object('bid_id',(select id from public.bids where amount=14800)),'normal','Office agent',null);
select public.run_now(:'org');
