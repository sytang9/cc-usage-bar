#!/usr/bin/env bash
# Test harness for the read-only Codex row in `ccswitch usage`.
#
# Same conventions as ccswitch_usage_test.sh: plain bash, sandboxed HOME and
# CODEX_HOME under mktemp -d, and a fake `curl` early on PATH. The stub answers
# the Codex endpoint from files a case writes first, answers the Claude usage
# endpoint with a fixed 200, and counts every call so a case can prove a
# request was (or was not) made. No real credentials, no network.
set -uo pipefail
export CCSWITCH_AGY=""  # never run this machine's Antigravity CLI

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TARGET="$REPO_DIR/ccswitch"
REAL_FIXTURE="$SCRIPT_DIR/fixtures/codex_wham_weekly_only.json"

FAIL_COUNT=0
PASS_COUNT=0

# Every byte of output, every cache file and every curl argv across the suite,
# so the security case can scan all of them for the planted secrets at once.
ALL_OUTPUT_LOG="$(mktemp "${TMPDIR:-/tmp}/ccswitch-codex-test-out.XXXXXX")"
ALL_CACHE_LOG="$(mktemp "${TMPDIR:-/tmp}/ccswitch-codex-test-cache.XXXXXX")"
ALL_ARGV_LOG="$(mktemp "${TMPDIR:-/tmp}/ccswitch-codex-test-argv.XXXXXX")"
STUB_BIN="$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-codex-test-stubbin.XXXXXX")"

CODEX_ACCOUNT_SECRET="CODEX_ACCT_SECRET_0001"
CODEX_SUB_SECRET="CODEX_SUB_SECRET_0002"
# Every Codex access token a case builds is recorded here for the leak scan.
CODEX_TOKENS=()

pass() {
  echo "PASS: $1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  echo "FAIL: $1"
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

write_curl_stub() {
  cat >"$STUB_BIN/curl" <<'STUB'
#!/usr/bin/env bash
# Fake curl. Follows ccswitch's --config indirection to read the headers, so it
# sees the same request a real server would without the token touching argv.
set -uo pipefail
: "${CURL_STUB_DIR:?CURL_STUB_DIR must be set for the curl stub}"
url="" config_file="" prev=""
for a in "$@"; do
  [[ "$prev" == "--config" ]] && config_file="$a"
  case "$a" in http*) url="$a" ;; esac
  prev="$a"
done
mkdir -p "$CURL_STUB_DIR/calls"
printf '%q ' "$0" "$@" >>"$CURL_STUB_DIR/calls/argv.log"
printf '\n' >>"$CURL_STUB_DIR/calls/argv.log"

if [[ "$url" == "https://chatgpt.com/backend-api/wham/usage" ]]; then
  echo x >>"$CURL_STUB_DIR/calls/wham_count"
  # Record whether each required header arrived with the expected value,
  # never the value itself.
  grep -qF "Authorization: Bearer $(cat "$CURL_STUB_DIR/expect_token" 2>/dev/null)\"" "$config_file" \
    && echo auth_ok >>"$CURL_STUB_DIR/calls/headers"
  grep -qF "ChatGPT-Account-Id: $(cat "$CURL_STUB_DIR/expect_account" 2>/dev/null)\"" "$config_file" \
    && echo account_ok >>"$CURL_STUB_DIR/calls/headers"
  grep -q 'User-Agent: codex_cli_rs/' "$config_file" \
    && echo ua_ok >>"$CURL_STUB_DIR/calls/headers"
  grep -qE '^max-time = [0-9]+$' "$config_file" \
    && echo maxtime_ok >>"$CURL_STUB_DIR/calls/headers"
  status="$(cat "$CURL_STUB_DIR/wham.status" 2>/dev/null)"
  body="$(cat "$CURL_STUB_DIR/wham.body" 2>/dev/null)"
  [[ -z "$body" ]] && body='{}'
  printf '%s\n%s' "$body" "${status:-500}"
elif [[ "$url" == *"/api/oauth/usage" ]]; then
  grep -qE '^max-time = [0-9]+$' "$config_file" && echo claude_maxtime_ok >>"$CURL_STUB_DIR/calls/headers"
  echo x >>"$CURL_STUB_DIR/calls/claude_count"
  cat "$CURL_STUB_DIR/claude.body"
  printf '\n200'
else
  echo x >>"$CURL_STUB_DIR/calls/other_count"
  printf '{}\n500'
fi
STUB
  # ccswitch must never run Codex itself (that could refresh, and so rotate, its token).
  cat >"$STUB_BIN/codex" <<'STUB'
#!/usr/bin/env bash
echo x >>"$CURL_STUB_DIR/calls/codex_count"
echo "STUB: codex was run" >&2
exit 97
STUB
  chmod +x "$STUB_BIN/curl" "$STUB_BIN/codex"
}

# new_env -> a sandbox dir holding home/, codex/ and ctl/ (stub control).
new_env() {
  local env
  env="$(mktemp -d "${TMPDIR:-/tmp}/ccswitch-codex-test-env.XXXXXX")"
  mkdir -p "$env/home" "$env/codex" "$env/ctl/calls"
  : >"$env/ctl/calls/wham_count"
  : >"$env/ctl/calls/claude_count"
  : >"$env/ctl/calls/other_count"
  : >"$env/ctl/calls/headers"
  echo "$env"
}

# b64url <text> -> unpadded base64url, the JWT segment encoding.
b64url() {
  printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='
}

