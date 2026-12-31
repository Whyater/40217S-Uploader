# Results relay

This Cloudflare Worker sits between the uploaders and GitHub. It files robot
results and route plans as issues, serves the Route Map data, shares chosen
routes with alliance partners, and passes release files to the uploaders. It
can also host the web uploader itself and keep everything behind one password.

The GitHub token stays in the Worker's secret store, so nobody using an
uploader needs a GitHub account.

## The lockdown switch

The secret `UPLOADER_PASSWORD` turns the lockdown on. Set it with
`npx wrangler secret put UPLOADER_PASSWORD`. Delete it with
`npx wrangler secret delete UPLOADER_PASSWORD` to go back.

- Unset (or empty) keeps the old behavior. Every route that existed before works
  as it did, with one change: `/asset` needs no code and makes only anonymous
  downloads from GitHub's public release addresses (it no longer falls back to
  the relay's token when GitHub rate-limits), `/results` files for anyone,
  `/map`, `/plans` and `/partners` take `X-Team-Code` equal to `TEAM_CODE`, and
  browsers may call them from `https://whyater.github.io`. The routes added
  with the lockdown (`/login`, `/logout`, `/session`, `/builds`, `/manifest`,
  `/download`, `/install.ps1`, `/practice`) and every web app path answer
  `503 {"ok":false,"error":"not set up"}`. Deploying this code with the secret
  unset changes nothing for today's users.
- Set means lockdown. One password, `UPLOADER_PASSWORD`, opens the whole
  uploader, and it is checked in one place only: `POST /login`. `TEAM_CODE` and
  the `X-Team-Code` header are not accepted anywhere.

`UPLOADER_PASSWORD` must be printable ASCII only, with no space at either end,
at least 12 characters that are not spaces, and at least 8 different
characters; a random passphrase of several words is best. Keep it to 128
characters or fewer, since `POST /login` refuses longer codes (as the Windows
installer does). Lockdown also needs `INGEST_TOKEN` and the `RATE_DO`
Durable Object binding that counts the rate limits (see "Rate limits"). If the
password breaks a rule or either of those is missing, every route except CI's two
ingest routes answers `500 {"ok":false,"error":"not configured"}`, so a
half-finished setup never opens anything or falls back to a weaker key.

### Making the lockdown mandatory (go-live)

Deleting `UPLOADER_PASSWORD`, or losing it, would on its own quietly reopen the
old open mode. To stop that, go-live adds one plain variable to
`wrangler.toml` right after the password is set and the relay is deployed with
it:

```toml
[vars]
LOCKDOWN = "required"
```

With `LOCKDOWN = "required"`, a missing or weak `UPLOADER_PASSWORD` makes
every route except CI's ingest routes answer
`500 {"ok":false,"error":"not configured"}`; the old open mode never comes
back. It has been in `wrangler.toml` since go-live on 2026-12-07, after the
password was set; adding it before the password exists would shut the relay for
everyone. Only the exact value `required` counts.

In lockdown, "team auth" means a valid session token, sent either as the
cookie `scourge_session` (the web app) or in the header
`X-Scourge-Session: <token>` (the desktop apps and the installer).

## Sign-in and the session token

`POST /login` with `{"code": "<password>"}` answers
`200 {"ok":true,"session":"<token>","expires":<unix seconds>}` and also sets
the same token as the cookie `scourge_session`, with
`Max-Age=2592000; Path=/; HttpOnly; Secure; SameSite=Strict`. The desktop apps
keep only the token, never the password, and send it as `X-Scourge-Session`.
A `401` on any route means the token expired or the password changed: sign in
again.

The token is `v1.<expiry>.<signature>`, valid for 30 days. The signature is an
HMAC-SHA256 of
`v1.<expiry>`, keyed by the SHA-256 of
`scourge-session-v1:<INGEST_TOKEN>:<UPLOADER_PASSWORD>`. Because the key
includes the long random ingest token, a stolen token can't be used to test
password guesses offline. Expired, altered or malformed tokens are refused.

