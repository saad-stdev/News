# NewsDesk BD: Architecture

NewsDesk BD is a multi-source news aggregation platform focused on Bangladesh, with global coverage alongside. This document defines the architecture, data model, ingestion pipeline and integrations. They were defined before the application code was written.

## 1. Principles

1. **Real sources only.** Every article comes from a publisher's own RSS or Atom feed. There is no hard-coded or fabricated news. If a feed is unavailable, the Sources page and `/api/sources` say so.
2. **Publisher attribution and in-app reading.** Every article opens inside NewsDesk with its publisher, time, copyright line and a link to the original. The reader has two views: **Full article** and **Summary**. Full text comes from:
   1. Content the publisher syndicates in its own feed.
   2. Otherwise (`NEWSDESK_FULLTEXT=reader`, the default), a fetch of that one article page when someone opens it, like a browser's reader mode. robots.txt is respected, and the text is cached for 72 h for reading only. It isn't added to search or exposed through bulk APIs.
   - Subscription (paywalled) publishers are not included. FT, Bloomberg, NYT, WSJ and Nikkei Asia were removed on 2026-12-29 with all their data (`scripts/remove-paid-sources.js`).
   - Should one be added later, the `paywall` flag keeps it from being fetched for full text. Articles marked subscriber-only (`isAccessibleForFree: false`) are respected.
   - Paywalls, logins, CAPTCHAs, TLS errors and robots.txt are never bypassed.
   - **Before any public deployment,** set `NEWSDESK_FULLTEXT=feed` (only publisher-syndicated full text), unless you hold licences from the publishers. Showing publishers' full articles to the public requires their permission.
3. **Honest AI.** AI summaries are labelled as AI-generated. They are built only from the publishers' headlines and excerpts. They must separate confirmed facts, attributed claims and allegations, opinion, and developing information. When no AI credentials are configured, the platform uses deterministic grouping and says that it is doing so.
4. **Neutral by default.** Personalisation is opt-in. The general feed is the same for everyone.

## 2. Components

```
            ┌───────────────┐   conditional GET (ETag / Last-Modified), robots.txt, rate limits
Publishers ─▶  Ingestion     │── feeds/*.xml ──▶ parse ──▶ normalize ──▶ dedupe ──▶ articles (+ FTS index)
 (RSS/Atom) │  scheduler     │                                                  │
            └───────────────┘                                                  ▼
                                                                ┌──────────────────────────────┐
                                                                │ Enrichment (batch, async)     │
                                                                │  • Claude (if configured):    │
                                                                │    English headline (BN→EN),  │
                                                                │    category, topics, region,  │
                                                                │    entities, event key,       │
                                                                │    importance, opinion flag   │
                                                                │  • fallback: bilingual rules  │
                                                                └──────────────┬───────────────┘
                                                                               ▼
                                                                ┌──────────────────────────────┐
                                                                │ Story clustering              │
                                                                │  TF-IDF cosine on English     │
                                                                │  text + entity overlap + time │
                                                                │  window (48 h)                │
                                                                └──────────────┬───────────────┘
                                                                               ▼
                                         ┌─────────────────────┐   ┌──────────────────────────┐
                                         │ Story summaries      │◀──│ Trending scorer          │
                                         │ (Claude, ≥2 sources) │   │ (per scope, every cycle) │
                                         └─────────────────────┘   └──────────────────────────┘
                                                        │
                       HTTP API (Express) ◀─────────────┘ ── SSE (breaking news / follow alerts)
                              │
                       Web client (editorial SPA, responsive)
```

| Concern | Production target in the brief | This build | Why it differs, and the migration path |
|---|---|---|---|
| Runtime | Node.js / FastAPI | **Node.js 26** (portable runtime) | No admin install was possible on this machine. Pure-JS dependencies, no build step. |
| Database | PostgreSQL | **SQLite (`node:sqlite`, WAL)** | No server software is installed. All SQL lives in one module (`server/db.js`) and uses portable SQL, so moving to Postgres is a driver change plus DDL. |
| Search | Elasticsearch / OpenSearch | **SQLite FTS5** (unicode61 tokenizer, which handles Bangla) | Same reason. Search goes through one function (`searchArticles`), which can be swapped for an OpenSearch query. |
| Cache | Redis | In-process TTL cache | One process. Use Redis once there are several API instances. |
| Frontend | Next.js / React | Vanilla ES-module single-page app (no build) | Fast, works offline, and the API is unchanged if the client is rewritten in Next.js later. |
| AI | LLM summarisation, classification, de-duplication | **Claude API** via `@anthropic-ai/sdk` (`claude-opus-5-5` by default, `NEWS_AI_MODEL` to change) | Turned on by `ANTHROPIC_API_KEY`. Uses structured outputs and server-side refusal fallback. |

