# hub-jira

PerfSentinelHub's optional Jira link: "Take", "Assign" and "Resume" open a
ticket for a recap action, the Hub reads the ticket's status category every
`Hub:Jira:PollInterval`, and comments the engine's verdict on a done one. The
scenario runs it twice, against a fake Jira Cloud and a fake Jira Data Center.

## Why it exists

The Hub's unit tests drive the Jira client against a stub handler and the sync
against a fake `IJiraClient`, and neither sees a real daemon's findings, the
real sync timer or the HTTP the Hub really sends. This scenario is the seam: a
real daemon pushes the findings, a real Hub process talks HTTP to a Jira that
answers like Cloud or like Data Center, including the answers that are easy to
get wrong (a batch search refused for one deleted key, an old key that answers
under its new one, a token that expires).

## What it asserts

A local Hub knows one source, `hjr-lab`: the local daemon, which pushes its
findings and which the Hub also polls, so the source is reachable and its
sealed days count. The daemon receives 6 N+1 traces on each of five routes of
`hjr-shop`, then 6 traces of one repeated SELECT on `/api/invoices`, a
`redundant_sql` with that N+1's service, endpoint and template hash: its twin,
there before any ticket. After the tickets, 6 traces of one repeated SELECT on
`/api/orders`, the twin of the `/api/orders` N+1, first seen after its link.
`Hub:Jira` points at `fake_jira.py` on loopback, `DefaultProject` `OPS`,
`PollInterval` one minute (the minimum), `GraceDays` 1. The identity is
`X-Forwarded-User` (`Hub:AckRelay:TrustIdentityHeader`).

| id | assertion |
|----|-----------|
| J1 | `POST /api/actions/jira` `{"mode":"take"}` on the `/api/orders` N+1 is a 201, the action `in_progress` owned by the caller, `jira` linked to `OPS-n` with its `{BaseUrl}/browse/OPS-n` page. Jira received one create: a `Task` in `OPS`, label `perf-sentinel`, the endpoint in its summary, the signature and "Taken from Perf Sentinel Hub by" the caller in a description in ADF (Cloud) or wiki markup (Data Center). A second take is a 409 `action_linked` and creates nothing. From Hub 0.26.0 on, the ticket reads the carbon of the seven UTC days up to today: a previous instance's page prices the N+1 on day today-6 (2 to 5 g) and today-7 (4 to 9 g), today's daemon sends no coefficient, and the text reads `at least 2 g to 5 g CO2e, estimate, from the I/O proxy, uncertainty ×/÷10, 1 source without a coefficient on 1 day` |
| J2 | a ticket opened with `{"mode":"assign"}` for an `assignee_id` from `GET /api/jira/assignable` (sent as `accountId` on Cloud, `name` on Data Center), its action `todo`. Put in progress in Jira, the next pass reads `category: indeterminate`, moves the action to `in_progress` with an event by `jira:<key>`, and shows the assignee |
| J3 | the `/api/orders` ticket goes done in Jira with a `statuscategorychangedate` three days ago. The forged ledger seals the day after it clean, inside the one-day grace, and the next day with 4 detections. The action is `done` at Jira's date, its verdict `contradicted` (without the grace the clean day would make it `came_back`), and the ticket holds one comment, "Still detected on ... after it was marked done", recorded once. The next pass posts no second one |
| J4 | the `/api/orders` twin, first seen after the ticket and with no action, is attached by the sync as a member of the `/api/orders` action (`reason` twin, by `jira-sync`), the recap shows that action and its ticket on it with `member: true`, and no ticket is created for it. The `/api/invoices` twin, there before its N+1 was linked, is attached to nothing, and a take on it is a 409 `jira_twin_linked` naming the `/api/invoices` ticket, with no ticket created |
| J5 | a ticket moved to project `SHOP` in Jira: the batch search answers it under its new key, the Hub reads the old key alone (200, the new key), and the link follows `SHOP-n`, still `linked`, with the new page |
| J6 | a ticket deleted in Jira: the batch search answers 400, the key read alone 404, the link turns `broken` and the action keeps the status it had. It is manual again: a `PATCH /api/actions` take is a 200 on it and a 409 `action_linked` on a linked one |
| J7 | the token expires (the fake answers 401 to everything): over two passes no action changes status though a ticket went done in Jira, `/api/status` reads `jira.last_error: jira_unauthorized` with the last success kept, a take is a 502 `jira_unauthorized` that creates neither a ticket nor an action, and the log holds one warning `2701`. A valid token again: the next pass clears `last_error`, logs `2702` once, and the done ticket's action goes done. The token is in no log, no API answer and no journal line, and every call carried the flavor's scheme (`Basic` on Cloud, `Bearer` on Data Center) |
| J8 | `{"mode":"resume"}` on the contradicted `/api/orders` action is a 201: a new `OPS` ticket whose text says "This ticket resumes" the old key, one `Relates` link from the new ticket to the old, the action back to `todo` and linked to the new key |

