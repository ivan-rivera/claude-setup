#!/usr/bin/env bash
# Thin wrapper over the Apify REST API (https://docs.apify.com/api/v2).
# Usage:
#   apify.sh search <query> [limit]          find Store Actors (popularity, rating, price)
#   apify.sh schema <owner~actor|owner/actor> input schema: required fields, types, defaults
#   apify.sh run <actor> <input.json|-> [--max-usd N] [--max-items N] [--out FILE] [--timeout SECS]
#                                            start, wait, download dataset items as JSON
#   apify.sh usage                           this month's spend vs. plan limit
#   apify.sh log <runId>                     tail of a run's log (debug failures)
set -euo pipefail

API="https://api.apify.com/v2"

# Token: env first; fall back to an interactive zsh so a key added to ~/.zshrc
# after the app started still works. Never printed, never put in a URL.
TOKEN="${APIFY_API_KEY:-${APIFY_TOKEN:-}}"
if [ -z "$TOKEN" ]; then
  TOKEN="$(zsh -ic 'printf %s "${APIFY_API_KEY:-$APIFY_TOKEN}"' 2>/dev/null || true)"
fi
[ -n "$TOKEN" ] || { echo "apify: APIFY_API_KEY is not set (export it in ~/.zshrc)" >&2; exit 1; }

command -v jq >/dev/null || { echo "apify: jq is required (brew install jq)" >&2; exit 1; }

api() { # api METHOD PATH [curl args...]
  local method="$1" path="$2"; shift 2
  local body status
  body="$(curl -sS -X "$method" -H "Authorization: Bearer $TOKEN" -w $'\n%{http_code}' "$@" "$API$path")"
  status="${body##*$'\n'}"; body="${body%$'\n'*}"
  if [ "$status" -ge 400 ]; then
    echo "apify: HTTP $status on $method $path: $(jq -r '.error.message? // .' <<<"$body" 2>/dev/null || echo "$body")" >&2
    return 1
  fi
  printf '%s' "$body"
}

actor_id() { printf '%s' "${1/\//~}"; } # owner/name -> owner~name

