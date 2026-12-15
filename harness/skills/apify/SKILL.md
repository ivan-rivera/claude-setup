---
name: apify
description: "Scrape structured data at scale with Apify's ready-made Actors: Google Maps places and reviews, LinkedIn, Instagram, TikTok, X, Reddit, Amazon, YouTube, app stores, job boards, or any site that blocks plain fetching. Use when the user wants a list or dataset (leads, competitors, reviews, prices, posts) rather than an answer, when Tavily or the browser gets blocked, or when they mention Apify. Not for one-off page reads or web search: use Tavily or the browser for those."
argument-hint: "<what to scrape>"
allowed-tools: Bash(~/.claude/skills/apify/apify.sh:*)
---

# Apify

Run Apify Store Actors (hosted scrapers) through the REST API with `~/.claude/skills/apify/apify.sh`. Auth comes from `APIFY_API_KEY` in `~/.zshrc`. The script reads it, so never echo the key or put it in a URL.

## When to use it, and when not to

| Need | Use |
|---|---|
| Answer a question, read a page or two, search the web | Tavily / the browser, **not** this |
| A dataset: 50+ rows of places, reviews, profiles, posts, listings | **Apify** |
| A site that blocks fetches (LinkedIn, Instagram, TikTok, Google Maps, Amazon) | **Apify** |
| Recurring scraping or monitoring | Apify, but schedule it in the Apify console, not here |

## Workflow

1. **Find an Actor.** `apify.sh search "<platform + data>"`. Pick by this order of trust:
   - published by `apify/` or a long-standing vendor (e.g. `compass/`, `clockworks/`, `streamers/`)
   - high `users` and 30-day users, rating ≥ 4
   - a price you can state. Skip `RENTAL` Actors: they charge a monthly fee before any results.
2. **Read its input.** `apify.sh schema <owner/actor>`. `*` marks required fields, and `e.g.=` shows the prefill example. Build the smallest input that answers the question, and set the Actor's own limit fields (`maxItems`, `maxCrawledPlacesPerSearch`, `resultsLimit`…) low.
3. **Say the cost before running.** Work it out as rows × the price per item from `search`, and check `apify.sh usage` for the monthly budget. Tell the user the Actor, the input in one line, and the expected cost. If it's over **$1**, or more than a fifth of what's left this month, wait for their go-ahead.
4. **Run.** Write the input JSON to the scratchpad, then:
   ```bash
   ~/.claude/skills/apify/apify.sh run <owner/actor> <input.json> --max-usd <cap> --out <scratchpad>/<name>.json
   ```
   `--max-usd` (default `1`) is a hard cost cap Apify enforces. `--max-items` caps the rows charged on pay-per-result Actors. The script waits however long the run takes (default timeout 900s), then downloads the cleaned items. The run's progress and its console link go to stderr.
5. **Use the data.** Inspect it with `jq` (`length`, `.[0] | keys`) before reading it all. Summarise, filter or convert (CSV with `jq -r`) as the user needs. If the data is meant to be kept, move the file out of the scratchpad into the project. Big datasets stay in files and don't get pasted into chat.

## Smoke test

`apify/website-content-crawler` with `{"startUrls":[{"url":"https://example.com"}],"maxCrawlPages":1,"crawlerType":"cheerio","proxyConfiguration":{"useApifyProxy":true}}` costs well under a cent.

## Rules

- **Cost:** always set `--max-usd`. Never bump the cap just to get a failed run through. Report what it cost (stderr gives `~$`).
- **Terms and privacy:** scraping logged-in or personal data (LinkedIn profiles, emails, reviewer names) can break the site's terms and GDPR. Fine for research. If the data feeds a product or outreach, flag the risk to the user, and keep personal fields out unless they asked for them (e.g. `scrapeReviewsPersonalData: false`).
- **Failures:** exit code 3 means the run didn't succeed. Open the console link from stderr, or run `apify.sh log <runId>`. The usual causes are bad input or the cost cap being hit, so don't blindly retry.
- **Sync limit:** don't use the `run-sync` endpoints. They time out at 300s, and this script waits as long as needed instead.