Every flavor also checks the search paging: the fake answers two issues a page,
so the first pass reads four keys in two pages, by `nextPageToken` on Cloud and
`startAt`/`total` on Data Center.

**The fake.** `fake_jira.py --flavor cloud|datacenter`, standard library only.
It serves `rest/api/3` (Cloud, Basic `email:token`) or `rest/api/2` (Data
Center, Bearer) and nothing else: create, read, search
(`search/jql` with `nextPageToken`, or `search` with `startAt`/`total`),
comment, assignable people and `issueLink`. A wrong `Authorization` is a 401.
It answers as strictly as Jira where a lenient fake would hide a Hub mistake:
only the `fields` asked for (a Cloud `search/jql` without `fields` gives the
`id` and `key` alone), status names unlike their category keys (`To Do`, `In
Review`, `Closed`), dates at a `+0100` offset written without a colon, and
HTTP/1.1 keep-alive connections. J1 checks these answers on a real ticket.
It writes every call to an NDJSON journal (method, path, query, auth scheme,
status, body), never the token. `POST /__admin/category|move|delete|token`
changes a ticket or expires the token, `GET /__admin/state` dumps what it holds.

**What is forged.** The ledger page a previous daemon instance would have
pushed for the two days before today (one sealed clean, one sealed with the
planted N+1 detected), and the done date the fake gives the J3 ticket. Every
finding, ticket, read and comment is the daemon's, the Hub's and the fake's.

## Run

```bash
cd ~/RiderProjects/PerfSentinelHub && dotnet build PerfSentinelHub.sln -c Release
make verify-hub-jira

# Another Hub build, one flavor:
PERF_SENTINEL_HUB_DLL=/path/to/PerfSentinelHub.dll HJR_FLAVORS=datacenter make verify-hub-jira
```

The Hub runs as a local `dotnet` process from a Release build, the daemon from
the local perf-sentinel binary. python3 with `opentelemetry-proto`, curl. No
cluster, no Docker, no outbound call: Jira is the loopback fake. Ports 14990 to
14993 (`HJR_BASE_PORT`). About seven minutes a flavor, since the sync runs at
most once a minute and the legs need six passes. Within 15 minutes of UTC
midnight a flavor waits for the next day first. `KEEP_TMP=yes` keeps the logs
and the journal. Reports at `/tmp/scenario-hub-jira-report.md` and one per
flavor beside it.

The scenario SKIPs with exit 0 when the daemon binary, the Hub build, `dotnet`
or `opentelemetry-proto` is absent. A port already answering is a failure. A
Hub without the Jira link fails J1: `POST /api/actions/jira` is a 404.

## What it found (2026-11-29)

PASS on the Hub `feat/jira-link` branch (e71e9230) with the 0.50.1 daemon, 20
checks per flavor, both flavors. The Hub of `main` (4142efaf) fails J1: `POST
/api/actions/jira` is a 404. The first fake answered HTTP/1.0 and closed each
connection, which made .NET's pooled client fail one call in a few with a
connection reset, and a sync pass stopped on it as `jira_unreachable`. The fake
now keeps connections alive like Jira does. This came from the fake, not from the Hub.

After the final fix wave (Hub 917693db), J4 posts the `/api/orders` twin after
its ticket and adds a twin of `/api/invoices` seen before that ticket: PASS, 22
checks per flavor, both flavors. The second twin stays apart and its take is a
409 `jira_twin_linked` naming the `/api/invoices` ticket. The Hub of `main`
still fails J1 with the 404.
