# shellcheck shell=bash
# shellcheck disable=SC2034  # config variables are read by the scripts that source this file
# gh-agent-lib.sh - shared code for git-credential-gh-agent, gh-agent,
# create-app.sh, new-repo, new-stage, prepare-publish, push-folder.sh,
# acceptance-test.sh,
# agent-identity.sh, check-isolation.sh, fill-rulesets.sh and the two scripts
# that run in GitHub Actions: admin-repo/scripts/create-repo.sh and
# public-repo/.github/publish/publish-run.sh. Sourced, never executed.
#
# Targets macOS defaults: bash 3.2, BSD date/sed, LibreSSL/OpenSSL `openssl`.
# Optional: jq (preferred) or python3 for JSON parsing.
#
# No environment variable changes where the scripts connect or which config
# they read. The only exception is test-only: the block between the two
# marker lines below. prepare-publish-workflow.sh removes that block from
# the copy of this file that goes into a public repository (v5.1): the
# library that runs next to the publisher key holds no test mode at all.

GA_API_VERSION="2022-11-28"
GA_REFRESH_MARGIN=300   # refresh when fewer than 5 minutes remain
# Every curl call of the kit is made by ga_api, with these limits (v5.2): a
# server that does not answer ends as status 000, never as a script that hangs.
GA_CONNECT_TIMEOUT=15   # seconds to connect
GA_MAX_TIME=60          # seconds for one whole call

