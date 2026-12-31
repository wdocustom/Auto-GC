# Auto-GC

The office side of a general contractor's business: estimates, budgets, schedules, bids, change orders, billing, daily logs, a client portal and a jobsite QR page. Automations and AI agents do the legwork. A person approves anything that commits money.

## How it fits together

| Part | Where | Job |
|---|---|---|
| Database | `supabase/migrations` | Tables, company isolation, all business rules, hourly automations |
| Agent endpoint | `supabase/functions/mcp` | MCP server for Grok Bot, Claude or any MCP client |
| Messaging | `supabase/functions/messaging` | Sends approved texts (Twilio) and email (Resend), receives replies |
| App | `app` | React single-page app, hosted as static files |

There is no separate backend server and no AI bill of its own. Whichever agent you connect does the reading and writing.

## Rules the database enforces

- Agents can draft and ask. They can't award a bid, approve a bill, send an invoice, send a change order or change a contact's phone or email.
- Each request shows facts read from the real record. If the record changes before you approve, the approval is refused.
- Automations set to Auto can send messages, post client updates and move schedules. Money always waits.
- Field crew see schedules, logs and photos, never prices.
- Companies can't see each other's data.

## Set up

1. Create a Supabase project, then `supabase link` and `supabase db push`.
2. `supabase functions deploy mcp messaging`
3. In `app`, copy `.env.example` to `.env`, add the project URL and publishable key, then `npm install && npm run build`. Host `app/dist` anywhere static.
4. In Supabase Auth settings, set the Site URL to the app's address.
5. Optional sending: `supabase secrets set TWILIO_ACCOUNT_SID= TWILIO_AUTH_TOKEN= RESEND_API_KEY= EMAIL_FROM= APP_URL=`. Point the Twilio number's incoming webhook at `/functions/v1/messaging/inbound`, add the number in Settings, and run the outbox schedule noted in the third migration.
6. In Settings, choose Connect to make an agent key. Give the agent the MCP address and send the key as `Authorization: Bearer <key>`.

## Test

Load `supabase/tests/shim.sql`, the first two migrations and `supabase/tests/seed.sql` into an empty Postgres 16+ database, then run `supabase/tests/test.sql` and `supabase/tests/functions.test.mjs`. `npm run demo` builds a one-file demo with sample data.

## Not built yet

Card and bank payments, live QuickBooks sync (there is a CSV export), legally binding e-signature, AIA billing forms, photo analysis, voice calls, time clock, holidays in the schedule. Releasing retainage is a manual step.

The original March 2026 code is on `archive/original-march-2026`.
