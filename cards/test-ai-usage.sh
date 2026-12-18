#!/bin/bash
# No provider calls, real login files or Keychain access.
set -eo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx13.0" \
  "$repo"/shared/*.swift "$repo"/cards/*.swift -o "$work/usage-card"
export HOME="$work" XDG_CONFIG_HOME="$work/xdg" CODEX_HOME="$work/login" TZ=America/Chicago
mkdir "$CODEX_HOME"
source "$repo/cards/ai-usage.sh"
for malformed in $'one\ntwo' $'one\rtwo' 'one"two' 'one\two'; do
  if headers 'X-Test: valid' "$malformed" > "$work/headers"; then exit 1; fi
  [ ! -s "$work/headers" ]
done
[ "$(headers 'X-Test: valid')" = 'header = "X-Test: valid"' ]
http() { echo "unexpected network request" >> "$work/network"; return 1; }
copilot_accounts() { echo "demo true"; }
copilot_fetch() { echo '{"copilot_plan":"business"}'; }
claude_cli_account() { echo 'test-cli'; }
claude_desktop_account() { echo 'test-desktop'; }
claude_fetch() { echo "$2" >> "$work/requests"; echo '{"seven_day":{"utilization":42}}'; }
codex_call() {
  echo "$2" >> "$work/requests"
  if [ -n "$changed" ]; then echo '{"tokens":{"account_id":"second"}}' > "$CURRENT"; fi
  if [ -n "$fail" ]; then return 3; fi
  echo '{"account_id":"new","credits":{"balance":"5100.50","has_credits":true},"rate_limit":{"primary_window":{"used_percent":19,"limit_window_seconds":604800}}}'
}
codex_balance() {
  echo "$2" >> "$work/balances"
  [ -z "$no_balance" ] || return 2
  echo '{"balance":"5100.5","expiring_balance_details":[{"amount_remaining":"5100.5","grant_type":"promotional_credit","expiry_date":"2099-01-01T00:00:00Z"}]}'
}
# Collector tests exercise failures as well as success. The collector itself
# uses nonzero returns to distinguish optional probes and missing accounts.
collect_mock() ( set +e; collect "$1" )
as_json() { collect_mock "$1" | INSOMNIA_USAGE_JSON=1 "$work/usage-card" "$1" | cut -d'|' -f2-; }
payload=$(printf '%s' '{"email":"test@example.test"}' | base64 | tr -d '=\n')
echo '{"tokens":{"account_id":"new","access_token":"dummy","id_token":"h.'"$payload"'.s"}}' > "$CURRENT"
printf 'codex test hidden' > "$DIR/accounts.conf"
[ "$(as_json codex)" = '[]' ]
[ ! -e "$work/requests" ]
echo 'claude desktop hidden' > "$DIR/accounts.conf"
cp "$CURRENT" "$DIR/codex/work.json"
echo '{"account_id":"old","credits":{"balance":"10000","has_credits":true}}' > "$CACHE/codex-work.json"
changed=1
out=$(as_json codex)
jq -e '.[0] | .balance == 5100.5 and .grants[0].kind=="promotional" and .meters[0].percent==19' <<< "$out" >/dev/null
[ "$(jq -r .tokens.account_id "$DIR/codex/work.json")" = new ]
changed=""
cp "$DIR/codex/work.json" "$CURRENT"
as_json codex >/dev/null
[ "$(wc -l < "$work/balances")" -eq 1 ]
[ "$(wc -l < "$work/requests")" -eq 1 ]
ONLY=$(identity codex new)
no_balance=1
out=$(as_json all)
jq -e 'length == 1 and .[0].grants[0].expires==null and .[0].meters[0].percent==19' <<< "$out" >/dev/null
[ "$(wc -l < "$work/requests")" -eq 2 ]
fail=1
out=$(as_json codex)
jq -e '.[0].stale and .[0].issue=="network unavailable"' <<< "$out" >/dev/null
fail=""
no_balance=""
out=$(collect_mock codex | "$work/usage-card" codex)
[ "$(sed -n '2p' <<< "$out" |cut -d'|' -f1)" = bar ]
grep -q "5,100.5 promotional credits" <<< "$out"
ONLY=""
as_json copilot | jq -e '.[0].meters==[] and .[0].issue=="no usage data"' >/dev/null
as_json claude | jq -e 'length==1 and .[0].meters[0].percent==42' >/dev/null
[ ! -e "$work/network" ]
echo "Collector identity, visibility, cache, refresh and failure checks passed"