# Directory of this library, symlinks resolved (bash 3.2: no readlink -f).
ga_lib_dir() {
  local src="${BASH_SOURCE[0]}" link
  while [ -L "$src" ]; do
    link="$(readlink "$src")"
    case "$link" in /*) src="$link" ;; *) src="$(dirname "$src")/$link" ;; esac
  done
  (cd "$(dirname "$src")" && pwd)
}
GA_LIB_DIR="$(ga_lib_dir)"

# Production values. Nothing outside the test-only block changes them.
GA_TEST_MODE=0
GA_HTTP_OK=0
GA_CURL_PROTO="=https"
GA_CONFIG_FILE="${HOME}/.config/gh-agent-kit/config"
GA_API_URL="https://api.github.com"
GA_WEB_URL="https://github.com"
# Base URL of git remotes.
GA_GIT_URL="https://github.com"
# ga_test_value NAME DEFAULT -> DEFAULT (redefined in test mode only).
ga_test_value() { printf '%s\n' "$2"; }


GA_GIT_PROTOCOL="${GA_GIT_URL%%://*}"
GA_GIT_HOST="${GA_GIT_URL#*://}"; GA_GIT_HOST="${GA_GIT_HOST%%/*}"
GA_DEFAULTS_FILE="${GA_LIB_DIR}/defaults.conf"

# Config values: no defaults here. ga_load_config reads defaults.conf (the
# single source of defaults), then the personal config.
OWNER=""; OWNER_TYPE=""; APP_NAME=""; APP_ID=""; CLIENT_ID=""; APP_SLUG=""
INSTALLATION_ID=""; PRIVATE_KEY_PATH=""; TOKEN_CACHE_PATH=""
AGENT_COMMIT_NAME=""; AGENT_COMMIT_EMAIL=""; MANUAL_COMMIT_NAME=""
ADMIN_OWNER=""; ADMIN_OWNER_TYPE=""; ADMIN_REPO=""; ADMIN_REF=""
AGENT_NOTES_FILE=""; AGENT_SETTINGS_FILE=""
PUBLIC_REPOS_FILE=""; PUBLIC_CHECK_API=""
STAGE_REPO_SUFFIX=""; STAGE_REMOTE_NAME=""; PUBLISH_WORKFLOW_REF=""
PUBLISH_BRANCH=""; PUBLISH_ENVIRONMENT=""; PUBLISH_MAINTENANCE_ENVIRONMENT=""; PUBLISH_REVIEWER=""
STAGE_PUBLISH_REF_PREFIX=""; STAGE_PUBLIC_REF_PREFIX=""
FORBIDDEN_SUBSTRINGS=""; FORBIDDEN_WORDS=""; LOCK_PUBLIC_RULESET=""
GA_DEFAULTS_LOADED=0

GA_LOCK_HELD=0
ga_die() {
  printf '%s: %s\n' "${GA_PROG:-gh-agent}" "$*" >&2
  [ "$GA_LOCK_HELD" = "1" ] && ga_unlock
  exit 1
}
ga_warn() { printf '%s: %s\n' "${GA_PROG:-gh-agent}" "$*" >&2; }

# Expand a leading "~/" or "$HOME/" in a path.
ga_expand_path() {
  # shellcheck disable=SC2088,SC2016  # literal "~/" and "$HOME/" prefixes are matched on purpose
  case "$1" in
    "~") printf '%s\n' "$HOME" ;;
    "~/"*) printf '%s/%s\n' "$HOME" "${1#\~/}" ;;
    '$HOME/'*) printf '%s/%s\n' "$HOME" "${1#\$HOME/}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# ga_load_config [FILE]: parse KEY=VALUE lines. The file is data: it is never
# sourced or evaluated. Unknown keys (such as the removed PUBLISH_METHOD,
# PUBLISH_REVOKE, PUBLISH_CLIENT_SECRET_PATH, AGENT_INSTALL_SCOPE and
# STAGE_REQUEST_BRANCH) are
# ignored. Surrounding single or double quotes are
# removed. The first call reads defaults.conf before FILE (default: the
# personal config).
ga_load_config() {
  local file="${1:-$GA_CONFIG_FILE}"
  if [ "$GA_DEFAULTS_LOADED" = "0" ]; then
    [ -f "$GA_DEFAULTS_FILE" ] || ga_die "defaults file missing: $GA_DEFAULTS_FILE (reinstall with install.sh)"
    GA_DEFAULTS_LOADED=1
    ga_parse_config "$GA_DEFAULTS_FILE"
  fi
  ga_parse_config "$file"
}

ga_parse_config() {
  local file="$1" line key value
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) continue ;; esac
    key="${line%%=*}"
    value="${line#*=}"
    key="$(printf '%s' "$key" | tr -d '[:space:]')"
    # trim surrounding whitespace
    value="$(printf '%s' "$value" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    case "$value" in
      \"*\") value="${value#\"}"; value="${value%\"}" ;;
      \'*\') value="${value#\'}"; value="${value%\'}" ;;
    esac
    case "$key" in
      OWNER) OWNER="$value" ;;
      OWNER_TYPE) OWNER_TYPE="$(ga_lower "$value")" ;;
      APP_NAME) APP_NAME="$value" ;;
      APP_ID) APP_ID="$value" ;;
      CLIENT_ID) CLIENT_ID="$value" ;;
      APP_SLUG) APP_SLUG="$value" ;;
      INSTALLATION_ID) INSTALLATION_ID="$value" ;;
      PRIVATE_KEY_PATH) PRIVATE_KEY_PATH="$(ga_expand_path "$value")" ;;
      TOKEN_CACHE_PATH) TOKEN_CACHE_PATH="$(ga_expand_path "$value")" ;;
      AGENT_COMMIT_NAME) AGENT_COMMIT_NAME="$value" ;;
      AGENT_COMMIT_EMAIL) AGENT_COMMIT_EMAIL="$value" ;;
      MANUAL_COMMIT_NAME) MANUAL_COMMIT_NAME="$value" ;;
      ADMIN_OWNER) ADMIN_OWNER="$value" ;;
      ADMIN_OWNER_TYPE) ADMIN_OWNER_TYPE="$(ga_lower "$value")" ;;
      ADMIN_REPO) ADMIN_REPO="$value" ;;
      ADMIN_REF) ADMIN_REF="$value" ;;
      AGENT_NOTES_FILE) AGENT_NOTES_FILE="$value" ;;
      AGENT_SETTINGS_FILE) AGENT_SETTINGS_FILE="$value" ;;
      PUBLIC_REPOS_FILE) PUBLIC_REPOS_FILE="$(ga_expand_path "$value")" ;;
      PUBLIC_CHECK_API) PUBLIC_CHECK_API="$value" ;;
      STAGE_REPO_SUFFIX) STAGE_REPO_SUFFIX="$value" ;;
      STAGE_REMOTE_NAME) STAGE_REMOTE_NAME="$value" ;;
      PUBLISH_WORKFLOW_REF) PUBLISH_WORKFLOW_REF="$value" ;;
      PUBLISH_BRANCH) PUBLISH_BRANCH="$value" ;;
      PUBLISH_ENVIRONMENT) PUBLISH_ENVIRONMENT="$value" ;;
      PUBLISH_REVIEWER) PUBLISH_REVIEWER="$value" ;;
      PUBLISH_MAINTENANCE_ENVIRONMENT) PUBLISH_MAINTENANCE_ENVIRONMENT="$value" ;;
      STAGE_PUBLISH_REF_PREFIX) STAGE_PUBLISH_REF_PREFIX="$value" ;;
      STAGE_PUBLIC_REF_PREFIX) STAGE_PUBLIC_REF_PREFIX="$value" ;;
      FORBIDDEN_SUBSTRINGS) FORBIDDEN_SUBSTRINGS="$value" ;;
      FORBIDDEN_WORDS) FORBIDDEN_WORDS="$value" ;;
      LOCK_PUBLIC_RULESET) LOCK_PUBLIC_RULESET="$value" ;;
    esac
  done < "$file"
}

# Set KEY=VALUE in the config file (replace the line or append). Keeps 600.
ga_config_set() {
  local key="$1" value="$2" file="${3:-$GA_CONFIG_FILE}" tmp
  mkdir -p "$(dirname "$file")"
  [ -f "$file" ] || { (umask 077; : > "$file"); }
  tmp="$(mktemp "${file}.XXXXXX")"
  chmod 600 "$tmp"
  awk -v k="$key" -v v="$value" '
    BEGIN { done = 0 }
    $0 ~ "^[[:space:]]*" k "[[:space:]]*=" { if (!done) { print k "=" v; done = 1 }; next }
    { print }
    END { if (!done) print k "=" v }
  ' "$file" > "$tmp"
  mv "$tmp" "$file"
  chmod 600 "$file"
}

ga_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# ga_kv_get FILE KEY [DEFAULT] - value of the last "KEY=VALUE" line of a
# data file (comments and blank lines ignored; never sourced). Prints DEFAULT
# when the key is absent or empty.
ga_kv_get() {
  local file="$1" key="$2" def="${3:-}" v
  [ -f "$file" ] || ga_die "data file not found: $file"
  key="$(printf '%s' "$key" | sed 's/\./\\./g')"   # a "." in a key is literal
  v="$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$file" | tail -n 1 | sed 's/[[:space:]]*$//')"
  case "$v" in \"*\") v="${v#\"}"; v="${v%\"}" ;; esac
  printf '%s\n' "${v:-$def}"
}

ga_check_owner() {
  case "$OWNER_TYPE" in org|user) ;; *) ga_die "OWNER_TYPE must be 'org' or 'user' (got '$OWNER_TYPE')" ;; esac
  case "$OWNER" in ''|-*|*[!A-Za-z0-9-]*) ga_die "invalid GitHub account name: '$OWNER'" ;; esac
}

# The admin repository lives in another account than OWNER (by default the
# owner's personal account), where the agent App is not installed.
ga_check_admin_owner() {
  case "$ADMIN_OWNER_TYPE" in org|user) ;; *) ga_die "ADMIN_OWNER_TYPE must be 'org' or 'user' (got '$ADMIN_OWNER_TYPE')" ;; esac
  case "$ADMIN_OWNER" in ''|your-personal-login|-*|*[!A-Za-z0-9-]*) ga_die "ADMIN_OWNER is not set or invalid in $GA_CONFIG_FILE: '$ADMIN_OWNER'" ;; esac
  [ "$(ga_lower "$ADMIN_OWNER")" != "$(ga_lower "$OWNER")" ] || ga_die "ADMIN_OWNER must be another account than OWNER ($OWNER)"
  case "$ADMIN_REPO" in ''|.|..|*[!A-Za-z0-9._-]*) ga_die "invalid ADMIN_REPO in $GA_CONFIG_FILE" ;; esac
}


# ga_repo_from_path PATH -> "owner/name" in lower case, from the path git
# sends to a credential helper ("owner/site.git"); return 1 if none.
# Exactly two segments (v5.1): a path with more, with an empty segment, with
# "." or "..", or with a character outside the name set is refused, so that
# "owner/private/../public.git" can never be read as "owner/private".
ga_repo_from_path() {
  local p="${1#/}" owner name
  case "$p" in ''|*/*/*|/*|*/) return 1 ;; esac
  case "$p" in */*) ;; *) return 1 ;; esac
  owner="${p%%/*}"; name="${p#*/}"; name="${name%.git}"
  case "$owner" in ''|-*|*[!A-Za-z0-9-]*) return 1 ;; esac
  case "$name" in ''|.|..|*[!A-Za-z0-9._-]*) return 1 ;; esac
  ga_lower "$owner/$name"; printf '\n'
}