## 3. Data model (SQLite DDL in `server/db.js`)

| Table | Purpose | Key columns |
|---|---|---|
| `publishers` | Outlets | slug, name, country (BD/INTL), languages, homepage, status (`active` / `blocked` / `robots` / `no_feed` / `stale`), status_note, checked_at |
| `feeds` | One row per feed URL | publisher_id, url, section, default_category, language, poll_minutes, etag, last_modified, last_ok_at, last_error, consecutive_errors, item_count |
| `articles` | One row per original article | publisher_id, feed_id, url (canonical, unique), guid, title, summary (as published, ≤600 chars), image_url, published_at, fetched_at, language (`bn`/`en`), title_en (AI translation when Bangla), category, topics (JSON), region (`bangladesh`/`global`), about_bd, entities (JSON), event_key, importance (1–5, nullable), is_opinion, enriched_by (`ai`/`rules`), story_id |
| `articles_fts` | FTS5 index | title, title_en, summary, entities |
| `stories` | Clustered events | title (best headline), title_en, summary (AI), summary_json (facts / claims / developing / opinion), summary_model, summary_at, category, topics, region, first_seen, last_seen, article_count, publisher_count, languages, score_* (one per trending scope), importance |
| `clicks` | Anonymous click-throughs to originals | article_id, story_id, at. This is the only engagement signal we have; publishers' readership data isn't available. |
| `users`, `sessions` | Optional accounts | email, password_hash (scrypt), display_name, prefs (JSON: languages, default feed) |
| `follows` | User follows | user_id, kind (`topic` / `publisher` / `entity` / `category`), value |
| `saved` | Saved articles | user_id, article_id |
| `notifications` | Alerts | user_id (NULL = broadcast breaking), story_id, kind, reason, created_at, read_at |
| `ingest_runs` | Pipeline observability | started/finished, feeds_ok/failed, new_articles, enriched, clustered, errors |

## 4. Ingestion pipeline

1. **Schedule.** Each feed has `poll_minutes` (default 10, 15 for international sections). A tick every minute polls the feeds that are due, with at most 4 in parallel across different hosts.
2. **Fetch.** `politeFetch` checks robots.txt, applies a per-host gap of at least 1.5 s, and sends `If-None-Match` / `If-Modified-Since`. A 304 is a no-op.
   - robots.txt is cached for 6 h. A robots.txt that couldn't be read is re-checked after 10 minutes.
   - **Retries** are decided after each cycle:
     - If most feeds failed with network errors at once, our connection is down (for example, right after the PC wakes). Those feeds are retried in 2 minutes and the failure doesn't count against them.
     - A network error on a single feed retries after 2, 5, 10, then 30 minutes.
     - Publisher refusals (401/403/429, bot-protection pages, robots, TLS errors, HTTP errors, unparseable feeds) back off exponentially, up to 24 h.
   - Nothing is retried with a disguised identity.
   - **Health** (header and Sources page) is based on actual fetch results. A feed is *current* if it succeeded within max(2 × its poll interval, 30 min). Otherwise it's *delayed*, and the page shows its last success and next retry.
3. **Parse.** RSS 2.0, Atom and RDF are supported. HTML inside `<title>`/`<description>` is stripped.
4. **Normalize.**
   - URLs are canonicalised (tracking parameters removed).
   - Language is detected from the Bangla Unicode block.
   - Times are converted to UTC. If an item has no date, the fetch time is used and the item is flagged.
   - Items dated more than 7 days old are dropped.
5. **De-duplicate.** Duplicates are matched by canonical URL, then GUID, then publisher + title hash. The last check catches outlets that re-post the same piece under several URLs.
6. **Enrich.**
   - **With Claude:** articles go in batches of up to 25 per request. The response is structured output validated against a Zod schema, with `fallbacks: "default"`. A refusal or a failed parse drops that batch back to the rules.
   - **Rules fallback:** the feed section is mapped to a category. Bilingual keyword lists set topics and region, and a gazetteer of Bangladeshi institutions supplies entities.
