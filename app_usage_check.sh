#!/bin/bash
#
# app_usage_check.sh
#
# Author:   Ellie Romero (https://github.com/SudoSunshine)
# Version:  1.0.29
# Updated:  2026-12-21
#
# Shows how many minutes each app was in front on one computer, several computers,
# or a group, using Jamf Pro app usage data. Minutes are per computer, not per person.
#
# Beta: tested against a Jamf Pro sandbox only. See README.md for requirements,
# settings and output.
#
# Run:      From an admin workstation, in Terminal: ./app_usage_check.sh
#           Do not use it as a Jamf policy script: it handles credentials.
# Requires: macOS with curl, xmllint and python3 (Command Line Tools). A Jamf Pro
#           API client or account that can read computers, groups, inventory and
#           app usage. See README.md.
#
# Settings: Environment variables in section 1 skip the matching prompts.
#
# Exit codes:
#   1    Error
#   2    Setup problem: bad setting, missing tool, or no input
#   129, 130, 143  Interrupted (HUP, INT, TERM)
################################################################################
set -uo pipefail
export LC_ALL=C
umask 077   # results, raw XML and temporary files are readable only by you


# ============================================================================
# 1. Settings
# ============================================================================
readonly SCRIPT_VERSION="1.0.29"
readonly DEFAULT_DAYS_BACK=30
readonly MAX_DAYS_BACK=366
readonly DEFAULT_STALE_DAYS=14
readonly PER_COMPUTER_TABLE_LIMIT=10   # above this many computers, the screen shows totals only
readonly CURL_MAX_TIME=60              # seconds before one request gives up
readonly MAX_INV_PAGES=1000            # stop if Jamf keeps returning full inventory pages

# Overridable with environment variables. Checked by check_settings (4.1).
LARGE_GROUP_THRESHOLD="${LARGE_GROUP_THRESHOLD:-50}"
INV_PAGE_SIZE="${INV_PAGE_SIZE:-2000}"
RETRY_COUNT="${RETRY_COUNT:-3}"
RETRY_DELAY="${RETRY_DELAY:-2}"
STALE_DAYS="${STALE_DAYS:-$DEFAULT_STALE_DAYS}"

# Answers from the environment. Unset ones are asked for.
JAMF_URL="${JAMF_URL:-}"
AUTH_METHOD="${JAMF_AUTH:-}"
CLIENT_ID="${JAMF_CLIENT_ID:-}"
CLIENT_SECRET="${JAMF_CLIENT_SECRET:-}"
USERNAME="${JAMF_USERNAME:-}"
PASSWORD="${JAMF_PASSWORD:-}"
TARGET_MODE="${TARGET_MODE:-}"
ID_TYPE="${ID_TYPE:-}"
TARGETS="${TARGETS:-}"
APP_FILTER="${APP_FILTER:-}"
DAYS_BACK="${DAYS_BACK:-}"
OUTPUT_DIR="${OUTPUT_DIR:-}"

# The secrets stay in shell variables. Remove the environment copies so child programs do not inherit them.
unset JAMF_CLIENT_SECRET JAMF_PASSWORD

readonly CSV_HEADER="computer,computer_id,date,app,foreground_minutes,serial_number,last_check_in"
readonly API_OAUTH_TOKEN_PATH="/api/v1/oauth/token"
readonly API_BASIC_TOKEN_PATH="/api/v1/auth/token"
readonly API_AUTH_CHECK_PATH="/api/v1/auth"
readonly API_INVALIDATE_PATH="/api/v1/auth/invalidate-token"
readonly API_COLLECTION_SETTINGS_PATH="/api/v2/computer-inventory-collection-settings"
readonly API_INVENTORY_PATH="/api/v4/computers-inventory"
readonly CLASSIC_COMPUTERS_PATH="/JSSResource/computers"
readonly CLASSIC_GROUPS_PATH="/JSSResource/computergroups"
readonly CLASSIC_USAGE_PATH="/JSSResource/computerapplicationusage/id"

# awk function: quotes a CSV field and stops spreadsheets from running text as a formula.
# Use it with awk -v q="'".
readonly AWK_CSV='function csv(s) { gsub(/"/, "\"\"", s); if (s ~ /^[=+@\t\r-]/) s = q s; return "\"" s "\"" }'

# Working state
RUN_USER=""             # the user the results belong to (8.4)
RUN_HOME=""             # that user's home folder (8.4)
TOKEN=""
HTTP_STATUS=""
CHOICE=""
COMPUTER_NAMES=()
COMPUTER_IDS=()
SKIPPED_NAMES=()
RUN_DIR=""
RAW_DIR=""
RUN_TSV=""
CHECK_NUM=0
CHECK_CSV=""
SUMMARY_CSV=""
STATUS_TSV=""
APP_NAMES_FILE=""
STALE_CUTOFF=""
INVENTORY_LOADED=0
INVENTORY_LOADED_AT=""

WORK_DIR="$(mktemp -d)"
BEARER_CONF="$WORK_DIR/curl_bearer.conf"
INVENTORY_TSV="$WORK_DIR/inventory.tsv"
: > "$INVENTORY_TSV"

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP


# ============================================================================
# 2. Helpers
# ============================================================================
# 2.1 fail: print an error to stderr and exit. Args: message, [exit code, default 1].
fail() {
  echo "ERROR: $1" >&2
  exit "${2:-1}"
}

# 2.2 warn: print a warning to stderr and keep going. Args: message.
warn() {
  echo "WARN: $1" >&2
}

# 2.3 ask: read one line into the named variable. Stops if input ends. Args: variable name, prompt.
ask() {
  read -r -p "$2" "$1" || fail "No input received." 2
}

# 2.4 ask_secret: like ask, but typing is hidden. Args: variable name, prompt.
ask_secret() {
  read -r -s -p "$2" "$1" || fail "No input received." 2
  echo
}

# 2.5 ask_choice: ask until the answer is one of the allowed words. Sets CHOICE.
# Args: prompt, default, allowed words (space-separated).
ask_choice() {
  local prompt="$1" default="$2" allowed="$3"
  while true; do
    ask CHOICE "$prompt"
    CHOICE="${CHOICE:-$default}"
    [[ " $allowed " == *" $CHOICE "* ]] && return 0
    echo "Please enter one of: $allowed" >&2
  done
}

# 2.6 trim: remove spaces at the start and end. Args: text. Prints the result.
trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