# ga_repo_listed_public owner/name -> 0 if the data file PUBLIC_REPOS_FILE
# lists it ("owner/name" per line, "#" comments, case ignored).
ga_repo_listed_public() {
  local want line
  want="$(ga_lower "$1")"
  [ -f "$PUBLIC_REPOS_FILE" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    line="${line%.git}"
    [ -n "$line" ] || continue
    [ "$line" = "$want" ] && return 0
  done < "$PUBLIC_REPOS_FILE"
  return 1
}

# ga_words_ok TEXT -> 0 if TEXT holds none of the words that must not reach
# GitHub (DECISIONS.md 7.3). The list is data: FORBIDDEN_SUBSTRINGS (found
# anywhere in a word) and FORBIDDEN_WORDS (found as whole words only), both
# from defaults.conf. It is never written into this file or into any file
# that goes to GitHub. Case is ignored (ASCII letters); every character that
# is not an ASCII letter or digit separates words. tr and grep run with
# LC_ALL=C (v5.2), so the result does not depend on the locale and bytes
# that are not valid text cannot make a tool stop. A list entry this
# function cannot handle (anything but ASCII letters and digits) is an
# error, never skipped. What it does not catch is listed in the README
# (look-alike characters, separators inside a word, other names).
# Needs ga_load_config first.
ga_words_list() {  # the checked list, lower case, one entry per word; dies on a bad entry
  local w
  [ -n "${FORBIDDEN_SUBSTRINGS}${FORBIDDEN_WORDS}" ] || ga_die "the list of words that must not reach GitHub is empty (FORBIDDEN_SUBSTRINGS and FORBIDDEN_WORDS in $GA_DEFAULTS_FILE)"
  for w in $FORBIDDEN_SUBSTRINGS $FORBIDDEN_WORDS; do
    case "$w" in *[!A-Za-z0-9]*) ga_die "an entry of FORBIDDEN_SUBSTRINGS or FORBIDDEN_WORDS holds a character other than a letter (a-z) or a digit: the check cannot handle it, and it is not skipped. Correct the list in $GA_DEFAULTS_FILE or the personal config" ;; esac
  done
}
ga_words_ok() {
  local t w
  ga_words_list
  t=" $(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -c 'a-z0-9' ' ') "
  for w in $(printf '%s' "$FORBIDDEN_SUBSTRINGS" | LC_ALL=C tr '[:upper:]' '[:lower:]'); do
    case "$t" in *"$w"*) return 1 ;; esac
  done
  for w in $(printf '%s' "$FORBIDDEN_WORDS" | LC_ALL=C tr '[:upper:]' '[:lower:]'); do
    case "$t" in *" $w "*) return 1 ;; esac
  done
  return 0
}

