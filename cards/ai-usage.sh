#!/bin/bash
# Insomnia usage collector. Provider data goes through a private pipe to
# usage-card, which produces terminal rows or versioned Mac account records.
# No writes to live logins. Only detached snapshots can rotate under a lock.
PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
umask 077
set -o pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DIR="${XDG_CONFIG_HOME:-$HOME/.config}/insomnia/ai-usage"
CACHE="$DIR/cache"
TREND="$DIR/trend"
mkdir -p "$DIR/codex" "$DIR/claude" "$CACHE" "$TREND" || exit 1
chmod 700 "$DIR" || exit 1
LIVE_TTL=${AI_USAGE_TTL:-30}
SNAPSHOT_TTL=${AI_USAGE_SNAPSHOT_TTL:-240}
LIVE_RETRY=${AI_USAGE_RETRY:-60}
SNAPSHOT_RETRY=${AI_USAGE_SNAPSHOT_RETRY:-900}
ONLY=${INSOMNIA_ONLY:-}
CURRENT="${CODEX_HOME:-$HOME/.codex}/auth.json"
LOCK_WAIT=1
LOCK_STALE=120
CODEX_CLIENT_ID="app_EMoamEEZ73f0CkXaXp7hrann"          # public, from openai/codex source
CLAUDE_CLIENT_ID="9d1c250a-e61b-44d9-88ed-5944d1962f5e" # public, Claude Code's OAuth client
# Return codes keep transport, login, rate limit and service failures apart.
http() {
  local out code
  out=$(curl -q -s --connect-timeout 2 -m 4 -w '\n%{http_code}' "$@") || return 3
  code=${out##*$'\n'}
  case $code in
    2??) printf '%s' "${out%$'\n'*}" ;;
    401) return 2 ;;
    403) return 4 ;;
    429) return 5 ;;
    *) return 6 ;;
  esac
}
# Keep credentials off the command line. Validate the entire set before
# writing anything so malformed login data cannot add curl options.
headers() {
  local h
  for h in "$@"; do
    case "$h" in *[[:cntrl:]]*|*'"'*|*'\'*) return 1 ;; esac
  done
  for h in "$@"; do printf 'header = "%s"\n' "$h"; done
}

