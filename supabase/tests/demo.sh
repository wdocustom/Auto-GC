#!/bin/sh
# Rebuild the sample-data file from a local database loaded with seed.sql.
T="contacts tasks budget_lines bids commitments change_orders costs invoices daily_logs items files messages updates approvals automations agent_log line_financials job_financials jobs members invites"
Q="select json_build_object('asOf',current_date,'role','owner','agent_keys','[]'::json,'org',(select to_json(o) from orgs o limit 1)"
for t in $T; do Q="$Q,'$t',(select coalesce(json_agg(x),'[]') from (select * from $t $(case $t in *financials|automations|members|invites|agent_log) ;; *) echo 'order by created_at desc';; esac)) x)"; done
psql "${PG:-postgres:///t?host=/tmp&port=5499&user=postgres}" -qAt -c "$Q)" > "$(dirname "$0")/../../app/src/demo.json"