# 2.7 normalize_url: print https://host, without any scheme or trailing slash.
# Prints nothing if what is left is not a host name, so paths are rejected. Args: text.
normalize_url() {
  local url
  url="$(trim "$1")"
  url="${url#http://}"
  url="${url#https://}"
  url="${url%"${url##*[!/]}"}"
  [[ "$url" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] && printf 'https://%s' "$url"
  return 0
}

# 2.8 url_encode: percent-encode text for a URL path. Args: text.
url_encode() {
  local string="$1" i char
  for (( i = 0; i < ${#string}; i++ )); do
    char="${string:i:1}"
    case "$char" in
      [a-zA-Z0-9.~_-]) printf '%s' "$char" ;;
      *) printf '%%%02X' "'$char" ;;
    esac
  done
}

# 2.9 config_escape: escape backslashes and double quotes for a quoted curl config value. Args:
#     text.
config_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# 2.10 write_bearer_conf: write the bearer header for a token to a private curl config file, so the
#     token
# never appears on a command line. Args: file, token.
write_bearer_conf() {
  (umask 077; printf 'header = "Authorization: Bearer %s"\n' "$(config_escape "$2")" > "$1")
}

# 2.11 require_200: stop unless the HTTP status is 200, with a hint for common causes.
# Args: status, context for the message.
require_200() {
  local status="$1" context="$2" hint=""
  [[ "$status" == 200 ]] && return 0
  case "$status" in
    3*)      hint=" The server redirected. Check the Jamf Pro URL." ;;
    401|403) hint=" Check the credentials and the account's privileges." ;;
    404)     hint=" Check the name or ID." ;;
  esac
  fail "$context returned HTTP $status.$hint" 4
}

# 2.12 extract_token: print the token from a JSON response. Accepts "access_token" (client) or
# "token" (Basic). Two sed passes, because macOS sed has no \| alternation. Args: JSON text.
extract_token() {
  local token
  token=$(printf '%s' "$1" | sed -n 's/.*"access_token" *: *"\([^"]*\)".*/\1/p')
  [[ -n "$token" ]] || token=$(printf '%s' "$1" | sed -n 's/.*"token" *: *"\([^"]*\)".*/\1/p')
  printf '%s' "$token"
}


# ============================================================================
# 3. Authentication and HTTP
# ============================================================================
# 3.1 get_token: request a token with the chosen sign-in method and print it.
# Credentials go through files readable only by you, never on the command line.
get_token() {
  local body="$WORK_DIR/token_body.txt" conf="$WORK_DIR/curl_auth.conf" out="$WORK_DIR/token.json"
  local -a args
  local status token

  if [[ "$AUTH_METHOD" == client ]]; then
    (umask 077; printf 'client_id=%s&client_secret=%s&grant_type=client_credentials' \
      "$(url_encode "$CLIENT_ID")" "$(url_encode "$CLIENT_SECRET")" > "$body")
    args=(-H "Content-Type: application/x-www-form-urlencoded" --data "@$body"
          "$JAMF_URL$API_OAUTH_TOKEN_PATH")
  else
    [[ "$PASSWORD" != *$'\n'* && "$PASSWORD" != *$'\r'* ]] ||
      fail "The password contains a line break, which cannot be used. Check JAMF_PASSWORD." 3
    (umask 077; printf 'user = "%s"\n' "$(config_escape "$USERNAME:$PASSWORD")" > "$conf")
    args=(-K "$conf" "$JAMF_URL$API_BASIC_TOKEN_PATH")
  fi

  status=$(curl -s --proto '=https' --max-time "$CURL_MAX_TIME" -X POST \
    -o "$out" -w '%{http_code}' "${args[@]}")
  rm -f "$body" "$conf"
  require_200 "$status" "Token request"
  token=$(extract_token "$(cat "$out")")
  rm -f "$out"
  [[ -n "$token" ]] || fail "No token in the response. Check the $AUTH_METHOD credentials." 3
  printf '%s' "$token"
}

# 3.2 validate_token: check that the token in BEARER_CONF is accepted. Stops if it is not.
validate_token() {
  local status
  status=$(curl -s --proto '=https' --max-time "$CURL_MAX_TIME" -o /dev/null -w '%{http_code}' \
    -K "$BEARER_CONF" "$JAMF_URL$API_AUTH_CHECK_PATH")
  [[ "$status" == 200 ]] ||
    fail "Jamf Pro rejected the token (HTTP $status). Check the credentials and the account's privileges." 4
}

# 3.3 revoke_token: revoke a token. Warns instead of failing. Args: token.
revoke_token() {
  local conf="$WORK_DIR/curl_revoke.conf" status
  write_bearer_conf "$conf" "$1"
  status=$(curl -s --proto '=https' --max-time "$CURL_MAX_TIME" -o /dev/null -w '%{http_code}' -X POST \
    -K "$conf" "$JAMF_URL$API_INVALIDATE_PATH")
  rm -f "$conf"
  if [[ "$status" == 200 || "$status" == 204 ]]; then
    echo "Token invalidated."
  else
    warn "Token revocation returned HTTP $status. Check the token is revoked in Jamf Pro."
  fi
}

# 3.4 replace_token: get a new token, check it, then revoke the old one. Used when a token expires
#     (401)
# and before each check after the first. Exits with the real code if the new token cannot be obtained.
replace_token() {
  local old="$TOKEN" fresh
  fresh=$(get_token) || exit $?
  TOKEN="$fresh"
  write_bearer_conf "$BEARER_CONF" "$TOKEN"
  validate_token
  [[ -z "$old" ]] || revoke_token "$old" >/dev/null
}

# 3.5 curl_get: one authenticated GET. Args: url, output file, [accept type]. Prints the HTTP
#     status.
curl_get() {
  curl -s --proto '=https' --max-time "$CURL_MAX_TIME" -o "$2" -w '%{http_code}' \
    -K "$BEARER_CONF" -H "Accept: ${3:-application/xml}" "$1"
}

# 3.6 http_get: authenticated GET with retries for transient failures (doubling delays). Sets
#     HTTP_STATUS.
# A 401 gets a new token and one more try. Args: url, output file, [accept type].
http_get() {
  local url="$1" out="$2" accept="${3:-application/xml}" attempt=0 delay
  while true; do
    HTTP_STATUS=$(curl_get "$url" "$out" "$accept")
    if [[ "$HTTP_STATUS" == 401 ]]; then
      echo "Token expired. Getting a new one." >&2
      replace_token
      HTTP_STATUS=$(curl_get "$url" "$out" "$accept")
    fi
    case "$HTTP_STATUS" in 000|429|500|502|503|504) ;; *) return 0 ;; esac
    (( attempt < RETRY_COUNT )) || return 0
    attempt=$((attempt + 1))
    delay=$(( RETRY_DELAY * (1 << (attempt - 1)) ))
    warn "Jamf returned HTTP $HTTP_STATUS. Retry $attempt of $RETRY_COUNT in $delay s."
    sleep "$delay"
  done
}

