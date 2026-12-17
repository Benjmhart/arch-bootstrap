#!/usr/bin/env bash
# azure-guard -- hourly on micro: Azure is pay-as-you-go since 2026-12-13 (fleet-control decisions.md, Ben: "Upgrade now,
# alerts"), so nothing stops charges by itself once the CA$286 sign-up credit is spent or expires. This deletes resource
# group condor (az1 and every cloud-condor VM, disks, IPs) when the cost since the credit started comes within
# AZ_MARGIN of the credit (Cost Management data lags up to a day) or one day before the credit expires. Notifies (exit 75)
# once at AZ_WARN of the credit, on a deletion, every run while it cannot check (no credentials: the guard is off), and once
# when anything outside the RG costs over CA$1: the SP can delete only the RG, so that spend is Ben's to stop (fleet 91).
# Credentials: ~/.config/azure-guard/sp.json (600) {tenant, appId, password, subscription, rg (default condor)}: a
# service principal with Contributor on that RG and Cost Management Reader on the subscription (fleet 82).
set -euo pipefail
sp=${AZ_SP:-$HOME/.config/azure-guard/sp.json}
# Amounts are in the billing currency, CAD: the credit is CA$286 (CA$285.96 left + CA$0.34 spent, portal 2026-12-14).
start=${AZ_CREDIT_START:-2026-12-13} end=${AZ_CREDIT_END:-2027-01-12} credit=${AZ_CREDIT:-286}
margin=${AZ_MARGIN:-30} warn=${AZ_WARN:-220}
st=${XDG_STATE_HOME:-$HOME/.local/state}/chores/azure-guard.warned
[[ -r $sp ]] || { echo "GUARD OFF: no $sp: Azure can bill the card unchecked (fleet 82)"; exit 75; }
j() { jq -er "$1" "$sp"; }
# miss: a token or cost query that fails alerts only when the run before failed too (Ben 2026-12-16: quieter; the margin
# covers an hour's spend many times over). A missing sp.json stays loud at once.
miss() { [[ -e $st.miss ]] && { echo "GUARD OFF: $1 (two runs in a row)"; exit 75; }
         touch "$st.miss"; echo "missed: $1 (alerts if the next run misses too)"; exit 0; }
rg=${AZ_RG:-$(jq -r '.rg // "condor"' "$sp")}
tok=$(curl -fsS -m30 https://login.microsoftonline.com/"$(j .tenant)"/oauth2/v2.0/token \
  -d grant_type=client_credentials -d scope=https://management.azure.com/.default \
  --data-urlencode client_id="$(j .appId)" --data-urlencode client_secret="$(j .password)" | jq -er .access_token) \
  || miss "no Azure token (secret expired? rotate the service principal)"
# ClientType: Cost Management throttles per client type; a request without one shares Azure's default bucket, which was
# empty on ~1 run in 3 (2026-12-14..16, GUARD OFF; probe 2026-12-16 20:40: 429 with clienttype-requests 0, then three
# 200s with the header). --retry covers a 429 left over.
arm() { curl -fsS -m60 --retry 5 --retry-max-time 600 -H 'ClientType: fleet-azure-guard' \
  -H @<(printf 'Authorization: Bearer %s\n' "$tok") -H 'Content-Type: application/json' "$@"; }
sub=https://management.azure.com/subscriptions/$(j .subscription)
today=$(date +%F)
rows=$(jq -n --arg f "$start" --arg t "$today" '{type: "ActualCost", timeframe: "Custom", timePeriod: {from: $f, to: $t},
    dataset: {granularity: "None", aggregation: {c: {name: "Cost", function: "Sum"}},
              grouping: [{type: "Dimension", name: "ResourceGroupName"}]}}' |
  arm -X POST --data-binary @- "$sub/providers/Microsoft.CostManagement/query?api-version=2023-11-01" |
  jq -ec '.properties.rows') || miss "cost query failed"
rm -f "$st.miss"
cost=$(jq -r 'map(.[0]) | add // 0' <<<"$rows")  # rows: [cost, resource group, currency]
outside=$(jq -r --arg rg "$rg" '[.[] | select((.[1] // "" | ascii_downcase) != ($rg | ascii_downcase)) | .[0]] | add // 0' <<<"$rows")
left=$(jq -n "$credit - $cost")
if jq -ne "$cost >= $credit - $margin" >/dev/null || [[ ! $today < $(date -d "$end -1 day" +%F) ]]; then
  code=$(arm -o /dev/null -w '%{http_code}' -X DELETE "$sub/resourceGroups/$rg?api-version=2021-04-01" || true)
  case $code in 202|200) echo "DELETED resource group $rg: cost \$$cost of \$$credit, credit ends $end"; exit 75 ;;
                404) echo "nothing to guard: $rg gone; cost \$$cost of \$$credit"; exit 0 ;;
                *) echo "DELETE $rg FAILED (HTTP $code): delete it in the portal NOW; cost \$$cost of \$$credit"; exit 75 ;; esac
fi
if jq -ne "$cost >= $warn" >/dev/null && [[ ! -e $st ]]; then
  touch "$st"; echo "cost \$$cost of the \$$credit credit (\$$left left; deleted at \$$((credit - margin)) or $end)"; exit 75
fi
if jq -ne "$outside > 1" >/dev/null && [[ ! -e $st.outside ]]; then
  touch "$st.outside"; echo "NOTE: \$$outside spent outside RG $rg (this guard can't stop it): $(jq -r --arg rg "$rg" \
    '[.[] | select((.[1] // "" | ascii_downcase) != ($rg | ascii_downcase)) | "\(.[1] // "none") \(.[0])"] | join(", ")' <<<"$rows")"; exit 75
fi
echo "ok: cost \$$cost of \$$credit since $start (\$$left left), credit ends $end"