# with_lock <name> <cmd...> — run cmd while holding $CACHE/<name>.lock. Two
# runs refreshing the same single-use refresh token at once can get the
# whole token family revoked. A mkdir lock records the owning script's pid,
# so one left by a killed run is taken over (or after LOCK_STALE regardless).
with_lock() (
  lock="$CACHE/$1.lock"; shift
  waited=0
  until mkdir "$lock" 2>/dev/null; do
    owner=$(cat "$lock/pid" 2>/dev/null)
    age=$(( $(date +%s) - $(stat -f %m "$lock" 2>/dev/null || date +%s) ))
    if { [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; } || [ "$age" -ge "$LOCK_STALE" ]; then
      # rename first so two waiters can't both clear it and both get in
      mv "$lock" "$lock.dead.$$" 2>/dev/null && rm -rf "$lock.dead.$$"
      continue
    fi
    [ "$waited" -ge "$LOCK_WAIT" ] && exit 1
    sleep 1; waited=$(( waited + 1 ))
  done
  trap 'rm -rf "$lock"' EXIT
  printf '%s' "$$" > "$lock/pid"
  "$@"
)
cache_put() {
  local tmp
  tmp=$(mktemp "$CACHE/$1.tmp.XXXXXX") || return 1
  cat > "$tmp" && mv "$tmp" "$CACHE/$1.json"
}

age() {
  local m
  m=$(stat -f %m "$1" 2>/dev/null) || { echo 999999999; return; }
  echo $(( $(date +%s) - m ))
}

identity() { printf '%s' "$1:$2" | openssl dgst -sha256 -r | cut -d' ' -f1; }

# Check visibility before doing any provider requests. A missing roster is
# valid on first launch. An unreadable roster must not enable hidden accounts.
is_hidden() {
  local s n flag rest
  [ -e "$DIR/accounts.conf" ] || return 1
  while read -r s n flag rest || [ -n "$s" ]; do
    [ "$s" = "$1" ] && [ "$n" = "$2" ] && [ "$flag" = hidden ] && return 0
  done < "$DIR/accounts.conf"
  return 1
}

codex_call() { # codex_call <access_token> <account_id> — 2 on a 401
  if [ -n "$2" ]; then
    headers "Authorization: Bearer $1" "chatgpt-account-id: $2"
  else
    headers "Authorization: Bearer $1"
  fi | http -K - https://chatgpt.com/backend-api/wham/usage
}

# Applied to `[auth.json, token response]` — the codex CLI's own merge.
CODEX_MERGE='.[1] as $r | .[0]
  | .tokens.access_token = $r.access_token
  | (if $r.refresh_token then .tokens.refresh_token = $r.refresh_token else . end)
  | (if $r.id_token then .tokens.id_token = $r.id_token else . end)
  | .last_refresh = (now | todate)'

# Read a single coherent login and re-check the account before any write.
codex_fetch() {
  local f="$1" expected="$2" login tok rc resp tmp
  login=$(jq -ce --arg id "$expected" 'select(.tokens.account_id == $id)' "$f") || return 7
  tok=$(jq -er '.tokens.access_token // empty' <<< "$login") || return 2
  codex_call "$tok" "$expected" && return 0
  rc=$?
  [ "$rc" = 2 ] && [ "$f" != "$CURRENT" ] || return "$rc"
  [ "$(jq -r '.tokens.account_id // empty' "$CURRENT" 2>/dev/null)" != "$expected" ] || return 7
  jq -e '.tokens.refresh_token // empty' <<< "$login" >/dev/null || return 2
  resp=$(jq -c --arg c "$CODEX_CLIENT_ID" '
      {client_id: $c, grant_type: "refresh_token", refresh_token: .tokens.refresh_token,
        scope: "openid profile email"}' <<< "$login" |
      http -X POST -H 'Content-Type: application/json' --data-binary @- https://auth.openai.com/oauth/token) || return 2
  tok=$(jq -er '.access_token // empty' <<< "$resp") || return 2
  [ "$login" = "$(jq -c . "$f")" ] || return 7
  tmp=$(mktemp "$f.tmp.XXXXXX") || return 1
  printf '%s\n%s' "$login" "$resp" | jq -s "$CODEX_MERGE" > "$tmp" && mv "$tmp" "$f" || return 1
  codex_call "$tok" "$expected"
}

# This optional read must never initiate a token refresh or fail the usage poll.
codex_balance() {
  local tok
  tok=$(jq -er --arg id "$2" '.tokens | select(.account_id == $id) | .access_token // empty' "$1") || return 1
  headers "Authorization: Bearer $tok" "chatgpt-account-id: $2" |
    http -m 4 -K - "https://chatgpt.com/backend-api/accounts/$2/remaining_balance"
}
# Expiration dates are valid only for this identity and this precise total.
with_balance() {
  local f="$1" id="$2" usage="$3" total key b
  key="balance-$(identity codex "$id")"
  total=$(jq -er 'select(.credits.has_credits and .spend_control.individual_limit == null)
    | .credits.balance | tonumber? | select(. > 0)' <<< "$usage")
  if [ -z "$total" ] || [[ ! "$id" =~ ^[a-zA-Z0-9_-]+$ ]]; then printf '%s' "$usage"; return; fi
  if [ -z "$ONLY" ] && [ "$(age "$CACHE/$key.json")" -lt 300 ] &&
    jq -e --arg n "$total" '(.balance|tonumber) == ($n|tonumber)' "$CACHE/$key.json" >/dev/null 2>&1; then
    b=$(cat "$CACHE/$key.json")
  elif [ -n "$ONLY" ] || [ "$(age "$CACHE/$key.failed")" -ge 120 ]; then
    if b=$(codex_balance "$f" "$id") && jq -e '.expiring_balance_details|type == "array"' <<< "$b" >/dev/null 2>&1; then
      cache_put "$key" <<< "$b"
      unlink "$CACHE/$key.failed" 2>/dev/null || true
    else
      touch "$CACHE/$key.failed"
      b=""
    fi
  fi
  if [ -n "$b" ] && jq -e --arg n "$total" '(.balance|tonumber) == ($n|tonumber)' <<< "$b" >/dev/null 2>&1; then
    printf '%s\n%s' "$usage" "$b" | jq -cs '.[0] + {grants:.[1].expiring_balance_details}'
  else
    printf '%s' "$usage"
  fi
}

claude_desktop_account() {
  jq -r '.lastKnownAccountUuid // empty' \
    "$HOME/Library/Application Support/Claude/config.json" 2>/dev/null
}

claude_cli_account() {
  jq -r '.oauthAccount.accountUuid // empty' "$HOME/.claude.json" 2>/dev/null
}

claude_usage_call() { # claude_usage_call <access_token> — 2 on a 401
  headers "Authorization: Bearer $1" "anthropic-beta: oauth-2025-04-20" \
    | http -K - https://api.anthropic.com/api/oauth/usage
}

claude_keychain() {
  security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null
}

# Only captured, inactive CLI logins are eligible for refresh.
claude_refresh() {
  local body
  body=$(printf '{"grant_type":"refresh_token","refresh_token":"%s","client_id":"%s"}' \
    "$1" "$CLAUDE_CLIENT_ID")
  printf '%s' "$body" \
    | http -X POST -H 'Content-Type: application/json' --data-binary @- \
          https://platform.claude.com/v1/oauth/token
}
CLAUDE_MERGE='.[1] as $r | .[0]
  | .claudeAiOauth.accessToken = $r.access_token
  | (if $r.refresh_token then .claudeAiOauth.refreshToken = $r.refresh_token else . end)
  | .claudeAiOauth.expiresAt = ((now + ($r.expires_in // 3600)) * 1000 | floor)'
claude_fetch() {
  local source="$1" expected="$2" login tok rc rt resp tmp
  case "$source" in
    desktop) return 9 ;; # Desktop identity without a matching Claude Code login
    cli)
      [ "$(claude_cli_account)" = "$expected" ] || return 7
      login=$(claude_keychain) || return 2
      [ "$(claude_cli_account)" = "$expected" ] || return 7 ;;
    *) login=$(jq -ce --arg id "$expected" 'select((.account_uuid // .email) == $id)' "$source") || return 7 ;;
  esac
  tok=$(jq -er '.claudeAiOauth.accessToken // empty' <<< "$login") || return 2
  claude_usage_call "$tok" && return 0
  rc=$?
  [ "$rc" = 2 ] && [ "$source" != cli ] || return "$rc"
  [ "$expected" != "$(claude_cli_account)" ] || return 7
  rt=$(jq -er '.claudeAiOauth.refreshToken // empty' <<< "$login") || return 2
  resp=$(claude_refresh "$rt") || return 2
  tok=$(jq -er '.access_token // empty' <<< "$resp") || return 2
  [ "$login" = "$(jq -c . "$source")" ] || return 7
  tmp=$(mktemp "$source.tmp.XXXXXX") || return 1
  printf '%s\n%s' "$login" "$resp" | jq -s "$CLAUDE_MERGE" > "$tmp" && mv "$tmp" "$source" || return 1
  claude_usage_call "$tok"
}

copilot_fetch() { # copilot_fetch <gh username>
  local tok
  tok=$(gh auth token --user "$1" 2>/dev/null)
  [ -n "$tok" ] || return 1
  headers "Authorization: Bearer $tok" "User-Agent: GitHubCopilotChat/0.26" \
    | http -K - https://api.github.com/copilot_internal/user
}

# copilot_accounts — "<login> <active>" for each working github.com login.
# Newer gh has `auth status --json hosts`; older ones only print prose, so
# scrape that as a fallback.
copilot_accounts() {
  local json
  if json=$(gh auth status --json hosts 2>/dev/null) \
    && printf '%s' "$json" | jq -e '.hosts | type == "object"' >/dev/null 2>&1; then
    printf '%s' "$json" \
      | jq -r '.hosts["github.com"][]? | select(.state == "success") | "\(.login) \(.active)"'
  else
    gh auth status 2>&1 \
      | awk '/Logged in to github.com account/ {u=$7} /Active account:/ {if (u != "") print u, $NF; u=""}'
  fi
}
# Each job owns one identity-keyed cache entry, regardless of display name.
refresh_one() {
  local service=$1 name=$2 id=$3 source=$4 key=$5 data rc=0
  case $service in
    codex) data=$(codex_fetch "$source" "$id") || rc=$? ;;
    claude) data=$(claude_fetch "$source" "$id") || rc=$? ;;
    copilot) data=$(copilot_fetch "$name") || rc=$? ;;
  esac
  if [ "$rc" = 0 ] && ! jq -e 'type=="object" and (has("error")|not)' <<< "$data" >/dev/null 2>&1; then rc=6; fi
  if [ "$service" = codex ] && [ "$rc" = 0 ] &&
    ! jq -e --arg id "$id" '.account_id == $id' <<< "$data" >/dev/null; then rc=7; fi
  if [ "$rc" = 0 ] && cache_put "$key" <<< "$data"; then
    unlink "$CACHE/$key.failed" 2>/dev/null || true
  else
    [ "$rc" != 0 ] || rc=1
    echo "$rc" > "$CACHE/$key.failed"
  fi
}