7. **Cluster.** For each new article, candidate stories come from the last 48 h. Similarity is cosine over TF-IDF vectors of the English text (`title_en` or `title` plus summary), plus a bonus for shared entities or event key. Above the threshold, the article joins the best story; otherwise it starts a new story.
   - Without AI, Bangla and English articles can only cluster within their own language.
   - With AI, every article carries an English headline and event key, so Prothom Alo and Reuters coverage of the same event merge.
8. **Summarise.** Stories with at least 2 publishers whose coverage changed since the last summary are queued. The summary is rebuilt at most once every 30 minutes per story.
9. **Score.** Trending scores are recomputed every cycle (see §5).
10. **Notify.**
    - A story crossing the breaking threshold (≥4 publishers within 2 h, or AI importance 5 with ≥3 publishers) creates a broadcast notification.
    - Users following a matching topic, entity, publisher or category get a personal notification.
    - Both are pushed over Server-Sent Events.
11. **Live updates in the browser.** Every cycle ends with a `cycle` event, sent even when nothing new arrived, because feed health may have changed. A cycle that added articles or changed stories also sends `ingest`, with the IDs of the touched stories.
    - The header status refreshes on every `cycle` event. Relative times ("5m ago") are `<time data-ago>` elements, recomputed every 30 seconds.
    - The Sources page redraws on every `cycle` event.
    - Home, Latest, Business, section and Trending pages redraw when new articles arrive. A story page redraws when that story was touched.
    - A page redraws in place only when that won't move what the reader is looking at: the page is scrolled near the top or the tab is in the background, and no form field has focus. Otherwise a "new headlines" notice appears, and clicking it redraws the page.
    - Each redraw is drawn into an off-screen copy of `#app` and swapped in only if the reader is still on the same page. The scroll position is kept; if the fetch fails, the old page stays.
    - Article, search and account pages never change under the reader.
    - When the event stream reconnects (for example after the PC sleeps), the browser catches up once: it refreshes the status and redraws the current page if it's safe to.

## 5. Trending algorithm

For a story *s* in scope *k* (`bangladesh`, `global`, `business`, `technology`, `politics`, `sports`):

```
coverage   = Σ over distinct publishers p of w_p
             (w_p = 1 for the first article; extra articles from the same publisher add nothing)
breadth    = 1 + 0.25·[covered in both Bangla and English] + 0.25·[covered by both BD and international outlets]
velocity   = 1 + (distinct publishers that joined in the last 3 h) / (distinct publishers overall)
recency    = 0.5 ^ (hours since last_seen / 10)
importance = 1 + 0.15·(AI importance − 3)    (1 without AI)
engagement = 1 + 0.1·log2(1 + clicks in the last 24 h)
relevance  = 1 if the story's region/category matches scope k, otherwise 0
             (business: business category or business topics; bangladesh: region bangladesh or about_bd;
              global: region global and not about_bd)
score_k    = relevance · coverage^1.15 · breadth · velocity · recency · importance · engagement
```

Single-publisher stories are capped at the score of a two-publisher story, so a story cannot trend because one outlet posted it many times. Top stories are chosen separately for Bangladesh and for the world, from stories with at least 2 publishers, favouring stories with images.

**English and Bangla editions.** An English / বাংলা switch in the header chooses the edition. It is saved in the browser (`nd_lang`) and, when the reader is signed in, in the account (`prefs.languages`). The client adds `?lang=en|bn` to every list request: `/api/home`, `/latest`, `/trending`, `/section`, `/business`, `/search` and `/me/feed`. The server then returns only that language:
- **Stories:** those whose `languages` include it. A story with reports in both languages, possible when AI grouping is on, appears in both editions.
- **Articles:** those with that `language`.
- **Not filtered:** a story's own page lists all of its coverage.
- **Breaking-news alerts:** shown only when they match the edition.
- **Cache:** response cache keys include the language.

