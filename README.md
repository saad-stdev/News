# NewsDesk BD

NewsDesk BD is a multi-publisher news aggregator focused on Bangladesh, with global coverage alongside. It ingests headlines from publishers' own RSS feeds, groups articles about the same event into one story, ranks what's trending, and shows how different outlets cover the same development. Every headline links to the original article.

Architecture, data model, pipeline, trending formula and source status: [ARCHITECTURE.md](ARCHITECTURE.md)

## Run

Double-click **`start.cmd`**. It opens http://localhost:4280 and starts polling feeds every minute.

```powershell
cd "F:\NEWS AGREEGATOR"
$env:Path = "F:\MF\.runtime\node;" + $env:Path     # portable Node.js (no system install needed)
npm start                                          # web app + scheduled ingestion
npm run ingest -- --force                          # one ingestion cycle now, all feeds
npm run probe                                      # re-verify every publisher feed (robots.txt-respecting)
npm test                                           # unit tests
```

### Turning on AI (recommended)

Set an Anthropic API key before starting:

```powershell
$env:ANTHROPIC_API_KEY = "sk-ant-..."
npm start
```

With the key set:
- Bangla headlines get English renderings, and every article gets a category, topics, entities, an event key and an importance score.
- Bangla and English coverage of the same event are grouped together. Without the key, articles only group within the same language.
- Stories covered by two or more publishers get a labelled summary that separates facts several outlets report, single-source details, attributed claims and allegations, opinion, and open questions.
- The default model is `claude-opus-5-5`. Choose another with `NEWS_AI_MODEL`, or set `NEWS_AI=off` to disable AI.
- Server-side refusal fallback (`fallbacks: "default"`) is on.
- Usage is logged in the `ai_usage` table.

Without a key, everything else works: ingestion, rule-based classification, same-language grouping, trending, search, accounts and notifications. The status line tells you AI is off.

### Sign in with Google

The sign-in page has a **Continue with Google** button once the server has a Google OAuth client. To set one up (free, about 5 minutes):

1. Open https://console.cloud.google.com and create a project (any name).
2. **APIs & Services → OAuth consent screen:** choose *External*, enter an app name and your email, and save. While the app is in *Testing*, add the Google accounts that may sign in under *Test users*. Publish the app later if anyone may sign in.
3. **APIs & Services → Credentials → Create credentials → OAuth client ID:** type *Web application*. Under *Authorised redirect URIs* add exactly `http://localhost:4280/api/auth/google/callback`.
4. Copy the client ID and secret into `data\google-oauth.json`:
   ```json
   { "client_id": "….apps.googleusercontent.com", "client_secret": "…" }
   ```
   You can also set the environment variables `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` instead. No restart is needed; reload the sign-in page.

Keep `data\google-oauth.json` private: it is a secret, and it is not included in database backups. NewsDesk asks Google only for the account's name and email, and stores them on this computer only. Signing in with Google links to an existing NewsDesk account that has the same email. If the site is served from another address, add that callback URL in step 3 and set `GOOGLE_REDIRECT_URI` to it.

### Reading inside the app

Clicking a headline opens it inside NewsDesk with a **Full article / Summary** switch. The app remembers your choice.

- **Full article** comes from the publisher's own feed when it includes the full text. Otherwise it's fetched from that one article page when you open it, as a browser's reader mode would. robots.txt is respected, and the text is cached for 72 h.
  - Works on 28 Dec 2026: Daily Star, Dhaka Tribune, TBS, Observer, Prothom Alo, Ittefaq, Bangla Tribune, BBC, BBC Bangla, Guardian, CNBC.
  - **Excerpt + summary only:**
    - Al Jazeera: its robots.txt disallows article pages.
    - Jago News, Risingbd: they refuse article requests (403).
- **Summary** is a Claude summary (summary, key points, attributed claims) when an API key is set. Without a key, you get the article's own key sentences, chosen automatically and labelled as not AI.
- **Before you make the site public,** set `NEWSDESK_FULLTEXT=feed` (or `off`), unless you have licences. Republishing publishers' full articles to the public needs their permission.

### Other settings

| Variable | Default | Purpose |
|---|---|---|
| `PORT` | 4280 | HTTP port. Avoid 4190, which browsers block. |
| `NEWSDESK_INGEST` | on | Set `off` to serve without polling |
| `NEWSDESK_ADMIN_TOKEN` | (none) | Require `x-admin-token` for `/api/admin/*`. Without it, only localhost can call them. |
| `NEWS_CLUSTER_THRESHOLD` | 0.38 | Story-grouping similarity threshold |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` | (none) | Google sign-in credentials (or `data\google-oauth.json`; see above) |
| `GOOGLE_REDIRECT_URI` | `http://localhost:4280/api/auth/google/callback` | Only if the site runs at another address |
| `NEWSDESK_FULLTEXT` | reader | `reader` = feed text, else an on-demand fetch of the page; `feed` = only publisher-syndicated full text; `off` = excerpts only |

Add a feed for a publisher:

