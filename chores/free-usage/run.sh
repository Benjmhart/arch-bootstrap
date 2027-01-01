#!/usr/bin/env bash
# free-usage -- daily, read-only: what each free / prepaid AI source has used, has left, and when it resets or expires.
# One line per source to $OPS/<host>-free-usage.log: `TIME source | used | available | expiring` (`?` = unknown);
# the orchestrator's digest reads it (orchestrator c302927 briefs/model-usage-strategy-2026-12-14.md, action 4).
# One bad source is a `?` line, never a failed chore. Keys come from the free-llm bench's key files and go to curl
# through a header file descriptor: never on a command line, never in the log. The bench DB is read from a copy.
set -uo pipefail
set +x
log="${OPS:-$HOME/.local/state/ops}/$(uname -n)-free-usage.log"; mkdir -p "${log%/*}"
bench="${BENCH_ROOT:-$HOME/.local/share/bench}" keys="$bench/free-llm/.config/opencode/keys"
ts=$(date +%FT%H:%M) day=$(date -d '24 hours ago' +%s) month=$(date -d "$(date +%Y-%m-01)" +%s)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
n=0 unknown=0
line() { printf '%s %s | %s | %s | %s\n' "$ts" "$1" "${2:-?}" "${3:-?}" "${4:-?}" >> "$log"; n=$((n+1)); [[ ${2:-?} == "?"* ]] && unknown=$((unknown+1)); }
key() { [[ -s $keys/$1 ]] && tr -d '\n' < "$keys/$1"; }
auth() { printf 'Authorization: Bearer %s\n' "$(key "$1")"; }