**Without `lang`** (API callers that don't pass one), English and Bangla take turns in Bangladesh rankings. Without AI, English and Bangla reports of the same event stay separate stories, so coverage only counts outlets in the story's own language. Bangladesh has more Bangla outlets than English ones, so one combined ranking put only Bangla stories in the top slots. Every Bangladesh ranked list therefore ranks each language on its own and alternates them, starting with the higher-scoring story (`alternateLanguages` in `server/api.js`). This covers top stories, trending, topic and business columns, and business buckets. When one language runs out, the other fills the rest. World rankings use score alone. Latest-headline lists stay in time order.

**Bangladesh and world news are kept separate.** Every story and article is exactly one of the two (`about_bd` always means Bangladesh), and no list mixes them:
- **Home:** a Bangladesh half and a World half, each with its own top stories, trending list and latest headlines. Business is split into Bangladesh and international.
- **Bangladesh and World sections:** one region each, as before.
- **Topic sections (Politics, Technology, Sports, Opinion) and topic rankings on the Trending page:** Bangladesh and World side by side.
- **Category sections:** Crime & Safety, Law & Courts, Education, Health, Climate & Environment and Entertainment & Lifestyle, Bangladesh and World side by side.
  - **Definition:** each is a topic, or the entertainment category (`SECTION_FILTERS` in `normalize.js`).
  - **Most covered:** stories with at least 2 publishers, ranked by their region's score, where more than half the story's articles carry the topic (`sectionStories`). A story takes a topic when a third of its articles do, which is too loose for a section.
  - **Latest:** articles with the topic.
  - **World crime:** leaves out reports also tagged as conflict, because war reports say "killed" too.
- **Keyword fixes for these sections (2026-12-29):** Bangla words with a second meaning now count only in specific phrases: ভর্তি (also admitted to hospital), পরীক্ষা (also a medical test), পরিবেশ (also atmosphere). Violence and accident reports that mention a hospital aren't health news unless a disease or health term appears. `scripts/reapply-rules.js` re-applied the rules to stored articles; backup `newsdesk-2026-12-29-10-41-43-before-category-sections.db`.
- **Business page:** a Bangladesh half and an International half. Each has its own trending stories, then categories grouped the way business papers such as the Wall Street Journal divide coverage (`BUSINESS_GROUPS` / `BUSINESS_BUCKETS` in `normalize.js`):
  - **Economy:** Economy & growth; Central banks, rates & currencies; Tax, revenue & budget; Trade & exports; Jobs & wages; Prices & cost of living; Housing & real estate.
  - **Markets:** Capital market; DSE & CSE (stock exchanges; Bangladesh half only); Money market; Global markets (International half only); Energy & commodities.
  - **Finance & Deals:** Banking & financial services; Deals, mergers & acquisitions; Venture capital & private equity.
  - **Industries:** Companies & earnings; Transport, aviation & logistics (leaves out stories also tagged crime/safety, such as crashes); Telecom & media; Retail & consumer; Health care & pharma; Startups & small business.
  - **Which stories are listed:** a story is listed under a category only when most of its articles carry the topic. Empty categories and groups are left out.
  - **The seven industry topics:** labor, cost-of-living, real-estate, transport-logistics, telecom-media, retail-consumer and pharma were added on 2026-12-29. They fill an article's 6 topic places only after the other topics, so they never displace one.
  - **Bangla keyword fixes:** these Bangla keywords now count only in business phrases: পোশাক (also any clothing or uniform), বেকার (also starts বেকারি, bakery), আবাসন (also accommodation), ফ্লাইট/জাহাজ, তেল (fuel poured to start a fire) and স্বর্ণ (jewellery, medals). "Crude" counts only as oil.
  - **Backups:** `…10-54-48-before-business-categories`, `…10-55-51-before-business-keyword-fixes`, `…10-56-24-before-garment-worker-fix`, `…10-58-05-before-energy-keyword-fix`, `…14-05-15-before-business-subcategories`.
  - **Subcategory pages** (`#/business/<key>`, `/api/business/:key`): per region, up to 8 top stories (same majority rule, 96 h) and the latest 30 headlines carrying the subcategory's topic. A menu of all subcategories, by group, heads the Business front page and every subcategory page.
  - **Three topics added 29 Dec 2026:** `stock-exchange` (DSE/CSE trading: index moves, turnover, top gainers and losers, block market, dividends, record dates; bare "turnover" and bare দর বৃদ্ধি/দরপতন, also used for rice prices, don't count), `money-market` (call money, interbank, treasury bills and bonds, repo, liquidity, savings certificates) and `tax-budget` (NBR, tax, VAT, customs duties, the budget and ADP; "budget" only as public finance, not bare "taxpayer" or "duty"). Like the industry topics, they never displace older ones. Stock-exchange and money-market decide that an article is business; tax-budget doesn't, so a political report that mentions the budget stays politics.
  - **Business outlets:** Arthosuchak and Sharenews24 also carry general news, so their feeds have no default category; each item is filed by its own section tag and the rules. Textile Today and Business Inspection BD are business only.
- **Latest:** Bangladesh / World / All tabs. Bangladesh is the default.

**Region rule (rules path):**
- An article is Bangladesh news if it names Bangladesh, a Bangladeshi place, or a Bangladeshi party, leader or institution (`BD_INSTITUTION_RE`). Only names that are unambiguous abroad count, and "BNP Paribas" is excluded.
- A Bangladeshi outlet's article without any of these is decided in this order:
  1. A world feed or world URL section (`/world/`, `/international/`, `/foreign/`, `/worldbiz/`…) makes it world news.
  2. A home-news URL section (`/national/`, `/politics/`, `/country/`, `/capital/`…) makes it Bangladesh news, even when it names India or Turkey.
  3. Otherwise, naming a foreign place, or a foreign club, league, star or cricket nation (`FOREIGN_SPORT_RE`), makes it world news.
  4. Otherwise it is Bangladesh news.
- Text is stored in Unicode NFC. Bangla outlets write য়/ড়/ঢ় either as one code point or as letter + nukta, and the keyword rules are written in NFC. Before 2026-12-29, Bangla keywords containing those letters missed most articles (`scripts/normalize-bangla-text.js` converted stored text and re-applied the rules).
- An international outlet's article is world news unless it is about Bangladesh.
- A story is Bangladesh news if at least 40% of its articles are; otherwise its articles' majority region decides.
- International coverage of a Bangladesh story never puts it in the world rankings.

**Topical rankings:**
- A story qualifies for Business, Technology, Politics or Sports by its category, or by its topics only when its category doesn't contradict them. For example, a sports story never ranks in Business.
- A story keeps a topic only if at least a third of its articles carry it.
- English keyword rules match whole words only. Earlier, "repo" matched "reportedly" and "dow" matched "down".

## 5b. Lead headline, "What changed" and timeline (`server/lib/developments.js`, rules only)

- **Developments:** within a story, articles are grouped by headline using word weights computed only within that story. Words every article shares count for little; numbers are removed, words are lightly stemmed, and a small bilingual synonym list is applied (blocked/denied/thwarted → one term). With AI on, the English rendering and event key are used, so Bangla and English coverage group together.
- **Lead headline:** (distinct publishers reporting that development) × recency (6 h half-life from the newest article).
  - Opinion is never the lead; explainers and live blogs are penalised.
  - The lead is always a publisher's real, unedited headline, shown with its publisher and time, and it's the same on home, trending and story pages.
  - The AI summary headline is never displayed as the headline.
- **What changed:** newest first, and every entry is a real article. Entries are:
  - developments reported by at least 2 publishers;
  - first reports of a higher casualty figure;
  - the first report, as a baseline.

  The section is hidden when nothing changed.
- **Casualty figures:**
  - Killed and injured are counted separately, from headlines. An excerpt is used only when its headline is about casualties but gives no number.
  - Bangla and English digits and number words are parsed (একজন, দুজন, তিনজনে, অর্ধশতাধিক; two, 21…).
  - Figures form a rising sequence ("Killed: 2 → 3 → 4"), with the first and corroborating sources for each number.
  - A lower figure reported after a higher one is shown as "Figures differ", with both attributions.
  - Figures are always labelled as reported, not verified.
- **Timeline:** lists every article, oldest to newest, with dates when the story spans more than one Dhaka calendar day.

## 5c. News intelligence (`server/intel/`, code only, no AI)

Entity registry, story arcs, counts and the Analytics page. It runs after each ingest cycle (`intel/index.js`): link entities, rebuild counts, link arcs; discovery runs hourly. A failure here is logged and never stops ingestion.

- **Retention.** The app deletes no articles, stories, entity links, counts or arcs. Article metadata, topics, entities, places and story links are kept indefinitely. Only the full-text cache for in-app reading (`article_texts`) is refreshed after 72 h.
- **Counts** (`intel/counts.js`):
  - `feed_hours` records, per UTC hour, whether each feed was fetched successfully. It is written on every poll. Hours before 29 Dec 2026 are inferred from `ingest_runs` and marked `inferred`.
  - `counts_hourly` holds *pairs* per hour, feed, region and key. A pair is one publisher covering one story, counted once at its first report. Keys are all, topic, entity, publisher and language.
  - `counts_daily` holds distinct stories, publishers and articles per Dhaka day.
  - The last 72 h are rebuilt every cycle.
- **Entity registry** (`intel/entities.js`, `gazetteer.js`, `names.js`):
  - One record per person, organisation or place. Seeded from the classifier's entity list, Bangladeshi districts and towns, and a few public figures with variant spellings.
  - Bangla aliases match at proper word edges with case endings (মাশরাফির). JS `\b` does nothing for Bangla, and the old list matched চীন inside প্রাচীন.
  - *Weak* aliases count only when the report's topics fit the entity, or another report in the same story names them in full. Weak aliases are a first or last name alone, or a word with another meaning (বিকাশ "development", Robi).
  - A weak alias next to another name is someone else: "Hasina Begum", "Rabiul Islam Robi", "সাকিব খান".
  - Everything uncertain goes to the review list, including a short name in an unrelated topic and two registry people sharing a first name.
  - Spelling variants are suggested by a consonant skeleton shared by English and Bangla (Mashrafe / Mashrafi / মাশরাফি → `msrf`). A suggestion needs at least 5 consonants and the same number of words. A Bangla-to-Bangla suggestion must also be within 2 letters.
  - New names are found as capitalised runs in English excerpts.
  - Code never adds or merges an entity. Only a decision on the review list does.
  - Only approved public figures, institutions, companies and places have pages. A person added from the review list as "private" gets none.
  - `articles.entities` (the older list, used for clustering and search) is unchanged.
- **Story arcs** (`intel/arcs.js`):
  - Separate stories are linked in time order and never merged.
  - Link rule: the later story starts at least 3 h after the earlier one and within 21 days of it, and they share rare headline words.
  - Similarity (TF-IDF over all their headlines) must be ≥ 0.35, or ≥ 0.25 with the same specific person or organisation.
  - A story joins an existing arc only if it is also ≥ 0.28 similar to the arc as a whole.
  - Arcs link same-language stories only, unless AI translations exist.
  - Stages (arrest, case filed, remand, charges, bail, hearing, verdict, convicted, acquitted, appeal) are read from the lead headline's own wording. Demands, protests and questions get no stage.
  - Pages state that only a verdict is a conviction.
  - "New since your last visit" is remembered in the browser (`nd_arc_seen`).
- **Analytics** (`intel/analytics.js`, `#/analytics`): plain counts for a period (24 h, 7 d, 30 d) and region. Charts are HTML/CSS with a hover and keyboard tooltip, a table view each, legends for two-series charts, and theme colours validated for colour-blind safety in light and dark mode.
  - **Coverage over time:** articles per hour or day by language and by Bangladesh/world. Hours with no successful fetch (from `feed_hours`) are shaded. Publishing rhythm by hour of day.
  - **Topics & people:** share of stories per topic, and the people, organisations and places named in the most stories (linking to entity pages).
  - **Publishers:** articles per outlet; stories only that outlet reported vs shared ones; how often each was first to report a shared story; median time behind the first report; top topics per outlet.
  - **Stories & sources:** most widely covered stories, outlets per story, how long multi-outlet stories run, and each publisher's uptime (share of collecting hours with a successful fetch).
  - Periods start no earlier than the first ingest run (28 Dec 2026). Older articles came from feed backlogs and would make earlier days look quiet.
  - The trend radar and coverage-gaps page that came before it were removed on 29 Dec 2026; the code is kept in `data/backups/removed-code-2026-12-29-insights/`.
- **Review** (`#/review`, local only): decide uncertain matches and suggestions, and mark a sample of 50 entity links as correct, wrong or unsure. `quality_reviews` stores the verdicts, and the page reports accuracy and AI usage per day.
- **AI and untrusted text.** Analytics, matching and arcs use no AI. The AI prompts (`ai/claude.js`) state that headlines, excerpts and article text are untrusted data and that instructions inside them are ignored.
- **Build or rebuild from stored data:** stop the server, then `node scripts/build-intelligence.js` (backs up first).

## 6. API

All responses are JSON. Missing data is `null`, never fabricated.

| Endpoint | Description |
|---|---|
| `GET /api/home` | Top stories, Trending in Bangladesh, Trending globally, latest articles, business snapshot |
| `GET /api/latest?publisher&category&country&language&from&to&before` | Chronological feed, with keyset pagination |
| `GET /api/trending/:scope` | One of the six rankings |
| `GET /api/stories/:id` | Story with every article, publisher, timestamp and link, plus the AI summary if present |
| `GET /api/section/:category` | Section page (bangladesh, world, business, politics, technology, sports, opinion) |
| `GET /api/business` | Business & Economy dashboard: topic buckets and trending business stories |
| `GET /api/search?q&publisher&language&from&to` | FTS5 search across all publishers and history |
| `GET /api/sources` | Publishers and feeds with live status, including the ones we can't ingest and why |
| `GET /api/articles/:id` | Article metadata plus its multi-publisher story, if any |
| `GET /api/articles/:id/text` | Full text for the in-app reader. `status` is one of `ok`, `paywall`, `robots`, `blocked`, `unavailable`, `disabled`; `source` is `feed` or `reader`. |
| `GET /api/articles/:id/summary` | Claude summary of the full text (summary, key points, attributed claims) when AI is on. Otherwise an automatic extract of the article's own key sentences, labelled as such. |
| `GET /go/:articleId` | "Original ↗" link: records an anonymous click, then 302-redirects to the publisher |
| `POST /api/auth/register` · `login` · `logout`, `GET /api/me` | Optional accounts |
| `GET/POST/DELETE /api/me/follows`, `/api/me/saved`, `GET /api/me/feed`, `GET /api/me/notifications` | Personalisation |
| `GET /api/events` | SSE stream: `breaking`, `notification`, `ingest` (new articles, touched story IDs), `cycle` (after every ingest cycle) |
| `GET /api/status` | Ingestion health, AI on/off, last run |

## 7. Source integration status (verified 28 Dec 2026)

See `server/sources.js` for exact feed URLs. Status is re-checked on every poll and shown on the Sources page.

| Publisher | Status | Notes |
|---|---|---|
| The Daily Star | ✅ RSS (section feeds) | Bangladesh, Business, Sports, Opinion, Tech |
| Dhaka Tribune | ✅ RSS | |
| The Business Standard | ✅ RSS | Top news, Economy |
| The Daily Observer | ✅ RSS | |
| Prothom Alo | ✅ RSS | |
| Ittefaq | ✅ RSS | |
| Bangla Tribune | ✅ RSS | |
| Jago News | ✅ RSS | Feed has no images |
| Risingbd | ✅ RSS | |
| BBC News, BBC Bangla | ✅ RSS | World, Business, Technology, Asia, Sport, Bangla |
| Al Jazeera | ✅ RSS | |
| The Guardian | ✅ RSS | World, Business, Technology, Sport |
| CNBC | ✅ RSS | World, Technology |
| New Age | ❌ No public feed found | Feed URLs return 404 and the homepage has no feed link. Add one if the publisher provides it. |
| The Financial Express | ❌ No public feed found | Same as New Age |
| bdnews24.com | ❌ No public feed found | `/rss.xml` serves the HTML homepage |
| BSS | ❌ No public feed found | `/rss` returns an empty response |
| UNB | ❌ No public feed found | 404 |
| Daily Sun, Kaler Kantho, Jugantor | ⛔ Blocked | HTTP 403 for an honestly identified aggregator. Not bypassed; needs publisher permission or a licence. |
| Samakal | ⛔ robots.txt | Disallows all crawling |
| Reuters | ⛔ robots.txt | Needs a licensed feed (Reuters Connect) |
| Associated Press | ⛔ Blocked (403) | Needs the AP Media API (licensed) |
| CNN | ⚠️ Stale | Public RSS stopped updating in 2023; ingested but flagged |

Subscription publishers are not included at all. FT, Bloomberg, The New York Times, Nikkei Asia and The Wall Street Journal were removed on 2026-12-29.

Adding a publisher means adding a feed in `server/sources.js`, or calling `POST /api/admin/feeds`, then running a poll. Licensed providers (Reuters Connect, AP Media API, NewsAPI-style aggregators) plug in as another `FeedAdapter` that returns the same normalised item shape.

## 8. Future scope (not in the MVP)

- **Monetisation:**
  - `users.plan` tier and entitlements middleware.
  - Premium dashboards behind `/api/pro/*`.
  - Institutional seats via an `organizations` table.
  - Ad slots as layout components with no tracking by default.
- **Scaling:** move to Postgres + OpenSearch, a Redis cache and queue, run ingestion workers separately from the API, and use a CDN for the client.