# ga_words_hits (stdin = text) -> prints the numbers of the lines that hold
# one of those words (same list, same rules as ga_words_ok), one per line;
# nothing if no line does. Never prints a word.
ga_words_hits() {
  local w pat=""
  ga_words_list
  for w in $(printf '%s' "$FORBIDDEN_SUBSTRINGS" | LC_ALL=C tr '[:upper:]' '[:lower:]'); do pat="${pat:+$pat|}${w}"; done
  for w in $(printf '%s' "$FORBIDDEN_WORDS" | LC_ALL=C tr '[:upper:]' '[:lower:]'); do pat="${pat:+$pat|}(^| )${w}( |\$)"; done
  LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -c 'a-z0-9\n' ' ' | { LC_ALL=C grep -n -E -- "$pat" || true; } | cut -d: -f1
}

# ga_check_repo_name NAME -> 0 if NAME is a plain repository name.
ga_check_repo_name() {
  case "$1" in ''|.|..|-*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ "${#1}" -le 100 ]
}

# ga_stage_name NAME -> name of the private holding repository of the public
# repository NAME (NAME + STAGE_REPO_SUFFIX, a data value).
ga_stage_name() {
  case "$STAGE_REPO_SUFFIX" in ''|*[!A-Za-z0-9._-]*) ga_die "STAGE_REPO_SUFFIX is empty or invalid: '$STAGE_REPO_SUFFIX'" ;; esac
  ga_check_repo_name "$1" || ga_die "invalid repository name: $1"
  case "$1" in *"$STAGE_REPO_SUFFIX") ga_die "$1 already ends in '$STAGE_REPO_SUFFIX': name the public repository, not its holding repository" ;; esac
  ga_check_repo_name "${1}${STAGE_REPO_SUFFIX}" || ga_die "holding repository name too long: ${1}${STAGE_REPO_SUFFIX}"
  printf '%s%s\n' "$1" "$STAGE_REPO_SUFFIX"
}