```
POST /api/admin/feeds {"publisher":"new-age","url":"https://…","language":"en"}
```

## What's live (verified 28 Dec 2026)

- **19 of 36 publishers ingested, from 47 feeds** (business outlets and feeds added on 29 Dec 2026).
  - Bangladesh: Daily Star, Dhaka Tribune, TBS, Daily Observer, Prothom Alo, Ittefaq, Bangla Tribune, Jago News, Risingbd.
  - Bangladesh business and capital market: Arthosuchak (অর্থসূচক), Sharenews24 (শেয়ারনিউজ২৪), Textile Today, Business Inspection BD. Business sections also come from Daily Star (economy, stock market, banks, global economy), TBS (economy, stocks, banking, corporates) and Dhaka Tribune (business).
  - International: BBC, BBC Bangla, Al Jazeera, Guardian (incl. business, economics, stock markets), CNBC (incl. business, economy, finance, investing).
  - CNN: ingested but flagged stale, because its public feed stopped updating in 2023.
- **Not ingested, with the reason shown on the Sources page:**
  - No public feed: New Age, Financial Express, Bonik Barta, Share Biz, bdnews24, BSS, UNB. The Dhaka Stock Exchange and Bangladesh Bank publish no news feed either; their news comes through the outlets above.
  - The Business Post: its feed address redirects to an unrelated web-hosting blog.
  - Blocked with HTTP 403: Daily Sun, Kaler Kantho, Jugantor, AP.
  - Disallowed by robots.txt: Samakal, Reuters, Stock News BD.
- **Subscription publishers are not included.** FT, Bloomberg, NYT, Nikkei Asia and WSJ were removed on 29 Dec 2026, with all their articles (`scripts/remove-paid-sources.js`; a backup is kept in `data/backups/`).
- **Bangladesh and world news are shown separately** on the home page, the topic sections, Business, Trending and Latest.
- **Sections:** Bangladesh, World, Business, Politics, Crime, Law & Courts, Education, Health, Environment, Technology, Sports, Entertainment and Opinion. Each topic section shows Bangladesh and world news side by side. Business is divided into Economy, Markets, Finance & Deals and Industries, with 21 subcategories, each with its own page (`#/business/<name>`) and a menu at the top of the Business pages: economy, central bank & currencies, tax, revenue & budget, trade, jobs, prices, housing, capital market, DSE & CSE (Bangladesh only), money market, global markets, energy & commodities, banking, deals, venture capital, companies, transport, telecom, retail, pharma, startups.
- **After changing the keyword rules** in `server/lib/normalize.js`, stop the server and run `node scripts/reapply-rules.js` to re-classify stored articles. It backs up the database first.
- **English and Bangla news are shown separately.** The English / বাংলা switch in the header chooses the edition (English by default), and every list then shows that language only. The choice is remembered in the browser and in your account.
  - These need publisher permission or a licensed feed. Nothing is scraped or bypassed.
- **Analytics** (header link): charts of what NewsDesk has collected, for the last 24 hours, 7 days or 30 days, and for Bangladesh, the world or both. Each chart has a hover tooltip and a table view. Details are in ARCHITECTURE.md §5c.
  - **Coverage over time:** articles per hour or day by language and by Bangladesh/world, and the publishing rhythm by hour of day.
  - **Topics & people:** the topics, people, organisations and places in the most stories.
  - **Publishers:** output, own vs shared stories, first to report, time behind the first report, and top topics per outlet.
  - **Stories & sources:** the most widely covered stories, outlets per story, how long stories run, and source uptime.
  - Periods start at 28 Dec 2026, when collection began; the 7- and 30-day views fill in as the server keeps running.
- **People, organisations and places** have pages (`#/entity/<name>`): coverage over time in English and Bangla, latest stories, a timeline, and who they are reported with. One record covers every spelling (Mashrafe / Mashrafi / মাশরাফি).
- **Story pages** show "The story so far" when an event is part of a longer story (arrest → remand → charges). Each event stays its own story, and anything new since your last visit is marked.
- **Review list** (`#/review`, only on the computer running NewsDesk): uncertain entity matches and suggested new names wait there for your decision. Code never adds or merges an entity on its own. The page also has an accuracy sample of 50 entity links to mark.
- **Dark mode:** the site follows the system's dark setting.
- Sponsored or partner items in feeds that link off the publisher's domain are dropped (for example, CNN's credit-card ads).

## Layout

```
server/  index.js (HTTP API, auth, SSE) · api.js (queries) · db.js (schema) · sources.js (publisher registry)
         lib/  http.js (polite fetch) · feedparse.js · normalize.js (language, rules, entities, tokens)
         ai/claude.js (enrichment + summaries)
         intel/ entities · counts · arcs · analytics · index (cycle, entity pages, review samples)
         pipeline/ poll → enrich → cluster → trending → summarize → notify (index.js runs a cycle)
public/  editorial single-page client (no build step)
scripts/ probe-feeds, rebuild, inspect-stories, smoke (end-to-end API test), purge-offsite, ai-dryrun
test/    unit tests (synthetic fixtures only)
```