Tokens can't be revoked one by one. To sign everyone out (a lost laptop, a
teammate who left), change `UPLOADER_PASSWORD` (or `INGEST_TOKEN`): every token
stops working at once, and everyone signs in again with the new password.

A request signed in by the cookie that changes something (`POST`, `PUT`,
`DELETE`) must also carry an `X-Scourge-Client` header with any value, or it
gets a `403`. Other sites can make a browser send the cookie, but not a custom
header. A request using the `X-Scourge-Session` header needs no such check.

Every `POST /login` attempt, right or wrong, is counted before the body is
read or the password compared: per address (`LIMITER_LOGIN`, 10 per minute,
key `login:<address>`) and per IPv6 /48 (`LIMITER_LOGIN`, 10 per minute, key
`login48:<prefix>`; IPv4 addresses skip this one). Only an attempt both of
those allow is then counted for every sign-in everywhere (`LIMITER_LOGIN_ALL`,
60 per minute, key `login:all`), so spreading guesses over many addresses
doesn't help much, and one address (or one /48) adds at most 10 a minute to
the global count and can't lock the team out alone. If any count runs out,
the answer is a `429`. If the counter can't be reached, the answer is
`503 {"ok":false,"error":"try again"}` and the password is never read. Over
the limit the answer is `429 {"ok":false,"error":"too many tries"}`, even for
the right password, so a guesser learns nothing more until the minute is up.
Nothing else checks the password, and a session token can't be guessed, so
ordinary requests with a token are never rate limited. Before lockdown the old
routes keep their old limits and this one is never used.

The global count can still be used up by several attackers on different
networks (six IPv4 addresses or /48s at full speed are enough). Then every
new sign-in, the team's included, gets a `429` for the rest of that minute.
Anyone already signed in keeps working, since a session token is never rate
limited.

### Rate limits

Every limit is counted by a Durable Object, the class `RateLimiter` in
`src/index.js`, bound as `RATE_DO`. Each limiter name and key gets its own
object (`idFromName("LIMITER_LOGIN|login:<address>")`), which holds one fixed
60-second window in its storage, starting at the key's first call. Every call
counts, refused ones too, and the 11th call in a 10-per-minute window is
refused. A Durable Object is a single instance with strongly consistent
storage, so the count is exact. Because the window is fixed, a burst just
before it ends and another just after can pass up to about twice the limit in
a short stretch (about 20 sign-ins from one address in a few seconds), but
never more than the limit within any one window.

| Limiter | Limit | Keys |
| --- | --- | --- |
| `LIMITER` | 10 per minute | the address, `partners:<address>` |
| `LIMITER_READ` | 30 per minute | the address, `partner:<address>` |
| `LIMITER_LOGIN` | 10 per minute | `login:<address>`, `login48:<prefix>` |
| `LIMITER_LOGIN_ALL` | 60 per minute | `login:all` |

The names are the old `[[ratelimits]]` bindings', and those bindings are
still in `wrangler.toml`, but they are used only when `RATE_DO` is missing (an
older deploy, before lockdown). They were measured not enforcing anything: from
one address, 36 wrong `POST /login` and 190 wrong `/partner/map` attempts in
about a minute all got `401`, never a `429`. Cloudflare documents them as
counted on each machine and synced in the background, separately in each
location, and "permissive, eventually consistent, and intentionally designed
to not be used as an accurate accounting system". That is fine for a rough
cap on sends but not for a 10-per-minute sign-in limit.

If a Durable Object call fails, the request is refused with
`503 {"ok":false,"error":"try again"}` on every limited route; nothing gets
through uncounted.