# ga_check_branch_name NAME -> 0 if NAME is acceptable as a branch to publish:
# letters, digits, . _ / - only; at most 100 characters; no leading "-", "/"
# or "."; no "..", "//", "/." ; no trailing "/", "." or ".lock"; not "HEAD"
# and not starting with "refs/" (so a tag ref can never be named).
ga_check_branch_name() {
  case "$1" in
    ''|*[!A-Za-z0-9._/-]*|-*|/*|.*|*..*|*//*|*/.*|*/|*.|*.lock|*.lock/*|HEAD|refs/*|refs) return 1 ;;
  esac
  [ "${#1}" -le 100 ]
}

# ga_check_sha VALUE -> 0 if VALUE is a full commit id: 40 lower-case hex digits.
ga_check_sha() {
  case "$1" in *[!0-9a-f]*|'') return 1 ;; esac
  [ "${#1}" -eq 40 ]
}

# REST path of the App's installation on OWNER (needs a JWT).
ga_installation_path() {
  if [ "$OWNER_TYPE" = "org" ]; then printf '/orgs/%s/installation\n' "$OWNER"
  else printf '/users/%s/installation\n' "$OWNER"; fi
}


# ---------------------------------------------------------------- JSON
# ga_json_get PATH  (stdin = JSON). PATH is dotted, e.g. "plan.name".
# Prints the value (strings unescaped) or nothing. jq -> python3 -> sed.
ga_json_get() {
  local path="$1"
  if command -v jq >/dev/null 2>&1; then
    # Not "// empty": that would also drop a false value.
    jq -r --arg p "$path" 'getpath($p | split(".")) | if . == null then empty elif type == "object" or type == "array" then tojson else tostring end'
  elif command -v python3 >/dev/null 2>&1 && python3 -I -c 'import json' >/dev/null 2>&1; then
    python3 -I -c '
import json, sys
p = sys.argv[1].split(".")
try:
    v = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
for k in p:
    if isinstance(v, dict) and k in v:
        v = v[k]
    else:
        sys.exit(0)
if v is None:
    sys.exit(0)
if isinstance(v, (dict, list)):
    print(json.dumps(v))
elif isinstance(v, bool):
    print("true" if v else "false")
else:
    print(v)
' "$path"
  else
    # Last resort: flat top-level keys only, first match, simple values.
    case "$path" in *.*) return 0 ;; esac
    { tr -d '\n'; echo; } | sed -n \
      -e "s/.*\"$path\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" \
      -e "t" \
      -e "s/.*\"$path\"[[:space:]]*:[[:space:]]*\\([-0-9][0-9]*\\).*/\\1/p" \
      -e "t" \
      -e "s/.*\"$path\"[[:space:]]*:[[:space:]]*true.*/true/p" \
      -e "t" \
      -e "s/.*\"$path\"[[:space:]]*:[[:space:]]*false.*/false/p" \
      | sed -e 's/\\n/\
/g' -e 's/\\\//\//g'
  fi
}

# ga_json_str TEXT -> TEXT as a JSON string literal (with quotes). Control
# characters are refused (return 1), so only \\ and " need escaping.
ga_json_str() {
  case "$1" in *[[:cntrl:]]*) return 1 ;; esac
  printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
}