# opencode (free-llm bench): tokens per model from assistant messages, last 24h and this month.
db="$bench/free-llm/.local/share/opencode/opencode.db"
if [[ -r $db ]] && cp "$db" "$tmp/oc.db" && { [[ ! -e $db-wal ]] || cp "$db-wal" "$tmp/oc.db-wal"; }; then
  [[ -e $tmp/oc.db-wal ]] && sqlite3 "$tmp/oc.db" 'pragma wal_checkpoint' >/dev/null 2>&1   # fold the WAL into the copy
  out=$(sqlite3 -separator ' ' "file:$tmp/oc.db?mode=ro&immutable=1" "
    select json_extract(data,'\$.model.providerID')||'/'||json_extract(data,'\$.model.id'),
      sum(case when time_created >= $day*1000 then json_extract(data,'\$.tokens.input')+json_extract(data,'\$.tokens.output') else 0 end),
      sum(json_extract(data,'\$.tokens.input')+json_extract(data,'\$.tokens.output')), printf('%.4f', sum(json_extract(data,'\$.cost')))
    from session_message where type='assistant' and time_created >= $month*1000 and json_extract(data,'\$.tokens') is not null
    group by 1 order by 1" 2>/dev/null) || out='?'
  if [[ $out == '?' ]]; then line opencode '?' '?' '?'
  elif [[ -z $out ]]; then line opencode "0 tok this month"
  else while read -r m d mo c; do line "opencode:$m" "24h $d tok, month $mo tok, \$$c"; done <<<"$out"; fi
else line opencode '?' '?' '?'; fi

# pi benches: tokens per provider/model from the session logs.
for s in "$bench"/pi-*/.pi/agent/sessions; do
  [[ -d $s ]] || continue
  b=${s#"$bench"/}; b=${b%%/*}
  out=$(find "$s" -name '*.jsonl' -newermt "@$month" -exec cat {} + 2>/dev/null | jq -rs --argjson d "$day" --argjson m "$month" '
    [ .[] | .message? // empty | select(.usage? and (.timestamp|type) == "number" and .timestamp/1000 >= $m) ]
    | group_by(.provider + "/" + .model)[]
    | "\(.[0].provider)/\(.[0].model) \(map(select(.timestamp/1000 >= $d) | .usage.totalTokens) | add // 0) \(map(.usage.totalTokens) | add) \(map(.usage.cost.total // 0) | add * 10000 | round / 10000)"' 2>/dev/null) || out='?'
  if [[ $out == '?' ]]; then line "$b" '?'
  elif [[ -z $out ]]; then line "$b" "0 tok this month"
  else while read -r m d mo c; do line "$b:$m" "24h $d tok, month $mo tok, \$$c"; done <<<"$out"; fi
done

# OpenRouter: credit spend and the free-model daily request allowance.
if [[ -n $(key openrouter) ]] && j=$(curl -fsS -m 20 -H @<(auth openrouter) https://openrouter.ai/api/v1/key 2>/dev/null); then
  line openrouter "$(jq -r '.data | "$\(.usage_daily) today, $\(.usage_monthly) month; free \(.free_model_daily_requests.used // "?") req today"' <<<"$j")" \
    "$(jq -r '.data | "$\(.limit_remaining // "?") of $\(.limit // "?") \(.limit_reset // ""); free \(.free_model_daily_requests.remaining // "?")/\(.free_model_daily_requests.limit // "?") req/day"' <<<"$j")" \
    "$(jq -r '.data | "limit resets \(.effective_budget.resets_at // "?"); key expires \(.expires_at // "never")"' <<<"$j")"
else line openrouter '?' '?' '?'; fi

# Cloudflare Workers AI: neurons today (UTC), 10k/day free, resets 00:00 UTC.
if [[ -n $(key cloudflare) && -n $(key cloudflare-account) ]]; then
  body=$(jq -nc --arg a "$(key cloudflare-account)" --arg s "$(date -u +%FT00:00:00Z)" --arg e "$(date -u +%FT%TZ)" \
    '{query: "query($a:String!,$s:Time!,$e:Time!){viewer{accounts(filter:{accountTag:$a}){aiInferenceAdaptiveGroups(limit:1000,filter:{datetime_geq:$s,datetime_leq:$e}){sum{totalNeurons}}}}}", variables: {a:$a, s:$s, e:$e}}')
  j=$(curl -sS -m 20 -H @<(auth cloudflare) -H 'Content-Type: application/json' --data @- https://api.cloudflare.com/client/v4/graphql <<<"$body" 2>/dev/null)
  u=$(jq -r 'if .errors then "? (\(.errors[0].message))" else ([.data.viewer.accounts[0].aiInferenceAdaptiveGroups[].sum.totalNeurons] | add // 0 | round) end' <<<"$j" 2>/dev/null)
  if [[ $u =~ ^[0-9]+$ ]]; then line cloudflare "$u neurons today" "$((10000 - u)) of 10000/day" "resets 00:00 UTC"
  else line cloudflare "${u:-?}" '?' "resets 00:00 UTC"; fi
else line cloudflare '?' '?' '?'; fi

# Kaggle: GPU and TPU hours this week. The CLI prints "Warning: ... outdated" on stdout before the CSV once a newer
# release exists (`?` every day 2026-12-23 to 2027-01-01): read from the header line on.
if command -v kaggle >/dev/null && q=$(timeout 60 kaggle quota -v </dev/null 2>/dev/null | sed -n '/^resource,/,$p') && [[ -n $q ]]; then
  while IFS=, read -r r u rem tot at; do line "kaggle:$r" "$u" "$rem of $tot" "resets $at"; done < <(tail -n +2 <<<"$q")
else line kaggle '?' '?' '?'; fi

# Modal: metered cost this month against the Starter plan's $30 monthly credit.
if command -v modal >/dev/null && j=$(timeout 60 modal billing summary --json </dev/null 2>/dev/null); then
  c=$(jq -r '.metered_cost | tonumber | . * 100 | round / 100' <<<"$j" 2>/dev/null)
  line modal "\$${c:-?} this month" "\$$(jq -rn --arg c "${c:-0}" '30 - ($c|tonumber)') of \$30 credit (Starter, assumed)" "resets $(date -d "$(date +%Y-%m-01) +1 month" +%F)"
else line modal '?' '?' '?'; fi

# Colab: compute units. Needs a signed-in colab-cli; never prompt (stdin closed), and keep its output out of the log.
# --auth=adc: Ben signed in with gcloud application-default credentials (errand 3de8, 2026-12-14).
if command -v colab >/dev/null && u=$(timeout 60 colab --auth=adc usage </dev/null 2>&1) && grep -q 'Current balance' <<<"$u"; then
  line colab "$(grep -oE 'Usage rate: [0-9.]+/hr' <<<"$u")" "$(grep -oE '[0-9.]+ compute units' <<<"$u")" '?'
else line colab '?' '?' "? (colab-cli not signed in)"; fi

# agy benches: 429 / RESOURCE_EXHAUSTED responses in the last 24h (glog lines carry MMDD HH:MM:SS; a JSON error body's
# lines carry none, so they take the time of the glog line above them).
# No year in glog stamps: on Jan 1 the window wraps (1231 ... to 0101 ...), hence `s > e` below.
since=$(date -d '24 hours ago' '+%m%d %H:%M:%S') now=$(date '+%m%d %H:%M:%S')
for h in "$bench"/agy-*; do
  [[ -d $h/.gemini/antigravity-cli/log ]] || continue
  c=$(cat "$h"/.gemini/antigravity-cli/log/*.log 2>/dev/null | awk -v s="$since" -v e="$now" '
    /^[IWEF][0-9]{4} [0-9:.]+ / { t = substr($1, 2) " " substr($2, 1, 8) }
    /RESOURCE_EXHAUSTED/ && (s > e ? t >= s || t <= e : t >= s) { n++ } END { print n + 0 }')
  line "${h##*/}" "$c 429s in 24h" '?' '?'
done

# NVIDIA build.nvidia.com: no API reports the credit balance (2026-12-14); see build.nvidia.com in a browser.
line nvidia '?' '?' '? (no credit API)'

echo "$n sources logged to $log, $unknown unknown"