Cost: every limited request is one Durable Object request and one storage row
read and written, refused ones included (a sign-in is up to three: address,
/48 and the global count). The Workers Free plan allows 100,000 Durable Object
requests and 100,000 rows written per day, shared by every limited route, so
a flood of about 33,000 sign-in attempts, or 100,000 calls to `/results`,
`/plans`, `/map` or the partner routes, in a day would use the day's
allowance. After that every limited route answers `503` until it resets,
including `/results`, so robot data can't be sent until then. Each object
keeps one small row; the objects for addresses that never come back stay in
storage (a few bytes each, far under the free 5 GB).

## Routes

### Sign-in (lockdown only)

- `GET /login`: the sign-in page. It shows "40217S Scourge" and one password
  field, and nothing about builds, routes or plans. After signing in it goes to
  the `next` path (only a path on this site, never `//` or another host).
- `POST /login`: `200 {ok, session, expires}` with the cookie,
  `401 {"ok":false,"error":"wrong password"}`, `429` over the limit, or `503`
  when the rate limit counter can't be reached.
- `POST /logout`: `204`, clears the cookie.
- `GET /session`: `200 {"ok":true,"expires":<unix seconds>}` with team auth,
  otherwise `401`.

### The web uploader (lockdown only)

The Worker serves `web/` as static files and runs before every request.

- Public, no password: `/partner.html`, `/partner.js`, `/partnerdata.js`,
  `/mapdata.js`, `/map.html`, `/styles.css`, `/manifest.webmanifest` and
  `/icons/*`. `/partner` redirects to `/partner.html`.
- Everything else needs team auth. Without it, a page view (the browser asks
  for HTML, or the path ends in `.html` or `/`) gets the sign-in page in place,
  and any other file a `401`. `/` serves `index.html`.
- `web/test/`, `web/package.json`, hidden files and odd paths (dot segments,
  encoded slashes or backslashes, and anything still holding a `%` after one
  decode, like `%252e`) are a `404` even when signed in. The path is decoded
  once, checked, and that decoded path is what the Worker asks `web/` for.
- Signed-in pages are sent with `Cache-Control: no-store`, other files with
  `private, no-cache`, so no shared cache keeps them.

### The practice page (lockdown only, team auth)

- `GET /practice`: the page the web app's Practice tab shows. It is private, so
  it is not in `web/` or anywhere in this repository: it lives in the `MAP`
  namespace, and only this route reads it. Without a session every request is a
  `401` and the store is not read. Partner passwords open nothing here. `404`
  when no page is published, `304` when the browser already has this one. `HEAD`
  answers with its date only.
- The answer is `no-store` and carries a content security policy that lets the
  page run but load from and send to no address, and lets only this site frame
  it. The web app's service worker keeps a copy for offline use and deletes it
  at sign-out or when the session has ended.
- `POST /practice` with an Ed25519 signature changes the page: `publish`,
  `back` (to the page before), `off`, and `status`. The Worker holds the public
  key only; the private one is a file on the team's own computer. No session,
  password or token can change the page. A request that is unsigned, or signed
  more than five minutes ago, is a `401` before its body is read.

`node relay/practice.mjs publish <page.html>` does it all: it checks the file
(one page, its size, no outside address), signs and sends it, waits until the
site shows it, and then checks that a visitor without a session still gets a
`401`. If one doesn't, it turns the page off. `back`, `off` and `status` are the
other commands. Nothing has to be deployed. The file must stay outside this
repository: the command refuses one inside it, `.gitignore` skips
`practice*.html`, and a test fails if a page like it is ever added.

### Builds and app downloads (lockdown only, team auth)

All of these read GitHub through `api.github.com` with `GITHUB_TOKEN`, so they
keep working once the Uploader repository is private.

- `GET /builds`: `{ok, latest, releases, full_builds}`. `releases` holds the
  robot build releases only (tags like `build-620-48db8c6`), newest first, up to
  1000, drafts skipped, each as `{tag, name, published_at}` with no release
  notes. `latest` is the tag GitHub marks Latest when it is a robot build, or
  null. `full_builds` is `full-builds.json` from main, or null.