ga_have_json_parser() {
  command -v jq >/dev/null 2>&1 && return 0
  command -v python3 >/dev/null 2>&1 && python3 -I -c 'import json' >/dev/null 2>&1
}

# ---------------------------------------------------------------- time
ga_now() { date -u +%s; }

# ISO 8601 UTC ("2016-07-11T22:14:10Z") -> epoch seconds. BSD, GNU, python3.
ga_iso_to_epoch() {
  local s="$1" out
  if out="$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$s" '+%s' 2>/dev/null)" && [ -n "$out" ]; then
    printf '%s\n' "$out"; return 0
  fi
  if out="$(date -u -d "$s" '+%s' 2>/dev/null)" && [ -n "$out" ]; then
    printf '%s\n' "$out"; return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -I -c 'import sys,calendar,time; print(calendar.timegm(time.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ")))' "$s" 2>/dev/null && return 0
  fi
  return 1
}

# ---------------------------------------------------------------- JWT
ga_b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# ga_jwt ISSUER KEYFILE -> prints an RS256 JWT valid for 9 minutes.
# iat = now-60 (clock drift), exp = now+540 (docs: no more than 10 min ahead).
ga_jwt() {
  local iss="$1" key="$2" now iat exp header payload sig
  [ -r "$key" ] || ga_die "private key not readable: $key"
  now="$(ga_now)"
  iat=$((now - 60))
  exp=$((now + 540))
  header="$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | ga_b64url)"
  payload="$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' "$iat" "$exp" "$iss" | ga_b64url)"
  sig="$(printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -binary -sign "$key" | ga_b64url)"
  [ -n "$sig" ] || ga_die "signing the JWT failed (check $key)"
  printf '%s.%s.%s\n' "$header" "$payload" "$sig"
}

ga_jwt_issuer() {
  if [ -n "$CLIENT_ID" ]; then printf '%s\n' "$CLIENT_ID"
  elif [ -n "$APP_ID" ]; then printf '%s\n' "$APP_ID"
  else ga_die "neither CLIENT_ID nor APP_ID is set in $GA_CONFIG_FILE (run create-app.sh)"
  fi
}

# ---------------------------------------------------------------- HTTP
# ga_api METHOD PATH BEARER [BODYFILE]
# Writes the response body to $GA_RESP (a private temp file) and the HTTP
# status to $GA_STATUS. Call it directly, not inside $(...), so both globals
# survive. The bearer value is passed to curl on stdin (-K -), never in argv.
# Time limits: GA_CONNECT_TIMEOUT and GA_MAX_TIME; a call that runs into one
# gives status 000.
GA_RESP=""
GA_STATUS=""
ga_api() {
  local method="$1" path="$2" bearer="$3" body="${4:-}" code
  [ -n "$GA_RESP" ] || { GA_RESP="$(mktemp "${TMPDIR:-/tmp}/gh-agent.XXXXXX")"; chmod 600 "$GA_RESP"; }
  : > "$GA_RESP"
  set -- --proto "$GA_CURL_PROTO" --connect-timeout "$GA_CONNECT_TIMEOUT" --max-time "$GA_MAX_TIME" \
    -sS -X "$method" -o "$GA_RESP" -w '%{http_code}' \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: ${GA_API_VERSION}" \
    -H "User-Agent: gh-agent-kit"
  if [ -n "$body" ]; then
    set -- "$@" -H "Content-Type: application/json" --data-binary "@${body}"
  fi
  if [ -n "$bearer" ]; then
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$bearer" | curl -q -K - "$@" "${GA_API_URL}${path}")" || code="000"
  else
    code="$(curl -q "$@" "${GA_API_URL}${path}" < /dev/null)" || code="000"
  fi
  GA_STATUS="$code"
}

ga_cleanup_resp() { [ -n "$GA_RESP" ] && rm -f "$GA_RESP"; GA_RESP=""; }

ga_api_error() {
  local code="$1" msg=""
  [ -s "$GA_RESP" ] && msg="$(ga_json_get message < "$GA_RESP" 2>/dev/null || true)"
  printf 'HTTP %s%s' "$code" "${msg:+: $msg}"
}