sample() {
  local svc=$1 name=$2 id=$3 source=$4 key=$5 active=$6 ttl=$SNAPSHOT_TTL retry=$SNAPSHOT_RETRY
  local data='{}' observed=null issue="" stale=false offline=false rc="" legacy
  if [ "$active" = true ]; then ttl=$LIVE_TTL; retry=$LIVE_RETRY; fi
  if [ "$svc" = claude ] && [ "$source" != cli ]; then retry=$SNAPSHOT_RETRY; fi
  if [ "$svc" = copilot ]; then ttl=600; fi
  if [ "$source" = offline ]; then
    offline=true
  else
    # Migrate a legacy cache only if it proves which account it belongs to.
    legacy="$CACHE/codex-$name.json"
    if [ "$svc" = codex ] && [ ! -e "$CACHE/$key.json" ] && [ -f "$legacy" ] &&
      jq -e --arg id "$id" '.account_id==$id' "$legacy" >/dev/null 2>&1; then
      cp -p "$legacy" "$CACHE/$key.tmp.$$" && chmod 600 "$CACHE/$key.tmp.$$" && mv "$CACHE/$key.tmp.$$" "$CACHE/$key.json"
    fi
    if [ -n "$ONLY" ] || { [ "$(age "$CACHE/$key.json")" -ge "$ttl" ] && [ "$(age "$CACHE/$key.failed")" -ge "$retry" ]; }; then
      with_lock "$key" with_lock "slot-$svc-$name" refresh_one "$svc" "$name" "$id" "$source" "$key" || rc=8
    fi
    if [ -f "$CACHE/$key.failed" ]; then rc=$(cat "$CACHE/$key.failed"); fi
    if [ -f "$CACHE/$key.json" ]; then
      observed=$(stat -f %m "$CACHE/$key.json")
      data=$(jq -ce 'select(type=="object")' "$CACHE/$key.json" 2>/dev/null) || { data='{}'; rc=6; }
      if [ "$svc" = codex ]; then
        if ! jq -e --arg id "$id" '.account_id==$id' <<< "$data" >/dev/null; then
          data='{}'; rc=7
        elif [ -z "$rc" ]; then
          data=$(with_balance "$source" "$id" "$data")
        fi
      fi
      if [ -n "$rc" ] || [ "$(age "$CACHE/$key.json")" -ge 900 ]; then stale=true; fi
    fi
    case $rc in
      "") ;;
      2) issue="sign-in needed" ;;
      3) issue="network unavailable" ;;
      4) issue="access denied" ;;
      5) issue="rate limited" ;;
      6) issue="provider unavailable" ;;
      7) issue="account changed" ;;
      8) issue="refresh in progress" ;;
      9) issue="connect this account in Claude Code" ;;
      *) issue="refresh failed" ;;
    esac
  fi
  jq -c --arg id "$key" --arg service "$svc" --arg name "$name" --arg issue "$issue" \
    --argjson observed "$observed" --argjson active "$active" --argjson stale "$stale" --argjson offline "$offline" \
    '{id:$id, service:$service, name:$name, active:$active, observed:$observed, issue:$issue,
      stale:$stale, offline:$offline, data:.}' <<< "$data"
}