- `GET /asset?tag=<tag|latest>&name=<file>`: one release file. `tag=latest`
  means the Latest release, and the answer names the tag it used in
  `X-Build-Tag`. `name` must be one of the release files (`release.json`, the
  hot, cold and project files for each mode, and the tester's three). A bad tag
  or name is a `400`, a missing file a `404`, a GitHub failure or a file over
  8 MB a `502`.
- `GET /manifest?app=windows|mac`: `{ok, version, sha256, download}` from
  `uploader.json` or `mac-uploader.json` on main. `download` is
  `/download?app=windows` or `/download?app=mac`.
- `GET /download?app=windows`: `ScourgeUploader.ps1` from main, byte for byte,
  so its SHA-256 matches `uploader.json` (up to 2 MB).
- `GET /download?app=mac`: `ScourgeUploader-mac.zip` from the release
  `mac-uploader-<version>`, where the version comes from `mac-uploader.json`
  (up to 20 MB).

Release files are fetched as `GET /repos/{owner}/{repo}/releases/assets/{id}`
with `Accept: application/octet-stream`. GitHub answers with a redirect to a
signed download address, which the relay follows by hand without the
`Authorization` header, so the token only ever goes to `api.github.com`.

Supernova's builds are in the team's private builds repository, which holds
compiled programs only, because anyone can download a release of a public one.
`BUILDS_REPOSITORY` in `wrangler.toml` names it. Every tag that begins with
`supernova-` is looked up there and nowhere else, its releases and its
`full-builds.json` (if it has one) join the `/builds` answer, and `latest` never
comes from it. If it doesn't answer, the other robots' list is
unchanged and the answer has `unreachable: ["Supernova"]`, so the apps don't call
that "nothing published yet". With
the name empty, Supernova's builds are in the Uploader repository like everyone's.

Short answers (the build list, Latest, manifests, `full-builds.json`) are kept
for about 60 seconds. Release files are kept for a day under their tag, in a
cache space of their own that the open (pre-lockdown) `/asset` never reads. Note
that Cloudflare's cache does nothing on a `workers.dev` address, so there the
60 second copies are kept in the Worker's memory instead, per instance. The
cached copies are only read after the password check.

### Installer (lockdown only, public)

- `GET /install.ps1`: `install.ps1` from main as plain text, for
  `irm https://scourge-results.scourge.workers.dev/install.ps1 | iex`. It holds
  no secret; it asks for the password itself. Limited to about 30 reads per
  minute per address.

### Results and plans

- `POST /results`, with an `X-Scourge-Client` header: files the results as one or
  more issues in `Whyater/40217S-Robot-Data`.
  - Unset: anyone can send. With `X-Team-Code` equal to `TEAM_CODE` the relay
    adds the `team` label and answers `on_map: true`; otherwise the issue is
    filed unlabelled with `on_map: false`.
  - Lockdown: a session token is required (`401` without it, including with
    `X-Team-Code`). Every send is labelled.
  - Senders can't set labels themselves either way.
  - A run from the practice page has the title `Practice run <date> (simulated)`
    and the word SIMULATED in its first line; each needs the other. It is filed
    with the label `simulated`, never `team`, and answers `on_map: false`, so
    nothing that reads the robot's results takes it for one. Lockdown only.
- `POST /plans`, with team auth and `X-Scourge-Client`: files a route someone drew
  on the map as one issue titled `Proposed auto plan: <name>`, labelled
  `proposed-auto-plan` when the label exists. Answers `201 {ok, issue}`. A plan
  never changes a route, the map data, or robot code. It takes at most 200 KB
  and is rebuilt from the fields it knows, rounded to 2 places. A wrong code is
  a `401`, a missing client header a `403`, a bad shape a `400`, too large a
  `413`, and a GitHub failure a `502`. The name and note only appear in the title
  and inside a JSON code fence, so an `@` in them notifies nobody.

### Route Map data

- `GET /map?build=<tag>`, with team auth: `{ok, sim, recorded, recorded_updated,
  sim_is_latest}` for that build. Without `build`, the newest published build.
  `sim` and `recorded` are null when nothing is stored.
- `PUT /map/recorded` and `PUT /map/sim/<tag>`, with
  `Authorization: Bearer <INGEST_TOKEN>`: store the recorded data and a build's
  prediction (JSON objects, at most 10 MB). Unchanged by the lockdown.

A missing password secret makes these routes answer `500`; they never open up.
Before lockdown, map reads are limited to about 30 per minute per address.

### Alliance partners

- `GET /partners`, with team auth: `{ok, teams, route_choices}`. Each team is
  `{name, code, build, added, routes}`; `code` is that team's password.
  `route_choices` lists `{id, name}` for every route in the newest prediction
  (name cut to 60 characters), or is empty if none is stored.
- `POST /partners`, with team auth and a JSON body `{name, code, build, routes?}`:
  adds the team, or updates it when the name is already on the list (case does
  not matter). `build` is a release tag that has a stored prediction, or
  `latest`. `routes` is the list of route ids that team may see (up to 30, each
  1 to 40 of `A-Z a-z 0-9 _ . -`). Ids the newest build doesn't have are allowed,
  since a later build may have them. Left out on an add, the team gets
  `["awp-L","awp-R"]`; left out on an update, the team keeps its list. Answers
  `201` when added, `200` when updated, with the whole list.
- `DELETE /partners?name=<name>`, with team auth: removes the team. Its
  password stops working within a minute. `404` if no team has that name.
- `GET /partner/map`, with `X-Partner-Code`: `{ok, team, tag, build, generated,
  routes}` for the team whose password matches.

The list is one key in the `MAP` namespace, `partners`:
`{"version":1,"teams":[...]}`. It holds up to 20 teams. Teams saved before route
lists existed have no `routes` and are treated as `["awp-L","awp-R"]`, which is
what partners saw before. A stored `routes` that isn't a list gives that team
no routes.

`/partner/map` sends every route in the team's build whose id is on that team's
list, each rebuilt from the fields the map draws: `{id, name, side, total_ms,
samples, events}` (time, x, y, heading, and the step events). Partners see the
route's own name as the simulator writes it (cut to 60 characters). Only routes
on the Override field are sent: no `field`, `"override"`, or `"skills"` (the
Skills routes run on the Override field). A Pinnacle route, or any other field,
is never sent even when its id is on the list. The slot, field,
label, plans, the recorded data, the assumptions and the `commit` field are left
out on the relay, so they never reach the partner's browser. If the stored
prediction is missing or not the expected shape, the answer has no routes. A
partner can't pick a build: they get the one set for their team.

Every stored partner password is checked, with no early exit and on SHA-256
hashes so each check takes the same time. A wrong or missing password gets
`401 {"ok":false,"error":"wrong password"}` either way. A new or changed
password must be 8 to 64 plain characters. Before lockdown, shorter ones saved
before that rule keep working and can be resent unchanged. In lockdown they
stop opening `/partner/map`, `GET /partners` marks those teams
`needs_new_password: true`, and the owner must give each of them a new
password of at least 8 characters (resending the short one is refused).
Passwords are stored in lower case and compared trimmed and in lower case.
A partner password can't equal `UPLOADER_PASSWORD`, `TEAM_CODE` or
`INGEST_TOKEN`: those are compared on hashes with no early exit, and a match
gets the same `choose a different password` answer whichever one matched. It
also can't be the team's own name, or the name with up to 4 characters added
(both compared in lower case with everything but letters and digits removed,
so "Iron Lions" refuses `ironlions`, `Iron-Lions!` and `ironlions2026`), with
the same answer. Two teams can't share one. Partner passwords are not
accepted by any other route, and neither the team password nor the session
cookie is accepted by `/partner/map`.

Before lockdown, reading the list and `/partner/map` share the read limit (about
30 per minute from one address), and adding and removing share the send limit
(about 10 per minute). In lockdown, `/partner/map` counts every attempt before
the compare (about 30 per minute per address, key `partner:<address>`, right or
wrong). Reading the list needs only a session token. Adding and removing keep
the send limit (about 10 per minute, key `partners:<address>`), checked before
anything is compared, so a stolen token can't test passwords at server speed.

In every lockdown limit, and in the `/results`, `/plans` and `/map` limits in
both modes, `<address>` is the IPv4 address, or for IPv6 its /64 (the first
four groups), since one IPv6 user usually holds a whole /64.
KV can take up to a minute to show a change everywhere, so a removed partner
may get in for up to a minute after.

### CORS

Browsers may call the relay from its own address and, for the move away from
GitHub Pages, from `https://whyater.github.io`. The hosted web app is on the
relay's own address, so its calls need no CORS at all.

## Deploying

The workflow `.github/workflows/deploy-relay.yml` deploys on every push to
`main` that touches `relay/` or `web/`, and by hand. It runs the relay tests and
the web tests first and stops if either fails. It writes `web/.assetsignore` so
`web/test/` and `web/package.json` are never uploaded. Without the
`CLOUDFLARE_API_TOKEN` secret it runs the tests and skips the deploy.

The first deploy with the `RATE_DO` binding also runs the `v1` migration in
`wrangler.toml`, which creates the SQLite-backed `RateLimiter` class. Nothing
else is needed. Never change or remove a migration that has been deployed;
a later change to the class's storage gets a new tag.

To deploy by hand instead: `npx wrangler deploy` from `relay/`. Per-build data
can also be written with
`npx wrangler kv key put "sim/<tag>" --binding MAP --remote --path <file>`.

## One-time setup

1. Create a free Cloudflare account and install Wrangler.
2. Run `npx wrangler login`.
3. Create a fine-grained GitHub token for the relay with access to these three
   repositories and no others: `Whyater/40217S-Robot-Data`,
   `Whyater/40217S-Uploader` and the one named in `BUILDS_REPOSITORY`. Its
   permissions are Issues read and write (results are filed as issues) and
   Contents read (build lists, release files, app downloads; Metadata read comes
   with it). A token has the same permissions on every repository it can open,
   so it must never get one with source code in it.
4. Add it to the Worker: `npx wrangler secret put GITHUB_TOKEN`.
5. Run `npx wrangler kv namespace create MAP` and put the printed id in
   `wrangler.toml`. The id is not a secret.
6. Add the other secrets: `npx wrangler secret put TEAM_CODE` and
   `npx wrangler secret put INGEST_TOKEN`.
7. Create the labels: `gh label create team -R Whyater/40217S-Robot-Data` and
   `gh label create proposed-auto-plan -R Whyater/40217S-Robot-Data`.
8. For deploys from GitHub Actions, create a Cloudflare API token from the
   "Edit Cloudflare Workers" template and add two repository secrets on
   `Whyater/40217S-Uploader`: `CLOUDFLARE_API_TOKEN` and
   `CLOUDFLARE_ACCOUNT_ID` (shown on the Workers overview page).
9. Deploy: push to `main`, or run `npx wrangler deploy`.
10. When the apps are ready for it, turn the lockdown on:
    `npx wrangler secret put UPLOADER_PASSWORD` (see the rules above; ideally
    a random passphrase). Then give any partner team marked
    `needs_new_password` a new password of at least 8 characters.
11. Right after that, make it mandatory: add `[vars] LOCKDOWN = "required"` to
    `wrangler.toml` and deploy (see "Making the lockdown mandatory").

## Known limits

Before the lockdown, anyone who can read the public uploader can post issues to
the data repository. The relay does not let them read anything from it, and
without the team code their issues don't get the label, so they never reach the
map. A rate limit keeps that to about 10 sends per minute from one address.

A plan has to fit in one 60000-character issue. A drawing near the 3000-point
limit may not, and gets a 413 asking for fewer points.

Each limited request waits for one Durable Object call, which can add tens of
milliseconds, more when the object lives far from the visitor (it stays near
where it was first used).