# make_jwt <exp_epoch> -> an unsigned JWT-shaped string carrying that exp.
make_jwt() {
  local header payload
  header="$(b64url '{"alg":"none","typ":"JWT"}')"
  payload="$(b64url "$(jq -cn --argjson exp "$1" --arg sub "$CODEX_SUB_SECRET" '{exp: $exp, sub: $sub}')")"
  printf '%s.%s.SIG_%s' "$header" "$payload" "$1"
}

# setup_claude <env> <five_pct> <week_pct>: one saved, active Claude account
# whose usage GET answers 200, so the table renders exactly as it does today.
setup_claude() {
  local env="$1" five="$2" week="$3" exp_ms reset_iso
  exp_ms=$(( ($(date +%s) + 3600) * 1000 ))
  mkdir -p "$env/home/.claude/accounts/work"
  jq -cn --argjson exp "$exp_ms" \
    '{claudeAiOauth: {accessToken: "TOK_CLAUDE_WORK", refreshToken: "REFRESH_CLAUDE_WORK", expiresAt: $exp}}' \
    >"$env/home/.claude/.credentials.json"
  cp "$env/home/.claude/.credentials.json" "$env/home/.claude/accounts/work/credentials.json"
  jq -cn '{oauthAccount: {accountUuid: "UUID_WORK"}}' >"$env/home/.claude.json"
  jq -cn '{accountUuid: "UUID_WORK"}' >"$env/home/.claude/accounts/work/oauthAccount.json"
  chmod 700 "$env/home/.claude/accounts/work"
  chmod 600 "$env/home/.claude/.credentials.json" "$env/home/.claude/accounts/work/"*.json
  # Mid-bucket reset (10 days + 30 min renders "10d 0h" for the next 30 min),
  # so runs compared byte for byte in case6 cannot straddle a countdown tick.
  reset_iso="$(date -u -d "@$(( $(date +%s) + 865800 ))" +"%Y-%m-%dT%H:%M:%S.000000+00:00")"
  jq -cn --argjson f "$five" --argjson w "$week" --arg r "$reset_iso" \
    '{five_hour: {utilization: $f, resets_at: $r}, seven_day: {utilization: $w, resets_at: $r}}' \
    >"$env/ctl/claude.body"
}

# write_codex_auth <env> <auth_mode> <exp_epoch>: a Codex CLI auth.json.
write_codex_auth() {
  local env="$1" mode="$2" exp="$3" token
  token="$(make_jwt "$exp")"
  CODEX_TOKENS+=("$token")
  printf '%s' "$token" >"$env/ctl/expect_token"
  printf '%s' "$CODEX_ACCOUNT_SECRET" >"$env/ctl/expect_account"
  jq -cn --arg mode "$mode" --arg at "$token" --arg acct "$CODEX_ACCOUNT_SECRET" \
    '{auth_mode: $mode, OPENAI_API_KEY: null, last_refresh: "2026-10-01T00:00:00Z",
      tokens: {access_token: $at, account_id: $acct, id_token: "ID_TOKEN_X", refresh_token: "CODEX_REFRESH_SECRET"}}' \
    >"$env/codex/auth.json"
  chmod 600 "$env/codex/auth.json"
}

set_wham() {
  local env="$1" status="$2" body="$3"
  printf '%s' "$status" >"$env/ctl/wham.status"
  printf '%s' "$body" >"$env/ctl/wham.body"
}

future() { echo $(( $(date +%s) + $1 )); }

# window <used_pct> <window_seconds> <reset_at> -> one rate_limit window object.
window() {
  jq -cn --argjson u "$1" --argjson w "$2" --argjson r "$3" \
    '{used_percent: $u, limit_window_seconds: $w, reset_after_seconds: 100, reset_at: $r}'
}

# wham_body <primary_json|null> <secondary_json|null>
wham_body() {
  jq -cn --argjson p "$1" --argjson s "$2" \
    '{plan_type: "plus", rate_limit: {allowed: true, limit_reached: false, primary_window: $p, secondary_window: $s}}'
}

# run_cc <env> <codex_home_mode: set|unset> <stdin> <args...>
# "unset" leaves CODEX_HOME out of the environment, so ccswitch falls back to
# $HOME/.codex -- the sandbox home, which has none.
run_cc() {
  local env="$1" codex_mode="$2" stdin_text="$3"
  shift 3
  local -a extra_env=(-u CODEX_HOME)
  [[ "$codex_mode" == "set" ]] && extra_env=(CODEX_HOME="$env/codex")
  local auth_before
  auth_before="$(sha256sum "$env/codex/auth.json" 2>/dev/null)"
  OUT="$(env "${extra_env[@]}" PATH="$STUB_BIN:$PATH" HOME="$env/home" CURL_STUB_DIR="$env/ctl" \
    CCSWITCH_REFRESH_CMD=/bin/false bash "$TARGET" usage "$@" <<<"$stdin_text" 2>&1)"
  EXIT_CODE=$?
  printf '%s\n' "$OUT" >>"$ALL_OUTPUT_LOG"
  cat "$env/ctl/calls/argv.log" >>"$ALL_ARGV_LOG" 2>/dev/null || true
  cat "$env/codex/.usage-cache" >>"$ALL_CACHE_LOG" 2>/dev/null || true
  PLAIN="$(printf '%s' "$OUT" | sed 's/\x1b\[[0-9;]*m//g')"
  # True for every case: auth.json is only read, and the codex binary never runs.
  [[ "$(sha256sum "$env/codex/auth.json" 2>/dev/null)" == "$auth_before" ]] || fail "run_cc: auth.json changed"
  [[ ! -e "$env/ctl/calls/codex_count" ]] || fail "run_cc: the codex binary was run"
}