# 3.7 check_app_usage_collection: stop if app usage collection is off, because every computer would
#     show
# no data. If the setting cannot be read, warn and carry on.
check_app_usage_collection() {
  local file="$WORK_DIR/collection.json" value
  http_get "$JAMF_URL$API_COLLECTION_SETTINGS_PATH" "$file" application/json
  if [[ "$HTTP_STATUS" != 200 ]]; then
    warn "Could not read the inventory collection settings (HTTP $HTTP_STATUS). Check in Jamf Pro that app usage collection is on."
    return 0
  fi
  value=$(grep -o -E '"monitorApplicationUsage"[[:space:]]*:[[:space:]]*(true|false)' "$file" \
    | head -n 1 | sed -E 's/.*:[[:space:]]*//')
  case "$value" in
    true)  echo "✓ App usage collection is on." ;;
    false) fail "App usage collection is off on this Jamf Pro server. Turn it on in the inventory collection settings, then run again. With it off, every computer would show no data." 4 ;;
    *)     warn "Could not confirm app usage collection from the settings response. Check in Jamf Pro that it is on." ;;
  esac
}


# ============================================================================
# 4. Setup and prompts
# ============================================================================
# 4.1 check_settings: stop early on bad settings, before anything is sent to Jamf Pro.
check_settings() {
  local spec name min max value
  for spec in "STALE_DAYS 1 366" "RETRY_COUNT 0 10" "RETRY_DELAY 0 60" \
              "INV_PAGE_SIZE 1 2000" "LARGE_GROUP_THRESHOLD 0 999999"; do
    read -r name min max <<< "$spec"
    value="${!name}"
    if ! [[ "$value" =~ ^[0-9]+$ ]] || (( 10#$value < min || 10#$value > max )); then
      fail "$name must be a whole number from $min to $max." 2
    fi
    printf -v "$name" '%d' "$((10#$value))"
  done
  [[ -z "$CLIENT_ID$CLIENT_SECRET" || -z "$USERNAME$PASSWORD" ]] ||
    fail "Set one sign-in method only: JAMF_CLIENT_ID and JAMF_CLIENT_SECRET, or JAMF_USERNAME and JAMF_PASSWORD. Not both." 2
}

# 4.2 check_tools: stop if a needed tool is missing. /usr/bin/python3 is a stub that asks for the
# Command Line Tools when they are missing.
check_tools() {
  local tool py
  for tool in curl xmllint; do
    command -v "$tool" >/dev/null ||
      fail "$tool is not available. Install the Command Line Tools with: xcode-select --install" 2
  done
  py=$(command -v python3 || true)
  if [[ -z "$py" ]] || { [[ "$py" == /usr/bin/python3 ]] && ! xcode-select -p >/dev/null 2>&1; } ||
     ! python3 -c 'import json' >/dev/null 2>&1; then
    fail "python3 is not available. Install the Command Line Tools with: xcode-select --install" 2
  fi
  date -v-1d +%Y-%m-%d >/dev/null 2>&1 || fail "This script needs macOS date syntax (date -v)." 2
}

# 4.3 prompt_url: ask for the Jamf Pro host name, unless it is already set.
prompt_url() {
  [[ -n "$JAMF_URL" ]] || ask JAMF_URL "Jamf Pro URL (for example yourinstance.jamfcloud.com): "
  JAMF_URL="$(normalize_url "$JAMF_URL")"
  [[ -n "$JAMF_URL" ]] ||
    fail "Enter a Jamf Pro host name only, for example yourinstance.jamfcloud.com." 2
}

# 4.4 prompt_auth: ask for the sign-in method and its credentials, unless they are already set.
prompt_auth() {
  if [[ -z "$AUTH_METHOD" ]]; then
    echo "Auth method:"
    echo "  1) Client ID + secret (recommended for scripts)"
    echo "  2) Username + password (Basic auth)"
    ask_choice "Choose 1 or 2 [1]: " 1 "1 2"
    case "$CHOICE" in 1) AUTH_METHOD=client ;; 2) AUTH_METHOD=basic ;; esac
  fi
  case "$AUTH_METHOD" in
    client)
      [[ -n "$CLIENT_ID" ]] || ask CLIENT_ID "Client ID: "
      [[ -n "$CLIENT_SECRET" ]] || ask_secret CLIENT_SECRET "Client Secret (hidden while typing): "
      ;;
    basic)
      [[ -n "$USERNAME" ]] || ask USERNAME "Username: "
      [[ -n "$PASSWORD" ]] || ask_secret PASSWORD "Password (hidden while typing): "
      ;;
    *) fail "JAMF_AUTH must be client or basic." 2 ;;
  esac
}

# 4.5 target_input_ok: check a target value against the chosen mode and lookup type.
# Prints a reason and returns 1 if it is not valid. Args: value.
target_input_ok() {
  local value="$1" items=() item
  [[ -n "$value" ]] || { echo "Enter a value." >&2; return 1; }
  if [[ "$TARGET_MODE" != many && "$value" == *,* ]]; then
    echo "Only Several computers takes a list. Enter one value." >&2
    return 1
  fi
  if [[ "$ID_TYPE" == id ]]; then
    IFS=',' read -r -a items <<< "$value"
    for item in "${items[@]}"; do
      item="$(trim "$item")"
      [[ "$item" =~ ^[0-9]+$ ]] || { echo "'$item' is not a Jamf Pro ID. IDs are numbers only." >&2; return 1; }
    done
  fi
  return 0
}

# 4.6 prompt_target: ask what to check, how to identify it, and the value(s).
# Re-asks until the value is valid. A preset TARGETS value is used if it is valid.
prompt_target() {
  local lookup_label="computer" noun idtext suffix prompt_text value

  if [[ -z "$TARGET_MODE" ]]; then
    echo
    echo "What do you want to check?"
    echo "  1) One computer"
    echo "  2) Several computers"
    echo "  3) A computer group (smart or static)"
    ask_choice "Choose 1, 2, or 3 [1]: " 1 "1 2 3"
    case "$CHOICE" in 1) TARGET_MODE=one ;; 2) TARGET_MODE=many ;; 3) TARGET_MODE=group ;; esac
  fi
  [[ "$TARGET_MODE" == group ]] && lookup_label="group"

  if [[ -z "$ID_TYPE" ]]; then
    echo
    echo "How do you want to identify the $lookup_label?"
    echo "  1) Name"
    echo "  2) Jamf Pro ID"
    ask_choice "Choose 1 or 2 [1]: " 1 "1 2"
    case "$CHOICE" in 1) ID_TYPE=name ;; 2) ID_TYPE=id ;; esac
  fi
  [[ "$TARGET_MODE" =~ ^(one|many|group)$ && "$ID_TYPE" =~ ^(name|id)$ ]] ||
    fail "TARGET_MODE must be one, many, or group. ID_TYPE must be name or id." 2

  noun=Computer; [[ "$TARGET_MODE" == group ]] && noun=Group
  idtext=name;   [[ "$ID_TYPE" == id ]] && idtext="Jamf Pro ID"
  suffix="";     [[ "$TARGET_MODE" == many ]] && suffix="s, comma-separated"
  prompt_text="$noun $idtext$suffix: "

  while true; do
    if [[ -n "$TARGETS" ]]; then
      value="$(trim "$TARGETS")"
    else
      ask value "$prompt_text"
      value="$(trim "$value")"
    fi
    if target_input_ok "$value"; then
      TARGETS="$value"
      return 0
    fi
    TARGETS=""
  done
}

