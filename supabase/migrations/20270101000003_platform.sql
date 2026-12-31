-- Supabase-only pieces: photo storage and the clock.
insert into storage.buckets (id, name, public, file_size_limit) values ('job-files','job-files',false,26214400) on conflict do nothing;
-- Paths look like <org id>/<job id>/<file>.
create policy "team files read" on storage.objects for select to authenticated using (bucket_id='job-files' and private.is_member(((storage.foldername(name))[1])::uuid));
create policy "team files add" on storage.objects for insert to authenticated with check (bucket_id='job-files' and private.is_member(((storage.foldername(name))[1])::uuid));
create policy "team files remove" on storage.objects for delete to authenticated using (bucket_id='job-files' and private.is_manager(((storage.foldername(name))[1])::uuid));

create extension if not exists pg_cron;
select cron.schedule('auto-gc-automations', '7 * * * *', 'select private.run_all()');
-- After deploying the messaging function, also run (with your project ref) to send approved messages every 5 minutes:
--   create extension if not exists pg_net;
--   select cron.schedule('auto-gc-outbox', '*/5 * * * *', $$select net.http_post('https://<ref>.supabase.co/functions/v1/messaging/send')$$);