count() { wc -l <"$1/ctl/calls/$2" | tr -d '[:space:]'; }
cache_get() { jq -c "$2" "$1/codex/.usage-cache" 2>/dev/null; }
codex_line() { printf '%s\n' "$PLAIN" | grep -E '^  codex ' ; }

# --- Case 1: the real endpoint response (weekly window only, in primary) ----
case1_weekly_only_real_fixture() {
  local env keys mode
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  set_wham "$env" 200 "$(cat "$REAL_FIXTURE")"
  run_cc "$env" set "" --no-switch

  keys="$(jq -c 'keys' "$env/codex/.usage-cache" 2>/dev/null)"
  mode="$(stat -c '%a' "$env/codex/.usage-cache" 2>/dev/null)"
  if [[ "$EXIT_CODE" -eq 0 ]] \
    && [[ "$(cache_get "$env" .seven_day_pct)" == "0" ]] \
    && [[ "$(cache_get "$env" .five_hour_pct)" == "null" ]] \
    && [[ "$(cache_get "$env" .seven_day_reset_epoch)" == "1791885739" ]] \
    && [[ "$(cache_get "$env" .five_hour_reset_epoch)" == "null" ]] \
    && [[ "$(cache_get "$env" .rate_limited_until)" == "null" ]] \
    && [[ "$(cache_get "$env" .plan_type)" == '"prolite"' ]] \
    && [[ "$(cache_get "$env" '.fetched_at | type')" == '"number"' ]] \
    && [[ "$keys" == '["fetched_at","five_hour_pct","five_hour_reset_epoch","plan_type","rate_limited_until","seven_day_pct","seven_day_reset_epoch"]' ]] \
    && [[ "$mode" == "600" ]] \
    && [[ "$(printf '%s\n' "$PLAIN" | tail -n1)" == "  codex "* ]] \
    && codex_line | grep -qE '^  codex +— +·+ +0% ' \
    && [[ "$(count "$env" wham_count)" == "1" ]]; then
    pass "case1 weekly-only real fixture -> seven_day_pct 0, five_hour null, codex row last"
  else
    fail "case1 weekly-only real fixture (exit=$EXIT_CODE keys=$keys mode=$mode cache=$(cat "$env/codex/.usage-cache" 2>/dev/null))"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 2: windows map by length, not by slot name ------------------------
case2_swapped_slots() {
  local env r5 r7
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  r5="$(future 7200)"; r7="$(future 300000)"
  # Weekly in primary, 5-hour in secondary: the reverse of the old layout.
  set_wham "$env" 200 "$(wham_body "$(window 7 604800 "$r7")" "$(window 42 18000 "$r5")")"
  run_cc "$env" set "" --no-switch

  if [[ "$(cache_get "$env" .five_hour_pct)" == "42" ]] \
    && [[ "$(cache_get "$env" .seven_day_pct)" == "7" ]] \
    && [[ "$(cache_get "$env" .five_hour_reset_epoch)" == "$r5" ]] \
    && [[ "$(cache_get "$env" .seven_day_reset_epoch)" == "$r7" ]] \
    && codex_line | grep -qE ' 42% .* 7% '; then
    pass "case2 swapped primary/secondary slots map by limit_window_seconds"
  else
    fail "case2 swapped slots (cache=$(cat "$env/codex/.usage-cache" 2>/dev/null))"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 2b: an unknown window length is ignored ---------------------------
case2b_unknown_window_ignored() {
  local env r7
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  r7="$(future 300000)"
  set_wham "$env" 200 "$(wham_body "$(window 55 86400 "$r7")" "$(window 9 604800 "$r7")")"
  run_cc "$env" set "" --no-switch

  if [[ "$(cache_get "$env" .five_hour_pct)" == "null" ]] \
    && [[ "$(cache_get "$env" .seven_day_pct)" == "9" ]]; then
    pass "case2b a window of unknown length is ignored"
  else
    fail "case2b unknown window (cache=$(cat "$env/codex/.usage-cache" 2>/dev/null))"
  fi
  rm -rf "$env"
}

# --- Case 3: 429 sets rate_limited_until and keeps the last good numbers ----
case3_rate_limited() {
  local env now rl
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  now="$(date +%s)"
  # A stale (past-TTL) good cache, so the run has a reason to call the endpoint.
  jq -cn --argjson fa "$((now - 5000))" \
    '{fetched_at: $fa, five_hour_pct: 31, seven_day_pct: 12, five_hour_reset_epoch: null, seven_day_reset_epoch: null, rate_limited_until: null, plan_type: "plus"}' \
    >"$env/codex/.usage-cache"
  set_wham "$env" 429 '{"error":"rate limited"}'
  run_cc "$env" set "" --no-switch
  rl="$(cache_get "$env" .rate_limited_until)"

  # A second run inside the backoff window must not call the endpoint again.
  run_cc "$env" set "" --no-switch --refresh

  if [[ "$rl" =~ ^[0-9]+$ ]] && (( rl > now )) \
    && [[ "$(cache_get "$env" .five_hour_pct)" == "31" ]] \
    && [[ "$(cache_get "$env" .fetched_at)" == "$((now - 5000))" ]] \
    && codex_line | grep -qE ' 31% .* 12% ' \
    && [[ "$(count "$env" wham_count)" == "1" ]] \
    && [[ "$EXIT_CODE" -eq 0 ]]; then
    pass "case3 429 sets rate_limited_until, keeps cached numbers, honors backoff"
  else
    fail "case3 429 (rl=$rl calls=$(count "$env" wham_count) cache=$(cat "$env/codex/.usage-cache" 2>/dev/null))"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 3b: 429 with no prior cache still records the backoff -------------
case3b_rate_limited_no_cache() {
  local env rl
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  set_wham "$env" 429 '{}'
  run_cc "$env" set "" --no-switch
  rl="$(cache_get "$env" .rate_limited_until)"

  if [[ "$rl" =~ ^[0-9]+$ ]] \
    && [[ "$(cache_get "$env" '.fetched_at | type')" == '"number"' ]] \
    && [[ "$(cache_get "$env" .seven_day_pct)" == "null" ]] \
    && codex_line | grep -q 'rate-limited'; then
    pass "case3b 429 with no prior cache records rate_limited_until and shows rate-limited"
  else
    fail "case3b 429 no cache (cache=$(cat "$env/codex/.usage-cache" 2>/dev/null))"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 4: 401 never overwrites the cache and never refreshes --------------
case4_unauthorized_keeps_cache() {
  local env before after auth_before auth_after
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  jq -cn '{fetched_at: 1000, five_hour_pct: 5, seven_day_pct: 6, five_hour_reset_epoch: null, seven_day_reset_epoch: null, rate_limited_until: null, plan_type: "plus"}' \
    >"$env/codex/.usage-cache"
  before="$(cat "$env/codex/.usage-cache")"
  auth_before="$(sha256sum <"$env/codex/auth.json")"
  set_wham "$env" 401 '{"error":"unauthorized"}'
  run_cc "$env" set "" --no-switch
  after="$(cat "$env/codex/.usage-cache")"
  auth_after="$(sha256sum <"$env/codex/auth.json")"

  if [[ "$before" == "$after" ]] && [[ "$auth_before" == "$auth_after" ]] \
    && codex_line | grep -q 'expired' \
    && [[ "$(count "$env" other_count)" == "0" ]] \
    && [[ "$EXIT_CODE" -eq 0 ]]; then
    pass "case4 401 leaves cache and auth.json untouched, row shows expired"
  else
    fail "case4 401 (after=$after other=$(count "$env" other_count))"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 5: an expired JWT never reaches the network ------------------------
case5_expired_jwt_no_call() {
  local env
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(( $(date +%s) - 100 ))"
  set_wham "$env" 200 "$(cat "$REAL_FIXTURE")"
  run_cc "$env" set "" --no-switch

  if [[ "$(count "$env" wham_count)" == "0" ]] \
    && [[ "$(count "$env" other_count)" == "0" ]] \
    && [[ ! -e "$env/codex/.usage-cache" ]] \
    && codex_line | grep -q 'expired' \
    && [[ "$EXIT_CODE" -eq 0 ]]; then
    pass "case5 expired JWT -> no curl call, no cache, row shows expired"
  else
    fail "case5 expired JWT (wham=$(count "$env" wham_count))"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 6: no auth.json / API-key mode -> no row, unchanged behavior --------
case6_no_codex_auth_unchanged() {
  local env base_out base_exit apikey_out apikey_exit
  env="$(new_env)"
  setup_claude "$env" 10 20

  # Baseline: CODEX_HOME unset and no ~/.codex at all.
  run_cc "$env" unset "" --no-switch
  base_out="$PLAIN"; base_exit="$EXIT_CODE"

  # CODEX_HOME set but empty dir (no auth.json).
  run_cc "$env" set "" --no-switch
  local empty_out="$PLAIN" empty_exit="$EXIT_CODE"

  # API-key mode auth.json.
  write_codex_auth "$env" apikey "$(future 864000)"
  set_wham "$env" 200 "$(cat "$REAL_FIXTURE")"
  run_cc "$env" set "" --no-switch
  apikey_out="$PLAIN"; apikey_exit="$EXIT_CODE"

  if [[ "$base_exit" -eq 0 ]] && [[ "$empty_exit" -eq 0 ]] && [[ "$apikey_exit" -eq 0 ]] \
    && [[ "$base_out" == "$empty_out" ]] && [[ "$base_out" == "$apikey_out" ]] \
    && ! printf '%s' "$base_out" | grep -q 'codex' \
    && printf '%s' "$base_out" | grep -q 'work' \
    && [[ "$(count "$env" wham_count)" == "0" ]] \
    && [[ ! -e "$env/codex/.usage-cache" ]] \
    && [[ ! -e "$env/home/.codex" ]]; then
    pass "case6 no auth.json / api-key mode -> no codex row, output and exit unchanged"
  else
    fail "case6 no codex auth (wham=$(count "$env" wham_count))"
    printf '%s\n---\n%s\n---\n%s\n' "$base_out" "$empty_out" "$apikey_out"
  fi
  rm -rf "$env"
}

# --- Case 7: headers arrive, via the config file only -------------------------
case7_headers_via_config() {
  local env headers
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  set_wham "$env" 200 "$(cat "$REAL_FIXTURE")"
  run_cc "$env" set "" --no-switch
  headers="$(sort "$env/ctl/calls/headers" | tr '\n' ' ')"

  if [[ "$headers" == "account_ok auth_ok claude_maxtime_ok maxtime_ok ua_ok " ]]; then
    pass "case7 Authorization, ChatGPT-Account-Id, User-Agent and a max-time sent; the Claude GET has a max-time too"
  else
    fail "case7 headers (got: $headers)"
  fi
  rm -rf "$env"
}

# --- Case 8: TTL cache, headroom and the switch prompt ignore codex ----------
case8_cache_headroom_switch() {
  local env creds_before creds_after r5
  env="$(new_env)"
  # The Claude account is nearly full; codex is idle. Codex is never marked as
  # the next account (it is not a switch target); the only Claude account is
  # the active one, so nothing is marked.
  setup_claude "$env" 90 95
  write_codex_auth "$env" chatgpt "$(future 864000)"
  r5="$(future 7200)"
  set_wham "$env" 200 "$(wham_body "$(window 0 18000 "$r5")" "$(window 0 604800 "$r5")")"
  run_cc "$env" set "" --no-switch
  run_cc "$env" set "" --no-switch
  local after_two
  after_two="$(count "$env" wham_count)"
  local headroom_line
  headroom_line="$(printf '%s\n' "$PLAIN" | grep '<- resets soonest')"

  creds_before="$(sha256sum <"$env/home/.claude/.credentials.json")"
  run_cc "$env" set "codex" --refresh
  creds_after="$(sha256sum <"$env/home/.claude/.credentials.json")"

  if [[ "$after_two" == "1" ]] \
    && [[ "$(count "$env" wham_count)" == "2" ]] \
    && [[ "$headroom_line" != *"codex"* ]] \
    && printf '%s' "$PLAIN" | grep -q "no saved account named 'codex'" \
    && [[ "$creds_before" == "$creds_after" ]] \
    && [[ ! -d "$env/home/.claude/accounts/codex" ]]; then
    pass "case8 TTL cache reused, --refresh re-polls, codex never headroom or switch target"
  else
    fail "case8 (after_two=$after_two total=$(count "$env" wham_count) headroom='$headroom_line')"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 9: a non-JSON 200 or a 500 leaves a dash row and the cache alone ----
case9_bad_response_dash() {
  local env
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  set_wham "$env" 200 'not json'
  run_cc "$env" set "" --no-switch
  local garbage_line
  garbage_line="$(codex_line)"
  set_wham "$env" 500 '{}'
  run_cc "$env" set "" --no-switch

  if [[ ! -e "$env/codex/.usage-cache" ]] \
    && [[ "$garbage_line" =~ ^\ \ codex\ +—\ +—\  ]] \
    && codex_line | grep -qE '^  codex +— +— ' \
    && [[ "$EXIT_CODE" -eq 0 ]]; then
    pass "case9 unparseable 200 / 500 -> dash row, no cache write"
  else
    fail "case9 bad response"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 11: a 403 is not an expired login (Cloudflare, UA, account) -------
case11_forbidden_is_not_expired() {
  local env before after
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  jq -cn '{fetched_at: 1000, five_hour_pct: 5, seven_day_pct: 6, five_hour_reset_epoch: null, seven_day_reset_epoch: null, rate_limited_until: null, plan_type: "plus"}' \
    >"$env/codex/.usage-cache"
  before="$(cat "$env/codex/.usage-cache")"
  set_wham "$env" 403 '<html>Just a moment...</html>'
  run_cc "$env" set "" --no-switch
  after="$(cat "$env/codex/.usage-cache")"

  if [[ "$before" == "$after" ]] \
    && ! codex_line | grep -q 'expired' \
    && codex_line | grep -qE '^  codex +— +— ' \
    && [[ "$EXIT_CODE" -eq 0 ]]; then
    pass "case11 403 -> dash row, not expired, cache untouched"
  else
    fail "case11 403 (after=$after)"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 12: a 200 with no known window is schema drift, not a success ------
case12_no_known_window_not_cached() {
  local env r
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  r="$(future 7200)"
  set_wham "$env" 200 "$(wham_body "$(window 42 18060 "$r")" "$(window 7 604860 "$r")")"
  run_cc "$env" set "" --no-switch

  if [[ ! -e "$env/codex/.usage-cache" ]] \
    && codex_line | grep -qE '^  codex +— +— ' \
    && [[ "$EXIT_CODE" -eq 0 ]]; then
    pass "case12 200 with no known window -> dash row, not cached as a success"
  else
    fail "case12 no known window (cache=$(cat "$env/codex/.usage-cache" 2>/dev/null))"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Cases 13-17: usage --json carries one read-only Codex row ---------------
# run_json <env> <args...> -> OUT = stdout only (the JSON document). The same
# logs as run_cc, so the leak scan covers every document.
run_json() {
  local env="$1"
  shift
  OUT="$(CODEX_HOME="$env/codex" PATH="$STUB_BIN:$PATH" HOME="$env/home" CURL_STUB_DIR="$env/ctl" \
    CCSWITCH_REFRESH_CMD=/bin/false bash "$TARGET" usage --json "$@" <<<"codex" 2>/dev/null)"
  EXIT_CODE=$?
  printf '%s\n' "$OUT" >>"$ALL_OUTPUT_LOG"
  cat "$env/ctl/calls/argv.log" >>"$ALL_ARGV_LOG" 2>/dev/null || true
  cat "$env/codex/.usage-cache" >>"$ALL_CACHE_LOG" 2>/dev/null || true
}
codex_obj() { jq -c '[.accounts[] | select(.provider == "codex")]' <<<"$OUT" 2>/dev/null; }
CODEX_ROW_KEYS='["active","fetched_at","five_hour_pct","five_hour_reset_epoch","label","login","provider","seven_day_pct","seven_day_reset_epoch","state"]'

case13_json_codex_ok() {
  local env r5 r7
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  r5="$(future 7200)"; r7="$(future 300000)"
  set_wham "$env" 200 "$(wham_body "$(window 42 18000 "$r5")" "$(window 7 604800 "$r7")")"
  run_json "$env"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && jq -e --argjson r5 "$r5" --argjson r7 "$r7" --argjson keys "$CODEX_ROW_KEYS" '
      .schema == 1
      and ([.accounts[] | [.label, .provider]] == [["work","claude"],["codex","codex"]])
      and (.accounts[1] | (keys == $keys) and .active == false and .login == null and .state == "ok"
        and .five_hour_pct == 42 and .seven_day_pct == 7
        and .five_hour_reset_epoch == $r5 and .seven_day_reset_epoch == $r7
        and ((.fetched_at - now | fabs) < 10))' <<<"$OUT" >/dev/null 2>&1 \
    && [[ "$(count "$env" wham_count)" == "1" ]] \
    && [[ "$(cache_get "$env" .five_hour_pct)" == "42" ]]; then
    pass "case13 usage --json: Codex row ok with its own numbers and resets, Claude rows say provider claude"
  else
    fail "case13 json codex ok (exit=$EXIT_CODE wham=$(count "$env" wham_count)): $OUT"
  fi
  rm -rf "$env"
}

case14_json_codex_cache_ttl_and_refresh() {
  local env first second third
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  set_wham "$env" 200 "$(cat "$REAL_FIXTURE")"
  run_json "$env"; first="$(count "$env" wham_count)"
  run_json "$env"; second="$(count "$env" wham_count)"
  run_json "$env" --refresh; third="$(count "$env" wham_count)"

  if [[ "$first" == "1" ]] && [[ "$second" == "1" ]] && [[ "$third" == "2" ]] \
    && jq -e '[.accounts[] | select(.provider == "codex") | .state, .seven_day_pct] == ["ok", 0]' <<<"$OUT" >/dev/null 2>&1; then
    pass "case14 usage --json reuses the 10-min Codex cache; --refresh bypasses it"
  else
    fail "case14 json codex ttl (calls $first/$second/$third): $OUT"
  fi
  rm -rf "$env"
}

case15_json_codex_missing_login() {
  local env fa without
  env="$(new_env)"
  setup_claude "$env" 10 20
  # No auth.json and no cache: no Codex row at all.
  run_json "$env"
  without="$OUT"
  # No auth.json but an old cache: a row whose state says the login is missing.
  fa=$(( $(date +%s) - 90000 ))
  jq -cn --argjson fa "$fa" '{fetched_at: $fa, five_hour_pct: 5, seven_day_pct: 6, five_hour_reset_epoch: null, seven_day_reset_epoch: 1999999999, rate_limited_until: null, plan_type: "plus"}' \
    >"$env/codex/.usage-cache"
  run_json "$env"

  if jq -e '[.accounts[].provider] == ["claude"]' <<<"$without" >/dev/null 2>&1 \
    && jq -e --argjson fa "$fa" '[.accounts[] | select(.provider == "codex")] | length == 1 and (.[0]
      | .state == "no-login" and .login == null and .fetched_at == $fa and .seven_day_pct == 6
      and .seven_day_reset_epoch == 1999999999)' <<<"$OUT" >/dev/null 2>&1 \
    && [[ "$(count "$env" wham_count)" == "0" ]] && [[ "$EXIT_CODE" -eq 0 ]]; then
    pass "case15 usage --json: no login and no cache -> no row; cache only -> no-login row with its last numbers"
  else
    fail "case15 json missing login: $without / $OUT"
  fi
  rm -rf "$env"
}

case16_json_codex_expired_keeps_stale_numbers() {
  local env before
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(( $(date +%s) - 100 ))"
  jq -cn '{fetched_at: 1000, five_hour_pct: 5, seven_day_pct: 6, five_hour_reset_epoch: null, seven_day_reset_epoch: null, rate_limited_until: null, plan_type: "plus"}' \
    >"$env/codex/.usage-cache"
  before="$(cat "$env/codex/.usage-cache")"
  run_json "$env"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && jq -e '[.accounts[] | select(.provider == "codex")] | length == 1 and (.[0]
      | .state == "expired" and .fetched_at == 1000 and .five_hour_pct == 5)' <<<"$OUT" >/dev/null 2>&1 \
    && [[ "$(cat "$env/codex/.usage-cache")" == "$before" ]] \
    && [[ "$(count "$env" wham_count)" == "0" ]]; then
    pass "case16 usage --json: expired Codex token -> expired row with the stale fetched_at, no call, cache kept"
  else
    fail "case16 json codex expired: $OUT"
  fi
  rm -rf "$env"
}

case17_json_codex_errors() {
  local env s500 s401 s429 never
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  set_wham "$env" 500 '{}'
  run_json "$env"; s500="$(codex_obj)"
  set_wham "$env" 401 '{}'
  run_json "$env"; s401="$(codex_obj)"
  set_wham "$env" 429 '{}'
  run_json "$env"; s429="$(codex_obj)"
  never="$(jq -c '{fetched_at, rate_limited_until: (.rate_limited_until | type)}' "$env/codex/.usage-cache" 2>/dev/null)"

  # 500 and 401 leave no cache, so their rows exist only because of the login.
  if jq -e '.[0].state == "dash" and .[0].fetched_at == null and .[0].seven_day_pct == null' <<<"$s500" >/dev/null 2>&1 \
    && jq -e '.[0].state == "expired" and .[0].fetched_at == null' <<<"$s401" >/dev/null 2>&1 \
    && jq -e '.[0].state == "wait" and .[0].fetched_at == null' <<<"$s429" >/dev/null 2>&1 \
    && [[ "$never" == '{"fetched_at":0,"rate_limited_until":"number"}' ]] \
    && [[ "$EXIT_CODE" -eq 0 ]]; then
    pass "case17 usage --json: 500 -> dash, 401 -> expired, 429 -> wait; never-fetched is fetched_at null"
  else
    fail "case17 json codex errors: 500=$s500 401=$s401 429=$s429 cache=$never"
  fi
  rm -rf "$env"
}

case18_json_codex_without_claude_accounts() {
  local env
  env="$(new_env)"
  mkdir -p "$env/home/.claude/accounts"
  write_codex_auth "$env" chatgpt "$(future 864000)"
  set_wham "$env" 200 "$(cat "$REAL_FIXTURE")"
  run_json "$env"

  if [[ "$EXIT_CODE" -eq 0 ]] \
    && jq -e '.schema == 1 and ([.accounts[] | [.label, .provider, .state]] == [["codex","codex","ok"]])' <<<"$OUT" >/dev/null 2>&1; then
    pass "case18 usage --json with no saved Claude account still has the Codex row"
  else
    fail "case18 json codex no claude: $OUT"
  fi
  rm -rf "$env"
}

# --- Case 19 (#7): a Claude account labelled codex; only its row is marked next ---
case19_claude_account_named_codex() {
  local env r7
  env="$(new_env)"
  setup_claude "$env" 90 95
  mkdir -p "$env/home/.claude/accounts/codex"
  jq -c '.claudeAiOauth.accessToken = "TOK_CLAUDE_TWO" | .claudeAiOauth.refreshToken = "REFRESH_CLAUDE_TWO"' \
    "$env/home/.claude/accounts/work/credentials.json" >"$env/home/.claude/accounts/codex/credentials.json"
  jq -cn '{accountUuid: "UUID_TWO"}' >"$env/home/.claude/accounts/codex/oauthAccount.json"
  write_codex_auth "$env" chatgpt "$(future 864000)"
  r7="$(future 300000)"
  set_wham "$env" 200 "$(wham_body "$(window 7 604800 "$r7")" null)"
  run_cc "$env" set "" --no-switch

  if [[ "$(codex_line | wc -l)" == 2 ]] \
    && [[ "$(printf '%s\n' "$PLAIN" | grep -c '<- ')" == 1 ]] \
    && codex_line | head -n1 | grep -q ' 90% .*<- resets soonest' \
    && codex_line | tail -n1 | grep -q ' 7% '; then
    pass "case19 a Claude account labelled codex: only its own row is marked as next"
  else
    fail "case19 label collision"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 20 (#7): a cache that cannot be written is said, once per file ------
# A read-only directory in the cache file's place makes the rename fail (not for root).
case20_cache_write_failure_warns() {
  local env codex_cache claude_cache
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  set_wham "$env" 200 "$(cat "$REAL_FIXTURE")"
  codex_cache="$env/codex/.usage-cache"; claude_cache="$env/home/.claude/accounts/work/.usage-cache"
  mkdir -p "$codex_cache/x" "$claude_cache/x"
  chmod 500 "$codex_cache" "$claude_cache"
  run_cc "$env" set "" --no-switch
  chmod 700 "$codex_cache" "$claude_cache"

  if [[ "$(printf '%s\n' "$PLAIN" | grep -c "Warning: cannot write $codex_cache;")" == 1 ]] \
    && [[ "$(printf '%s\n' "$PLAIN" | grep -c "Warning: cannot write $claude_cache;")" == 1 ]] \
    && printf '%s' "$PLAIN" | grep -q '^\* work .* 10% ' \
    && [[ "$EXIT_CODE" -eq 0 ]]; then
    pass "case20 an unwritable cache gives one warning naming the file, and the row stays"
  else
    fail "case20 cache write failure (exit=$EXIT_CODE)"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

# --- Case 21 (#7): a broken auth.json is not silently "no login" ---------------
case21_broken_auth_warns() {
  local env bad ok=1
  env="$(new_env)"
  setup_claude "$env" 10 20
  for bad in '{"auth_mode": "chatgpt", "tok' '' '[1]' '{"auth_mode":"chatgpt","tokens":{}}' '{"auth_mode":"chatgpt"}'; do
    printf '%s' "$bad" >"$env/codex/auth.json"
    run_cc "$env" set "" --no-switch
    [[ "$(printf '%s\n' "$PLAIN" | grep -c "^Warning: .*$env/codex/auth.json")" == 1 ]] && [[ -z "$(codex_line)" ]] \
      && [[ "$EXIT_CODE" -eq 0 ]] || { ok=0; echo "  not said for: $bad"; }
  done
  printf '%s' '{"auth_mode":"apikey","OPENAI_API_KEY":"x"}' >"$env/codex/auth.json"
  run_cc "$env" set "" --no-switch
  [[ "$PLAIN" != *Warning* ]] || { ok=0; echo "  API-key mode must stay silent"; }
  if [[ "$ok" == 1 ]]; then
    pass "case21 a corrupt or token-less ChatGPT auth.json gives one warning; API-key mode none"
  else
    fail "case21 broken auth.json"
  fi
  rm -rf "$env"
}

# --- Case 22 (#7): a 200 after the backoff has ended clears it ------------------
case22_backoff_end_resets() {
  local env now
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  now="$(date +%s)"
  jq -cn --argjson fa "$((now - 5000))" --argjson rl "$((now - 5))" \
    '{fetched_at: $fa, five_hour_pct: 31, seven_day_pct: 12, five_hour_reset_epoch: null, seven_day_reset_epoch: null, rate_limited_until: $rl, plan_type: "plus"}' \
    >"$env/codex/.usage-cache"
  set_wham "$env" 200 "$(cat "$REAL_FIXTURE")"
  run_cc "$env" set "" --no-switch
  if [[ "$(cache_get "$env" .rate_limited_until)" == "null" ]] && [[ "$(cache_get "$env" .seven_day_pct)" == "0" ]] \
    && [[ "$(count "$env" wham_count)" == "1" ]]; then
    pass "case22 a 200 after the backoff ended resets rate_limited_until"
  else
    fail "case22 backoff end (cache=$(cat "$env/codex/.usage-cache" 2>/dev/null))"
  fi
  rm -rf "$env"
}

# --- Case 23 (#7): a token that expires inside the skew counts as expired --------
case23_token_inside_skew() {
  local env skew
  env="$(new_env)"
  setup_claude "$env" 10 20
  skew="$(sed -n 's/^TOKEN_EXPIRY_SKEW_SECONDS=\([0-9]*\).*/\1/p' "$TARGET")"
  write_codex_auth "$env" chatgpt "$(future "$((skew / 2))")"
  set_wham "$env" 200 "$(cat "$REAL_FIXTURE")"
  run_cc "$env" set "" --no-switch
  if [[ "$skew" -gt 10 ]] && [[ "$(count "$env" wham_count)" == "0" ]] && codex_line | grep -q expired; then
    pass "case23 a token inside the expiry skew -> expired, no call"
  else
    fail "case23 skew (skew=$skew wham=$(count "$env" wham_count))"
  fi
  rm -rf "$env"
}

# --- Case 24 (#7): the reset columns as text ----------------------------------------
case24_reset_columns_text() {
  local env
  env="$(new_env)"
  setup_claude "$env" 10 20
  write_codex_auth "$env" chatgpt "$(future 864000)"
  # +30 s: the countdown cannot tick over to the next minute during the run.
  set_wham "$env" 200 "$(wham_body "$(window 42 18000 "$(future 7530)")" "$(window 7 604800 "$(future 277230)")")"
  run_cc "$env" set "" --no-switch
  if codex_line | grep -qE ' 7% +2h 5m +3d 5h *$'; then
    pass "case24 the reset columns read 2h 5m and 3d 5h"
  else
    fail "case24 reset columns"
    printf '%s\n' "$PLAIN"
  fi
  rm -rf "$env"
}

main() {
  write_curl_stub

  case1_weekly_only_real_fixture
  case2_swapped_slots
  case2b_unknown_window_ignored
  case3_rate_limited
  case3b_rate_limited_no_cache
  case4_unauthorized_keeps_cache
  case5_expired_jwt_no_call
  case6_no_codex_auth_unchanged
  case7_headers_via_config
  case8_cache_headroom_switch
  case9_bad_response_dash
  case11_forbidden_is_not_expired
  case12_no_known_window_not_cached
  case13_json_codex_ok
  case14_json_codex_cache_ttl_and_refresh
  case15_json_codex_missing_login
  case16_json_codex_expired_keeps_stale_numbers
  case17_json_codex_errors
  case18_json_codex_without_claude_accounts
  case19_claude_account_named_codex
  case20_cache_write_failure_warns
  case21_broken_auth_warns
  case22_backoff_end_resets
  case23_token_inside_skew
  case24_reset_columns_text

  # Security, LAST so every case above has logged its output first: no Codex
  # access token, account id or JWT subject may appear in any output, any
  # cache file, or any curl argv.
  local secret leaked=0
  for secret in "${CODEX_TOKENS[@]}" "$CODEX_ACCOUNT_SECRET" "$CODEX_SUB_SECRET" CODEX_REFRESH_SECRET; do
    if grep -qF "$secret" "$ALL_OUTPUT_LOG" "$ALL_CACHE_LOG" "$ALL_ARGV_LOG"; then
      leaked=1
      echo "  leaked: a Codex secret appeared in output, cache or argv"
    fi
  done
  if [[ "$leaked" -eq 0 ]] && [[ "${#CODEX_TOKENS[@]}" -gt 0 ]] && [[ -s "$ALL_ARGV_LOG" ]]; then
    pass "case10 no Codex token or account id in output, cache or curl argv"
  else
    fail "case10 SECURITY LEAK or empty logs"
  fi

  rm -rf "$STUB_BIN" "$ALL_OUTPUT_LOG" "$ALL_CACHE_LOG" "$ALL_ARGV_LOG"

  echo
  echo "----------------------------------------"
  echo "Passed: $PASS_COUNT  Failed: $FAIL_COUNT"
  [[ "$FAIL_COUNT" -gt 0 ]] && exit 1
  exit 0
}

main "$@"