# 4.7 prompt_app_filter: ask for one app name, or Return for all apps. "Safari" means "Safari.app".
prompt_app_filter() {
  local answer="$APP_FILTER"
  if [[ -z "$APP_FILTER" ]]; then
    echo
    ask answer "App name, for example Safari.app (press Return for all apps): "
  fi
  answer="$(trim "$answer")"
  [[ -z "$answer" || "$answer" == *.app ]] || answer="$answer.app"
  APP_FILTER="$answer"
  if [[ -n "$APP_FILTER" ]]; then
    echo "Showing only: $APP_FILTER (matched exactly, capitals ignored)"
  else
    echo "Showing all apps."
  fi
}

# 4.8 days_value: print the day count if it is 1 to MAX_DAYS_BACK. Leading zeros are decimal (08 is
#     8).
# Args: text.
days_value() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= MAX_DAYS_BACK )) && printf '%d' "$((10#$1))"
}

# 4.9 prompt_range: ask how many days to look back, unless DAYS_BACK is set. Re-asks until valid.
prompt_range() {
  local answer
  if [[ -n "$DAYS_BACK" ]]; then
    DAYS_BACK=$(days_value "$DAYS_BACK") || fail "DAYS_BACK must be a number from 1 to $MAX_DAYS_BACK." 2
    return 0
  fi
  while true; do
    ask answer "Days to look back [$DEFAULT_DAYS_BACK]: "
    DAYS_BACK=$(days_value "${answer:-$DEFAULT_DAYS_BACK}") && return 0
    echo "Enter a number from 1 to $MAX_DAYS_BACK." >&2
  done
}

# 4.10 prompt_output: choose the save folder with the macOS folder picker. If the picker is
#     cancelled or
# unavailable, ask for a typed path. Each session gets its own timestamped folder.
prompt_output() {
  local base="$OUTPUT_DIR"
  if [[ -z "$base" ]]; then
    echo "A macOS window will open to choose the save folder. If you don't see it, check behind Terminal."
    base=$(osascript -e 'POSIX path of (choose folder with prompt "Choose where to save the app usage results")' \
      2>/dev/null) || base=""
  fi
  if [[ -z "$base" ]]; then
    ask base "Folder to save results in [$DEFAULT_SAVE_BASE]: "
    base="${base:-$DEFAULT_SAVE_BASE}"
  fi
  base="${base/#\~/$RUN_HOME}"
  base="${base%/}"
  RUN_DIR="$base/app_usage_$(date +%Y%m%d_%H%M%S)"
  mkdir -p "$RUN_DIR" || fail "Could not create folder $RUN_DIR" 2
  RAW_DIR="$RUN_DIR/usage_raw"
  RUN_TSV="$RUN_DIR/usage_rows.tsv"
  : > "$RUN_TSV"
  echo "Results will be saved in $RUN_DIR"
}

# 4.11 ask_again: ask whether to run another check with the same token. Returns 0 for yes.
# End of input counts as no.
ask_again() {
  local answer=""
  echo
  read -r -p "Run another check with this token? (y = another, n = end) [n]: " answer || return 1
  [[ "$answer" =~ ^[Yy]$ ]]
}