# ---------------------------------------------------------------- token
# Cache file: line 1 = expiry (epoch seconds), line 2 = token. Mode 600.
ga_read_cache() {
  # sets GA_CACHED_EXP and GA_CACHED_TOKEN; returns 1 if absent/invalid
  GA_CACHED_EXP=""; GA_CACHED_TOKEN=""
  [ -f "$TOKEN_CACHE_PATH" ] || return 1
  { IFS= read -r GA_CACHED_EXP && IFS= read -r GA_CACHED_TOKEN; } < "$TOKEN_CACHE_PATH" || return 1
  case "$GA_CACHED_EXP" in ''|*[!0-9]*) return 1 ;; esac
  [ -n "$GA_CACHED_TOKEN" ] || return 1
  return 0
}

ga_cache_fresh() {
  ga_read_cache || return 1
  [ $((GA_CACHED_EXP - $(ga_now))) -gt "$GA_REFRESH_MARGIN" ]
}

# Portable lock (no flock on macOS): mkdir is atomic. Stale after 60 s.
ga_lock() {
  local lock="${TOKEN_CACHE_PATH}.lock" i=0 mtime dir
  dir="$(dirname "$TOKEN_CACHE_PATH")"
  [ -d "$dir" ] || (umask 077; mkdir -p "$dir") || ga_die "cannot create $dir"
  while ! mkdir "$lock" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 100 ]; then  # ~20 s
      mtime="$(stat -c %Y "$lock" 2>/dev/null || stat -f %m "$lock" 2>/dev/null || echo 0)"
      case "$mtime" in ''|*[!0-9]*) mtime=0 ;; esac
      if [ $(( $(ga_now) - mtime )) -gt 60 ]; then
        rmdir "$lock" 2>/dev/null || true; i=0; continue
      fi
      ga_die "token cache is locked: $lock"
    fi
    sleep 0.2
  done
  GA_LOCK_HELD=1
}
ga_unlock() { GA_LOCK_HELD=0; rmdir "${TOKEN_CACHE_PATH}.lock" 2>/dev/null || true; }

# GA_TOKEN_REPO (v5): when a script sets it to a repository name before
# ga_get_token, the token is requested for that single repository only (the
# "repositories" body parameter of the token call) and cached in its own
# file, TOKEN_CACHE_PATH.d/NAME. Empty: a token for the whole installation.
GA_TOKEN_REPO=""
ga_fetch_token() {
  local iss jwt code token expires_at exp tmp dir body=""
  [ -n "$INSTALLATION_ID" ] || ga_die "INSTALLATION_ID is not set in $GA_CONFIG_FILE (run create-app.sh)"
  iss="$(ga_jwt_issuer)"
  jwt="$(ga_jwt "$iss" "$PRIVATE_KEY_PATH")"
  if [ -n "$GA_TOKEN_REPO" ]; then
    ga_check_repo_name "$GA_TOKEN_REPO" || { ga_warn "invalid repository name for a token"; return 1; }
    body="$(mktemp "${TMPDIR:-/tmp}/gh-agent.XXXXXX")"
    printf '{"repositories":["%s"]}' "$GA_TOKEN_REPO" > "$body"
  fi
  ga_api POST "/app/installations/${INSTALLATION_ID}/access_tokens" "$jwt" "$body"
  [ -z "$body" ] || rm -f "$body"
  code="$GA_STATUS"
  if [ "$code" != "201" ]; then
    ga_warn "installation token request failed: $(ga_api_error "$code")"
    ga_cleanup_resp; return 1
  fi
  token="$(ga_json_get token < "$GA_RESP")"
  expires_at="$(ga_json_get expires_at < "$GA_RESP")"
  ga_cleanup_resp
  [ -n "$token" ] || { ga_warn "no token in API response"; return 1; }
  exp="$(ga_iso_to_epoch "$expires_at")" || exp=$(( $(ga_now) + 3000 ))  # API: 1 h
  dir="$(dirname "$TOKEN_CACHE_PATH")"
  (umask 077; mkdir -p "$dir")
  tmp="$(mktemp "${TOKEN_CACHE_PATH}.XXXXXX")"
  chmod 600 "$tmp"
  printf '%s\n%s\n' "$exp" "$token" > "$tmp"
  mv "$tmp" "$TOKEN_CACHE_PATH"
  chmod 600 "$TOKEN_CACHE_PATH"
  GA_CACHED_EXP="$exp"; GA_CACHED_TOKEN="$token"
}