queue() {
  local svc=$1 name=$2 id=$3 source=$4 active=$5 key
  [ -n "$id" ] && [ -n "$name" ] || return 0
  [[ "$name" != */* && "$name" != *"|"* && "$name" != *[[:space:]]* ]] || return 0
  listed="$listed $svc:$name"
  is_hidden "$svc" "$name" && return 0
  key=$(identity "$svc" "$id") || return 1
  [[ "$key" =~ ^[0-9a-f]{64}$ ]] || return 1
  [ -z "$ONLY" ] || [ "$key" = "$ONLY" ] || return 0
  case " $queued " in *" $key "*) return 0;; esac
  queued="$queued $key"
  sample "$svc" "$name" "$id" "$source" "$key" "$active" > "$part/$key" &
  jobs="$jobs $!"
}

codex_accounts() {
  local id current f name seen="" payload
  current=$(jq -r '.tokens.account_id // empty' "$CURRENT" 2>/dev/null)
  for f in "$DIR"/codex/*.json; do
    [ -f "$f" ] || continue
    id=$(jq -r '.tokens.account_id // empty' "$f")
    name=$(basename "$f" .json)
    if [ -n "$current" ] && [ "$id" = "$current" ]; then
      seen=1
      queue codex "$name" "$id" "$CURRENT" true
    else
      queue codex "$name" "$id" "$f" false
    fi
  done
  if [ -n "$current" ] && [ -z "$seen" ]; then
    # Resolve the label locally, including on first launch. Never probe a
    # hidden account just to discover its email.
    payload=$(jq -r '.tokens.id_token // empty' "$CURRENT" | cut -d. -f2 | tr '_-' '/+')
    case $(( ${#payload} % 4 )) in 2) payload="$payload==";; 3) payload="$payload=";; esac
    name=$(printf '%s' "$payload" | base64 -D 2>/dev/null | jq -r '.email // "" | split("@")[0]')
    if [ -z "$name" ]; then
      # Without a local label there is no way to rule out a hidden login.
      if grep -Eq '^[[:space:]]*codex[[:space:]]+[^[:space:]]+[[:space:]]+hidden' "$DIR/accounts.conf" 2>/dev/null; then return 0; fi
      name=current
    fi
    queue codex "$name" "$current" "$CURRENT" true
  fi
}

claude_accounts() {
  local cli desk email f id name seen="" em
  cli=$(claude_cli_account)
  desk=$(claude_desktop_account)
  email=$(jq -r '.oauthAccount.emailAddress // empty' "$HOME/.claude.json" 2>/dev/null)
  for f in "$DIR"/claude/*.json; do
    [ -f "$f" ] || continue
    name=$(basename "$f" .json)
    id=$(jq -r '.account_uuid // empty' "$f")
    em=$(jq -r '.email // empty' "$f")
    if [ -z "$id" ] && [ -n "$email" ] && [ "$em" = "$email" ]; then id=$cli; fi
    seen="$seen $id"
    if [ -n "$cli" ] && [ "$id" = "$cli" ]; then
      queue claude "$name" "$id" cli true
    elif [ -n "$desk" ] && [ "$id" = "$desk" ]; then
      queue claude "$name" "$id" "$f" true
    else
      queue claude "$name" "${id:-$em}" "$f" false
    fi
  done
  name=${email%%@*}
  case " $seen " in *" $cli "*) ;; *) queue claude "${name:-current}" "$cli" cli true;; esac
  if [ -n "$desk" ] && [ "$desk" != "$cli" ]; then
    case " $seen " in *" $desk "*) ;; *) queue claude desktop "$desk" desktop true;; esac
  fi
}

collect() (
  local part svc s n flag extra pid key user active queued="" listed="" jobs="" failed=0
  part=$(mktemp -d "${TMPDIR:-/tmp}/insomnia-usage.XXXXXX") || exit 1
  trap 'rm -rf "$part"' EXIT
  if [ -e "$DIR/accounts.conf" ] && ! iconv -f UTF-8 -t UTF-8 "$DIR/accounts.conf" >/dev/null; then
    echo 'Cannot read accounts.conf' >&2; exit 1
  fi
  for svc in claude codex copilot; do
    [ "$1" = all ] || [ "$1" = "$svc" ] || continue
    case "$svc" in
      claude) claude_accounts ;;
      codex) codex_accounts ;;
      copilot)
        while read -r user active; do
          [ -n "$user" ] || continue
          queue copilot "$user" "$user" github "$active"
        done <<< "$(copilot_accounts)" ;;
    esac
    if [ -f "$DIR/accounts.conf" ]; then
      while read -r s n flag extra || [ -n "$s" ]; do
        [ "$s" = "$svc" ] && [ "$flag" != hidden ] || continue
        case " $listed " in *" $svc:$n "*) ;; *) queue "$svc" "$n" "offline:$n" offline false;; esac
      done < "$DIR/accounts.conf"
    fi
  done
  for pid in $jobs; do wait "$pid" || failed=1; done
  for key in $queued; do cat "$part/$key"; done
  exit "$failed"
)

save_capture() {
  local svc=$1 name=$2 tmp id
  tmp=$(mktemp "$DIR/$svc/$name.tmp.XXXXXX") || return 1
  trap 'unlink "$tmp" 2>/dev/null || true' RETURN
  if [ "$svc" = codex ]; then
    jq -e 'select(.tokens.account_id and .tokens.access_token)' "$CURRENT" > "$tmp" || return 1
  else
    id=$(claude_cli_account)
    [ -n "$id" ] || return 1
    claude_keychain | jq -e --arg id "$id" --slurpfile conf "$HOME/.claude.json" '
      select(.claudeAiOauth.accessToken and $conf[0].oauthAccount.accountUuid == $id)
      + {account_uuid:$id,email:$conf[0].oauthAccount.emailAddress,organization_uuid:$conf[0].oauthAccount.organizationUuid}' > "$tmp" || return 1
    [ "$(claude_cli_account)" = "$id" ] || return 1
  fi
  mv "$tmp" "$DIR/$svc/$name.json" || return 1
  if [ "$svc" = codex ]; then id=$(jq -r .tokens.account_id "$DIR/$svc/$name.json"); fi
  unlink "$CACHE/$(identity "$svc" "$id").failed" 2>/dev/null || true
  echo "captured $svc login as '$name'"
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0
case ${1:-} in
  all|codex|claude|copilot)
    tool="$ROOT/usage-card"
    [ -x "$tool" ] || tool="$ROOT/../dist/usage-card"
    [ -x "$tool" ] || { echo "Missing usage-card. Run make setup." >&2; exit 1; }
    collect "$1" | INSOMNIA_TREND="$TREND" "$tool" "$1" ;;
  capture)
    [[ "$2" = codex || "$2" = claude ]] && [[ "$3" =~ ^[a-zA-Z0-9_-][a-zA-Z0-9._-]*$ ]] || { echo "Invalid service or account name" >&2; exit 1; }
    with_lock "slot-$2-$3" save_capture "$2" "$3" || { echo "Could not capture login" >&2; exit 1; } ;;
  *) echo "usage: ai-usage.sh <all|codex|claude|copilot|capture>" >&2; exit 1 ;;
esac