cmd="${1:-}"; shift || true
case "$cmd" in
  search)
    q="${1:?usage: apify.sh search <query> [limit]}"; limit="${2:-8}"
    api GET "/store" -G --data-urlencode "search=$q" --data-urlencode "limit=$limit" --data-urlencode "sortBy=relevance" |
      jq -r '
        def price:
          .currentPricingInfo as $p
          | if $p == null then "?"
            elif $p.pricingModel == "FREE" then "free (compute only)"
            elif $p.pricingModel == "PRICE_PER_DATASET_ITEM" then "$\($p.pricePerUnitUsd * 1000 | . * 100 | round / 100)/1k items"
            elif $p.pricingModel == "PAY_PER_EVENT" then
              ([$p.pricingPerEvent.actorChargeEvents[] | select(.isPrimaryEvent)] | first) as $e
              | if $e then "$\(($e.eventTieredPricingUsd.FREE.tieredEventPriceUsd // $e.eventPriceUsd) * 1000 | . * 100 | round / 100)/1k \($e.eventTitle | ascii_downcase)"
                else "pay-per-event" end
            elif $p.pricingModel == "FLAT_PRICE_PER_MONTH" then "RENTAL $\($p.pricePerUnitUsd)/mo"
            else $p.pricingModel end;
        .data.items[]
        | "\(.username)/\(.name)  —  \(.title)\n    users: \(.stats.totalUsers // 0) (30d: \(.stats.totalUsers30Days // 0))  rating: \((.stats.actorReviewRating // 0) * 10 | round / 10) (\(.stats.actorReviewCount // 0))  price: \(price)"'
    ;;

  schema)
    a="$(actor_id "${1:?usage: apify.sh schema <owner/actor>}")"
    api GET "/acts/$a/builds/default" |
      jq -r '.data.actorDefinition.input // (.data.inputSchema | fromjson?) // {}
        | (.required // []) as $req
        | "required: \($req | join(", ") | if . == "" then "(none)" else . end)\n",
          (.properties // {} | to_entries[]
           | "\(if (.key | IN($req[])) then "*" else " " end) \(.key) (\(.value.type // "?"))"
             + (if .value.default != null then "  default=\(.value.default | tojson)" else "" end)
             + (if .value.prefill != null then "  e.g.=\(.value.prefill | tojson | .[0:80])" else "" end)
             + (if .value.enum != null then "  one of=\(.value.enum | tojson | .[0:80])" else "" end)
             + "\n      \(.value.title // "")\(if .value.description then ": " + (.value.description | gsub("<[^>]*>"; "") | gsub("\\s+"; " ") | .[0:160]) else "" end)")'
    ;;

  run)
    a="$(actor_id "${1:?usage: apify.sh run <actor> <input.json|-> [--max-usd N] [--max-items N] [--out FILE] [--timeout SECS]}")"
    input_src="${2:?missing input file (use - for stdin)}"; shift 2
    max_usd="1"; max_items=""; out=""; timeout="900"
    while [ $# -gt 0 ]; do
      case "$1" in
        --max-usd) max_usd="$2"; shift 2 ;;
        --max-items) max_items="$2"; shift 2 ;;
        --out) out="$2"; shift 2 ;;
        --timeout) timeout="$2"; shift 2 ;;
        *) echo "apify: unknown flag $1" >&2; exit 2 ;;
      esac
    done
    if [ "$input_src" = "-" ]; then input="$(cat)"; else input="$(cat "$input_src")"; fi
    jq -e . >/dev/null <<<"$input" || { echo "apify: input is not valid JSON" >&2; exit 2; }

    for v in "$max_usd" "$timeout" ${max_items:+"$max_items"}; do
      [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "apify: '$v' is not a number" >&2; exit 2; }
    done
    qs="maxTotalChargeUsd=$max_usd&timeout=$timeout${max_items:+&maxItems=$max_items}"
    run="$(api POST "/acts/$a/runs?$qs" -H 'Content-Type: application/json' --data-binary "$input")"
    run_id="$(jq -r .data.id <<<"$run")"; ds="$(jq -r .data.defaultDatasetId <<<"$run")"
    echo "apify: run $run_id started (cap \$$max_usd) — https://console.apify.com/actors/runs/$run_id" >&2

    status="RUNNING"
    while :; do
      run="$(api GET "/actor-runs/$run_id?waitForFinish=60")"
      status="$(jq -r .data.status <<<"$run")"
      case "$status" in READY|RUNNING|TIMING-OUT|ABORTING) echo "apify: $status…" >&2 ;; *) break ;; esac
    done
    cost="$(jq -r '(.data.usageTotalUsd // 0) * 10000 | round / 10000' <<<"$run")"
    items="$(api GET "/datasets/$ds/items" -G --data-urlencode "clean=1" --data-urlencode "format=json")"
    n="$(jq length <<<"$items")"
    echo "apify: $status — $n items, ~\$$cost (final cost may settle a few seconds later)" >&2
    if [ -n "$out" ]; then printf '%s\n' "$items" >"$out"; echo "apify: wrote $out" >&2; else printf '%s\n' "$items"; fi
    [ "$status" = "SUCCEEDED" ] || exit 3
    ;;

  usage)
    api GET "/users/me/limits" |
      jq -r '.data | "spent $\(.current.monthlyUsageUsd | . * 100 | round / 100) of $\(.limits.maxMonthlyUsageUsd) this cycle (\(.monthlyUsageCycle.startAt[0:10]) → \(.monthlyUsageCycle.endAt[0:10]))"'
    ;;

  log)
    api GET "/actor-runs/${1:?usage: apify.sh log <runId>}/log" | tail -n 60
    ;;

  *)
    sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