# Ensure GA_CACHED_TOKEN/GA_CACHED_EXP hold a token with > 5 min left.
ga_get_token() {
  ga_load_config
  if [ -n "$GA_TOKEN_REPO" ]; then
    case "$TOKEN_CACHE_PATH" in
      *".d/${GA_TOKEN_REPO}") ;;
      *) TOKEN_CACHE_PATH="${TOKEN_CACHE_PATH}.d/${GA_TOKEN_REPO}" ;;
    esac
  fi
  if ga_cache_fresh; then return 0; fi
  ga_lock
  # another process may have refreshed while we waited
  if ga_cache_fresh; then ga_unlock; return 0; fi
  if ga_fetch_token; then ga_unlock; return 0; fi
  ga_unlock
  return 1
}

# ---------------------------------------------------------------- admin use
# ga_app_installation_token ISSUER KEYFILE OWNER OWNER_TYPE
# Looks up the App's installation on OWNER and prints a fresh installation
# token on stdout (for scripts that capture it; nothing is cached).
ga_app_installation_token() {
  local iss="$1" key="$2" OWNER="$3" OWNER_TYPE="$4" jwt id token
  ga_check_owner
  jwt="$(ga_jwt "$iss" "$key")"
  ga_api GET "$(ga_installation_path)" "$jwt"
  [ "$GA_STATUS" = "200" ] || ga_die "no installation of the App on ${OWNER}: $(ga_api_error "$GA_STATUS")"
  id="$(ga_json_get id < "$GA_RESP")"
  ga_api POST "/app/installations/${id}/access_tokens" "$jwt"
  [ "$GA_STATUS" = "201" ] || ga_die "installation token request failed: $(ga_api_error "$GA_STATUS")"
  token="$(ga_json_get token < "$GA_RESP")"
  ga_cleanup_resp
  [ -n "$token" ] || ga_die "no token in the API response"
  printf '%s\n' "$token"
}

# ga_app_repo_token ISSUER KEYFILE OWNER OWNER_TYPE REPO PERMISSIONS_JSON
# Like ga_app_installation_token, but the token is limited to the single
# repository REPO and to PERMISSIONS_JSON (for example {"contents":"read"}):
# the "repositories" and "permissions" body parameters of
# POST /app/installations/{id}/access_tokens. Prints the token.
ga_app_repo_token() {
  local iss="$1" key="$2" OWNER="$3" OWNER_TYPE="$4" repo="$5" perms="$6" jwt id token body
  ga_check_owner
  ga_check_repo_name "$repo" || ga_die "invalid repository name"
  case "$perms" in '{'*'}') ;; *) ga_die "invalid permissions object" ;; esac
  case "$perms" in *[!a-z_:,\"{}]*) ga_die "invalid permissions object" ;; esac
  jwt="$(ga_jwt "$iss" "$key")"
  ga_api GET "$(ga_installation_path)" "$jwt"
  [ "$GA_STATUS" = "200" ] || ga_die "no installation of the App on ${OWNER}: $(ga_api_error "$GA_STATUS")"
  id="$(ga_json_get id < "$GA_RESP")"
  body="$(mktemp "${TMPDIR:-/tmp}/gh-agent.XXXXXX")"
  printf '{"repositories":["%s"],"permissions":%s}' "$repo" "$perms" > "$body"
  ga_api POST "/app/installations/${id}/access_tokens" "$jwt" "$body"
  rm -f "$body"
  [ "$GA_STATUS" = "201" ] || ga_die "repository token request failed: $(ga_api_error "$GA_STATUS")"
  token="$(ga_json_get token < "$GA_RESP")"
  ga_cleanup_resp
  [ -n "$token" ] || ga_die "no token in the API response"
  printf '%s\n' "$token"
}

# ga_revoke_token TOKEN -> revokes an installation token (DELETE
# /installation/token, answer 204). Returns 1 if it could not be revoked.
ga_revoke_token() {
  [ -n "$1" ] || return 0
  ga_api DELETE /installation/token "$1"
  [ "$GA_STATUS" = "204" ]
}