# ============================================================================
# 5. Computer and group lookup
# ============================================================================
# 5.1 add_target: add one computer to the list. A computer already in the list is counted once.
# Args: name, ID.
add_target() {
  local name="$1" cid="$2" i
  for (( i = 0; i < ${#COMPUTER_IDS[@]}; i++ )); do
    if [[ "${COMPUTER_IDS[$i]}" == "$cid" ]]; then
      warn "$name (ID $cid) is already in the list. It is counted once."
      return 0
    fi
  done
  COMPUTER_NAMES+=("$name")
  COMPUTER_IDS+=("$cid")
}

# 5.2 fetch_xml: GET a Classic API lookup. Returns 0 on 200 and 1 otherwise. Stops on 401/403,
#     because
# every other lookup would fail the same way. Args: url, output file.
fetch_xml() {
  http_get "$1" "$2"
  case "$HTTP_STATUS" in
    200) return 0 ;;
    401|403) require_200 "$HTTP_STATUS" "Jamf lookup" ;;
  esac
  return 1
}

# 5.3 add_computer: look up one computer by name or ID and add it. Skips it if it is not found.
# Args: name or ID.
add_computer() {
  local item file="$WORK_DIR/computer_lookup.xml" key cid name
  item="$(trim "$1")"
  [[ -n "$item" ]] || return 0
  if [[ "$ID_TYPE" == id ]]; then
    key="id/$item/subset/General"
  else
    key="name/$(url_encode "$item")/subset/General"
  fi
  if ! fetch_xml "$JAMF_URL$CLASSIC_COMPUTERS_PATH/$key" "$file"; then
    warn "Computer '$item' could not be looked up (HTTP $HTTP_STATUS). Skipped."
    SKIPPED_NAMES+=("$item")
    return 1
  fi
  cid=$(xmllint --xpath 'string(//general/id)' "$file" 2>/dev/null)
  name=$(xmllint --xpath 'string(//general/name)' "$file" 2>/dev/null)
  if [[ -z "$cid" || -z "$name" ]]; then
    warn "Could not read the name and ID for '$item'. Skipped."
    SKIPPED_NAMES+=("$item")
    return 1
  fi
  add_target "$name" "$cid"
}

# 5.4 add_group_members: add every member of a computer group (smart or static).
# Returns 1 if the group is not found or is empty. Args: group name or ID.
add_group_members() {
  local item file="$WORK_DIR/group.xml" key count i name cid
  item="$(trim "$1")"
  if [[ "$ID_TYPE" == id ]]; then
    key="id/$item"
  else
    key="name/$(url_encode "$item")"
  fi
  if ! fetch_xml "$JAMF_URL$CLASSIC_GROUPS_PATH/$key" "$file"; then
    warn "Group '$item' could not be looked up (HTTP $HTTP_STATUS)."
    SKIPPED_NAMES+=("$item")
    return 1
  fi
  count=$(xmllint --xpath 'count(//computers/computer)' "$file" 2>/dev/null) || count=0
  if (( count == 0 )); then
    warn "Group '$item' has no computers."
    SKIPPED_NAMES+=("$item")
    return 1
  fi
  for (( i = 1; i <= count; i++ )); do
    name=$(xmllint --xpath "string((//computers/computer)[$i]/name)" "$file" 2>/dev/null)
    cid=$(xmllint --xpath "string((//computers/computer)[$i]/id)" "$file" 2>/dev/null)
    if [[ -z "$name" || -z "$cid" ]]; then
      warn "Group member $i has no name or ID. Skipped."
      continue
    fi
    add_target "$name" "$cid"
  done
}

# 5.5 add_computer_list: fill COMPUTER_NAMES and COMPUTER_IDS for the chosen mode.
# Returns 1 if none were found.
add_computer_list() {
  local items=() item
  COMPUTER_NAMES=()
  COMPUTER_IDS=()
  SKIPPED_NAMES=()
  case "$TARGET_MODE" in
    one) add_computer "$TARGETS" ;;
    many)
      IFS=',' read -r -a items <<< "$TARGETS"
      for item in "${items[@]}"; do add_computer "$item"; done
      ;;
    group) add_group_members "$TARGETS" ;;
  esac
  (( ${#COMPUTER_NAMES[@]} > 0 ))
}

# 5.6 ask_targets: ask for the targets and look them up. Asks again until at least one is found.
ask_targets() {
  prompt_target
  until add_computer_list; do
    echo "None of those computers or groups could be found. Enter them again." >&2
    TARGETS=""
    prompt_target
  done
}


# ============================================================================
# 6. Inventory
# ============================================================================
# Converts one page of inventory JSON (file in argv[1]) to TSV lines: ID, name, serial, check-in date.
# The check-in is the newer of lastCheckIn and lastContact, converted to this Mac's date.
readonly INVENTORY_PY='
import json, sys
from datetime import datetime, timezone

def local_day(ts):
    # Jamf sends UTC timestamps. The first 19 characters are YYYY-MM-DDTHH:MM:SS.
    try:
        return datetime.strptime(ts[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc).astimezone().strftime("%Y-%m-%d")
    except ValueError:
        return ""

d = json.load(open(sys.argv[1]))
for r in d.get("results") or []:
    g = r.get("general") or {}
    h = r.get("hardware") or {}
    ci = g.get("lastCheckIn") or g.get("lastContactTime") or ""
    lc = g.get("lastContact") or ""
    row = [str(r.get("id") or ""), str(g.get("name") or ""), str(h.get("serialNumber") or ""),
           local_day(max(ci, lc))]
    print("\t".join(x.replace("\t", " ").replace("\n", " ") for x in row))
'

# 6.1 fetch_inventory: load every computer's inventory into INVENTORY_TSV, one page at a time.
# The saved copy is replaced only when the whole load succeeds.
fetch_inventory() {
  local page=0 file="$WORK_DIR/inventory_page.json" rows="$WORK_DIR/inventory_rows.tsv"
  local new="$WORK_DIR/inventory_new.tsv" reason=""
  : > "$new"
  while (( page < MAX_INV_PAGES )); do
    http_get "$JAMF_URL$API_INVENTORY_PATH?section=GENERAL&section=HARDWARE&sort=id:asc&page=$page&page-size=$INV_PAGE_SIZE" \
      "$file" application/json
    if [[ "$HTTP_STATUS" != 200 ]]; then
      reason="request returned HTTP $HTTP_STATUS"
      break
    fi
    if ! python3 -I -c "$INVENTORY_PY" "$file" > "$rows" 2>/dev/null; then
      reason="the response could not be read"
      break
    fi
    cat "$rows" >> "$new"
    if (( $(wc -l < "$rows") < INV_PAGE_SIZE )); then
      mv "$new" "$INVENTORY_TSV"
      return 0
    fi
    page=$((page + 1))
  done
  rm -f "$new"
  warn "Inventory: ${reason:-more than $MAX_INV_PAGES pages}. The saved copy is kept, or serial numbers and check-in dates show as unknown if there is none."
  return 1
}

# 6.2 missing_from_inventory: return 0 if a target computer is not in the saved inventory.
missing_from_inventory() {
  local cid
  for cid in "${COMPUTER_IDS[@]}"; do
    grep -q "^${cid}"$'\t' "$INVENTORY_TSV" || return 0
  done
  return 1
}

# 6.3 ensure_inventory: load the inventory if it is not loaded yet, or if a target is missing from
#     it.
ensure_inventory() {
  if (( INVENTORY_LOADED )) && ! missing_from_inventory; then
    echo "Using the inventory loaded at $INVENTORY_LOADED_AT. Check-in dates are from then." >&2
    return 0
  fi
  if (( INVENTORY_LOADED )); then
    echo "A computer in this check is not in the saved inventory. Reloading it." >&2
  else
    echo "Loading serial numbers and last check-in dates from Jamf Pro inventory..." >&2
  fi
  if fetch_inventory; then
    INVENTORY_LOADED=1
    INVENTORY_LOADED_AT="$(date -u '+%Y-%m-%d %H:%MZ')"
  elif (( INVENTORY_LOADED )); then
    echo "The reload failed. Using the copy loaded at $INVENTORY_LOADED_AT." >&2
  fi
  echo >&2
}

# 6.4 inv_lookup: print "serial<TAB>check-in date" for one computer ID. Missing values print as
#     "unknown".
# Args: computer ID.
inv_lookup() {
  awk -F'\t' -v id="$1" '
    $1 == id { serial = $3; d = $4; found = 1; exit }
    END {
      if (!found) { print "unknown\tunknown"; exit }
      printf "%s\t%s\n", (serial == "" ? "unknown" : serial), (d == "" ? "unknown" : d)
    }' "$INVENTORY_TSV"
}


# ============================================================================
# 7. Usage output
# ============================================================================
# 7.1 report_computer: fetch daily usage for one computer. Adds its rows to RUN_TSV and records its
#     state
# in STATUS_TSV (name, ID, usage state, serial, check-in date, check-in state, usage-through date).
# Args: index, name, ID, start date, end date, total computers.
report_computer() {
  local index="$1" name="$2" cid="$3" start="$4" end="$5" total="$6"
  local raw="$RAW_DIR/computer_${cid}.xml" state note="" formatted="" through="-" serial checkin
  local checkin_state="unknown" added

  IFS=$'\t' read -r serial checkin <<< "$(inv_lookup "$cid")"
  if [[ "$checkin" != unknown ]]; then
    checkin_state=recent
    [[ "$checkin" < "$STALE_CUTOFF" ]] && checkin_state=STALE
  fi

  http_get "$JAMF_URL$CLASSIC_USAGE_PATH/$cid/${start}_${end}" "$raw"
  if [[ "$HTTP_STATUS" != 200 ]]; then
    state=failed
    note="request returned HTTP $HTTP_STATUS"
  elif ! xmllint --noout "$raw" 2>/dev/null; then
    state=failed
    note="response was not readable XML, see $raw"
  elif [[ "$(xmllint --xpath 'count(//usage)' "$raw" 2>/dev/null)" =~ ^[1-9] ]]; then
    state=ok
    formatted=$(xmllint --format "$raw" 2>/dev/null)
    # Latest usage day for any app on this computer. Usage after it may not have reached Jamf yet.
    through=$(printf '%s\n' "$formatted" | awk '
      /<date>/ { d = $0; sub(/.*<date>/, "", d); sub(/<\/date>.*/, "", d); gsub("/", "-", d); if (d > m) m = d }
      END { print (m == "" ? "-" : m) }')
  else
    state=no_data
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$name" "$cid" "$state" "$serial" "$checkin" "$checkin_state" "$through" >> "$STATUS_TSV"

  case "$state" in
    ok)
      added=$(printf '%s\n' "$formatted" | awk \
        -v name="$name" -v cid="$cid" -v filter="$APP_FILTER" \
        -v serial="$serial" -v checkin="$checkin" -v names="$APP_NAMES_FILE" '
        function val(line, tag,   s) {
          s = line; sub(".*<" tag ">", "", s); sub("</" tag ">.*", "", s); return s
        }
        /<app>/   { inapp = 1 }
        /<\/app>/ { inapp = 0 }
        /<date>/  { day = val($0, "date"); gsub("/", "-", day) }
        inapp && /<name>/ {
          app = val($0, "name")
          # Kept once per computer, so a mistyped filter can be explained later.
          if (!(app in seen)) { seen[app] = 1; print app >> names }
        }
        inapp && /<foreground>/ {
          if (day != "" && (filter == "" || tolower(app) == tolower(filter))) {
            sum[day SUBSEP app] += val($0, "foreground") + 0
            entries[day SUBSEP app]++
          }
        }
        END {
          for (k in sum) {
            split(k, p, SUBSEP)
            printf "%s\t%s\t%s\t%s\t%d\t%s\t%s\n", name, cid, p[1], p[2], sum[k], serial, checkin
            # Jamf reported the same app more than once that day. The minutes are added together.
            if (entries[k] > 1)
              printf "WARN: %s: %s has %d entries on %s. Their minutes are added together. Check in Jamf Pro.\n", \
                name, p[2], entries[k], p[1] > "/dev/stderr"
          }
        }' | sort -t "$(printf '\t')" -k3,3 -k4,4 | tee -a "$RUN_TSV" | wc -l | tr -d ' ')
      echo "[$index/$total] $name: $added row(s)" >&2
      ;;
    no_data)
      echo "[$index/$total] $name: no usage data (not counted as 0 minutes)" >&2
      ;;
    *)
      warn "$name: $note. Not counted as 0 minutes."
      ;;
  esac
}

# 7.2 tsv_to_csv: print the CSV header and the usage rows from the TSV on stdin.
tsv_to_csv() {
  echo "$CSV_HEADER"
  awk -F'\t' -v q="'" "$AWK_CSV"'
    { printf "%s,%s,%s,%s,%s,%s,%s\n", csv($1), csv($2), csv($3), csv($4), $5, csv($6), csv($7) }'
}

# 7.3 status_csv: one CSV row for each computer with no usage data or a failed request, so the CSV
#     lists
# every computer. Date and minutes stay blank (never 0); the app column says why.
status_csv() {
  awk -F'\t' -v q="'" "$AWK_CSV"'
    $3 != "ok" {
      why = ($3 == "no_data") ? "(no usage data)" : "(request failed)"
      printf "%s,%s,,%s,,%s,%s\n", csv($1), csv($2), csv(why), csv($4), csv($5)
    }' "$STATUS_TSV"
}

# 7.4 count_status: count computers by usage state (ok, no_data, failed). For ok computers, a
#     check-in
# state (recent, STALE, unknown) can be given as the second argument. Args: state, [check-in state].
count_status() {
  awk -F'\t' -v s="$1" -v c="${2:-}" '$3 == s && (c == "" || $6 == c) { n++ } END { print n + 0 }' "$STATUS_TSV"
}

# 7.5 summarize_run: print the summary for the rows added since line $1 of RUN_TSV. Per computer and
#     app:
# total foreground minutes, days used, last used date. With more than PER_COMPUTER_TABLE_LIMIT computers,
# print totals per app only. The CSV has the full detail. Args: line number.
summarize_run() {
  local from="$1" rows computers
  if [[ -n "$APP_FILTER" ]]; then
    rank_app "$from"
    return 0
  fi
  rows=$(tail -n +"$((from + 1))" "$RUN_TSV" | awk -F'\t' '
    {
      comp = $1 " (" $2 ")"; day = $3; app = $4; fg = $5 + 0
      key = comp SUBSEP app
      total[key] += fg
      if (fg > 0) {
        dkey = key SUBSEP day
        if (!(dkey in seen)) { seen[dkey] = 1; days[key]++ }
        if (day > last[key]) last[key] = day
      }
    }
    END {
      for (k in total) {
        split(k, parts, SUBSEP)
        printf "%s\t%s\t%d\t%d\t%s\n", parts[1], parts[2], total[k], days[k] + 0, last[k]
      }
    }' | sort -t "$(printf '\t')" -k1,1 -k3,3nr)

  if [[ -z "$rows" ]]; then
    echo "No app usage found in this check."
    return 0
  fi

  computers=$(printf '%s\n' "$rows" | cut -f1 | sort -u | wc -l | tr -d ' ')
  if (( computers <= PER_COMPUTER_TABLE_LIMIT )); then
    printf '%s\n' "$rows" | awk -F'\t' '
      BEGIN { printf "%-26s %-36s %14s %10s %12s\n", "Computer", "App", "Foreground min", "Days used", "Last used" }
      { printf "%-26s %-36s %14s %10s %12s\n", $1, $2, $3, $4, $5 }'
  else
    echo "$computers computers. Showing totals only. Per-computer detail is in the CSV."
  fi

  if (( computers > 1 )); then
    echo
    printf '%s\n' "$rows" \
      | awk -F'\t' '{ total[$2] += $3 } END { for (a in total) printf "%d\t%s\n", total[a], a }' \
      | sort -t "$(printf '\t')" -k1,1nr \
      | awk -F'\t' '
          BEGIN { printf "%-36s %14s\n", "Totals per app, all computers", "Foreground min" }
          { printf "%-36s %14s\n", $2, $1 }'
  fi
}

# 7.6 rank_app: rank the targets for the app filter, least foreground time first, and write
#     SUMMARY_CSV.
# Order: ok and recent check-in, then ok with STALE or unknown check-in, then no data, then failed.
# Computers without usage data show "-" for minutes, so they are never read as 0. Args: line number.
rank_app() {
  local from="$1" targets="$WORK_DIR/rank_targets.tsv" new_rows="$WORK_DIR/rank_rows.tsv"
  local ranked="$WORK_DIR/rank_sorted.tsv" i
  : > "$targets"
  for (( i = 0; i < ${#COMPUTER_NAMES[@]}; i++ )); do
    printf '%s\t%s\n' "${COMPUTER_NAMES[$i]}" "${COMPUTER_IDS[$i]}" >> "$targets"
  done
  tail -n +"$((from + 1))" "$RUN_TSV" > "$new_rows"

  echo "Ranking for $APP_FILTER, least foreground time first. Order: recent check-in with data, then STALE or unknown with data, then no data, then failed."
  echo "0 minutes = not in front during the range, not unused. Checked in = latest Jamf check-in or contact, this Mac's date. STALE = older than $STALE_DAYS days."
  echo "Data thru = latest day with any usage on that computer. Usage after it may not have reached Jamf yet."
  printf '%-5s %-26s %-8s %-12s %14s %10s %12s %-20s %-12s\n' \
    "Rank" "Computer" "ID" "Serial" "Foreground min" "Days used" "Last fg day" "Checked in" "Data thru"

  # Inputs: STATUS_TSV, the target list, and the usage rows.
  awk -F'\t' '
    FILENAME == ARGV[1] { state[$2] = $3; serial[$2] = $4; ckdate[$2] = $5; ckstate[$2] = $6; thru[$2] = $7; next }
    FILENAME == ARGV[2] { name[$2] = $1; order[++n] = $2; next }
    {
      cid = $2; fg = $5 + 0
      total[cid] += fg
      if (fg > 0) {
        dkey = cid SUBSEP $3
        if (!(dkey in seen)) { seen[dkey] = 1; days[cid]++ }
        if ($3 > last[cid]) last[cid] = $3
      }
    }
    END {
      for (i = 1; i <= n; i++) {
        cid = order[i]
        s = (cid in state) ? state[cid] : "failed"
        c = (cid in ckstate) ? ckstate[cid] : "unknown"
        d = (cid in ckdate) ? ckdate[cid] : "unknown"
        sn = (cid in serial) ? serial[cid] : "unknown"
        if (s == "ok" && c == "recent") grp = 0
        else if (s == "ok") grp = 1
        else if (s == "no_data") grp = 2
        else grp = 3
        th = (cid in thru) ? thru[cid] : "-"
        printf "%d\t%d\t%s\t%s\t%d\t%s\t%s\t%s\t%s\t%s\t%s\n", grp, total[cid] + 0, name[cid], cid, \
          days[cid] + 0, (last[cid] == "" ? "-" : last[cid]), s, c, d, sn, th
      }
    }' "$STATUS_TSV" "$targets" "$new_rows" \
    | sort -t "$(printf '\t')" -k1,1n -k2,2n -k3,3 > "$ranked"

  awk -F'\t' '{
        rank++
        mins = ($7 == "ok") ? $2 : "-"
        when = ($7 == "ok") ? $6 : (($7 == "no_data") ? "no data" : "FAILED")
        if ($8 == "recent") checked = $9
        else if ($8 == "STALE") checked = $9 " STALE"
        else checked = "unknown"
        printf "%-5s %-26s %-8s %-12s %14s %10s %12s %-20s %-12s\n", rank ".", $3, $4, $10, mins, $5, when, checked, $11
      }' "$ranked"

  awk -F'\t' -v q="'" "$AWK_CSV"'
    BEGIN {
      print "rank,computer,computer_id,serial_number,usage_state,foreground_minutes,days_used,last_foreground_day,check_in_date,check_in_state,usage_through"
    }
    {
      ok = ($7 == "ok")
      lastday = (ok && $6 != "-") ? csv($6) : ""
      thru = ($11 == "-") ? "" : csv($11)
      printf "%d,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n", NR, csv($3), csv($4), csv($10), csv($7), \
        (ok ? $2 : ""), (ok ? $5 : ""), lastday, csv($9), csv($8), thru
    }' "$ranked" > "$SUMMARY_CSV"
}

# 7.7 report_filter_matches: when the app filter matched nothing, say so and list similar app names.
# Without this, a typo makes every computer show 0 minutes. Args: line number.
report_filter_matches() {
  local before="$1" similar base
  [[ -n "$APP_FILTER" ]] || return 0
  (( $(tail -n +"$((before + 1))" "$RUN_TSV" | wc -l) == 0 )) || return 0
  (( $(count_status ok) > 0 )) || return 0

  base="${APP_FILTER%.app}"
  echo
  warn "No computer with usage data has $APP_FILTER. Check the spelling. Every 0 above is for an app that was not found."
  similar=$(sort -u "$APP_NAMES_FILE" | grep -i -F -- "$base" | head -n 10)
  if [[ -n "$similar" ]]; then
    echo "App names that contain \"$base\":"
    awk '{ print "  " $0 }' <<< "$similar"
  elif [[ -s "$APP_NAMES_FILE" ]]; then
    echo "App names seen in this check (first 15):"
    sort -u "$APP_NAMES_FILE" | head -n 15 | awk '{ print "  " $0 }'
  fi
}

# 7.8 print_state_counts: print how many computers had data, no data, or failed, and what to check.
print_state_counts() {
  local ok no failed stale unknown
  ok=$(count_status ok)
  no=$(count_status no_data)
  failed=$(count_status failed)
  stale=$(count_status ok STALE)
  unknown=$(count_status ok unknown)
  echo
  echo "Computers: $ok with usage data, $no with no usage data, $failed failed."
  if (( ok > 0 && (stale > 0 || unknown > 0) )); then
    echo "Of the $ok with usage data: $stale STALE (no check-in in $STALE_DAYS days), $unknown with check-in unknown."
    echo "A 0 on a STALE or unknown computer may only mean it was offline. Check it before you decide."
  fi
  if (( no > 0 || failed > 0 )); then
    echo "Computers with no data or a failed request are not 0 minutes. Check them before you decide."
  fi
  if (( ${#SKIPPED_NAMES[@]} > 0 )); then
    echo "Not found and skipped: ${SKIPPED_NAMES[*]}"
  fi
}

# 7.9 retry_failed: retry each computer whose usage request failed, once. Its failed line is removed
# first, so each computer has one status line per check. Args: start date, end date, total computers.
retry_failed() {
  local start="$1" end="$2" total="$3" i failed before after
  before=$(count_status failed)
  (( before > 0 )) || return 0

  failed=$(awk -F'\t' '$3 == "failed" { print $2 }' "$STATUS_TSV")
  awk -F'\t' '$3 != "failed"' "$STATUS_TSV" > "$WORK_DIR/status_tmp.tsv" &&
    mv "$WORK_DIR/status_tmp.tsv" "$STATUS_TSV"

  echo >&2
  echo "Retrying $before computer(s) whose usage request failed..." >&2
  for (( i = 0; i < total; i++ )); do
    if grep -q -x -F -- "${COMPUTER_IDS[$i]}" <<< "$failed"; then
      report_computer "$((i + 1))" "${COMPUTER_NAMES[$i]}" "${COMPUTER_IDS[$i]}" "$start" "$end" "$total"
    fi
  done
  after=$(count_status failed)
  echo "Retry: $((before - after)) recovered, $after still failed." >&2
}

# 7.10 run_report: run one check for the current targets, then show the summary and write this
#     check's CSV.
run_report() {
  local start end total i before after sfx=""

  CHECK_NUM=$((CHECK_NUM + 1))
  (( CHECK_NUM > 1 )) && sfx="_$CHECK_NUM"
  CHECK_CSV="$RUN_DIR/app_usage_report$sfx.csv"
  SUMMARY_CSV="$RUN_DIR/app_usage_summary$sfx.csv"
  STATUS_TSV="$WORK_DIR/status_$CHECK_NUM.tsv"
  : > "$STATUS_TSV"
  APP_NAMES_FILE="$WORK_DIR/app_names_$CHECK_NUM.txt"
  : > "$APP_NAMES_FILE"

  start=$(date -v-"${DAYS_BACK}"d +%Y-%m-%d)
  end=$(date +%Y-%m-%d)
  STALE_CUTOFF=$(date -v-"${STALE_DAYS}"d +%Y-%m-%d)

  total=${#COMPUTER_NAMES[@]}
  before=$(wc -l < "$RUN_TSV" | tr -d ' ')
  mkdir -p "$RAW_DIR"

  echo "Foreground minutes, $start to $end, $total computer(s), app: ${APP_FILTER:-all apps}."
  echo "Foreground minutes = minutes the app was in front on that computer, per day. Per computer, not per person."
  echo
  ensure_inventory
  if (( total > LARGE_GROUP_THRESHOLD )); then
    echo "Large group: $total computers. Each computer is checked one at a time, so this can take a long time. Progress is shown below."
    echo
  fi

  for (( i = 0; i < total; i++ )); do
    report_computer "$((i + 1))" "${COMPUTER_NAMES[$i]}" "${COMPUTER_IDS[$i]}" "$start" "$end" "$total"
  done
  retry_failed "$start" "$end" "$total"

  { tail -n +"$((before + 1))" "$RUN_TSV" | tsv_to_csv; status_csv; } > "$CHECK_CSV"

  echo
  summarize_run "$before"
  report_filter_matches "$before"
  print_state_counts

  after=$(wc -l < "$RUN_TSV" | tr -d ' ')
  echo
  echo "Rows added: $(( after - before ))    CSV: $CHECK_CSV"
  if [[ -n "$APP_FILTER" ]]; then echo "Summary, one row per computer: $SUMMARY_CSV"; fi
}


# ============================================================================
# 8. Main
# ============================================================================
# 8.1 cleanup: runs on exit. Revokes the token, removes temporary files, and, when running as root,
# hands the results folder back to the user it belongs to.
cleanup() {
  if [[ -n "$TOKEN" ]]; then
    revoke_token "$TOKEN"
    TOKEN=""
  fi
  rm -rf "$WORK_DIR"
  if (( EUID == 0 )) && [[ -n "$RUN_USER" && -n "$RUN_DIR" && -d "$RUN_DIR" ]]; then
    chown -R "$RUN_USER" "$RUN_DIR" 2>/dev/null
  fi
}

# 8.2 run_user_for: print the user the results belong to. As root that is SUDO_USER, or else the
# signed-in console user. Args: effective user ID, current user, SUDO_USER, console user.
run_user_for() {
  if (( $1 != 0 )); then printf '%s' "$2"; else printf '%s' "${3:-$4}"; fi
}

# 8.3 home_of: print a user's home folder from the directory service, or /Users/name if that fails.
# Args: user name.
home_of() {
  local home
  home=$(dscl . -read "/Users/$1" NFSHomeDirectory 2>/dev/null | awk '{ print $2 }')
  printf '%s' "${home:-/Users/$1}"
}

# 8.4 main: the whole session. Connect, ask, check, and end.
main() {
  RUN_USER=$(run_user_for "$EUID" "$(id -un)" "${SUDO_USER:-}" "$(stat -f %Su /dev/console)")
  [[ -n "$RUN_USER" && "$RUN_USER" != root ]] ||
    fail "No signed-in user found to save the results for. Log in to the Mac, then run again." 2
  RUN_HOME="$(home_of "$RUN_USER")"
  DEFAULT_SAVE_BASE="$RUN_HOME/Desktop"

  check_settings
  check_tools

  prompt_url
  prompt_auth

  # The token is checked before anything else is asked or sent.
  TOKEN=$(get_token) || exit $?
  write_bearer_conf "$BEARER_CONF" "$TOKEN"
  validate_token
  echo "✓ Reached Jamf Pro at $JAMF_URL. Token obtained and validated."
  check_app_usage_collection
  echo

  ask_targets
  prompt_app_filter
  prompt_range
  prompt_output

  while true; do
    (( CHECK_NUM == 0 )) || replace_token
    run_report
    ask_again || break
    # Keep the token, the look-back range and the save folder. Ask the rest again.
    TARGET_MODE=""
    ID_TYPE=""
    TARGETS=""
    APP_FILTER=""
    ask_targets
    prompt_app_filter
  done

  echo
  echo "Results in $RUN_DIR. Raw XML in $RAW_DIR/."
  echo "The results contain serial numbers, computer names and app usage. Move or delete the folder when you no longer need it."
  echo "app_usage_check.sh version $SCRIPT_VERSION"
}

# Run main unless a test has set APP_USAGE_CHECK_SOURCED=1 and loaded this file to call its helpers.
if [[ -z "${APP_USAGE_CHECK_SOURCED:-}" ]]; then
  main "$@"
fi
