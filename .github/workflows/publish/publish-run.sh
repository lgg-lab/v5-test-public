#!/bin/bash
# publish-run.sh - runs in GitHub Actions, in a PUBLIC repository (workflow
# "Publish", started by the owner by hand). It publishes ONE prepared commit
# that waits in the repository's private holding repository (same
# organization, name + stage_suffix).
#
#   publish-run.sh check     job 1: no secret. Validates the request.
#   publish-run.sh publish   job 2: after the owner approved the environment.
#                            Checks again, fetches the commit, verifies it,
#                            pushes it.
#
# What job 2 verifies before pushing: the id names a commit; it has exactly
# ONE parent; that parent is the head of the public branch right now (if
# the head moved, it stops: a new review is needed); it changes nothing
# under .github/ (the workflow and these scripts), checked twice and
# independently: the list of changed names, and the id of the .github tree
# on both sides; it adds or changes no .gitattributes file (such a file can
# hide other files' diffs on the commit page the owner reviews). Before any
# token is asked for, it reads the publisher App's own permissions (GET /app
# with the App's JWT; v5.2): a routine run refuses to publish when the App
# holds anything beyond Contents and Metadata; a maintenance run requires
# exactly what it needs (Workflows only when the commit changes a workflow
# file). A check that cannot be carried out counts as failed. No check relies on the
# commit's author or committer: they are attribution only.
#
# Everything this script prints, and everything it writes to the job
# summary, is PUBLIC (run pages of public repositories are public). So:
#   - every message is a fixed text; the only inputs echoed are the commit
#     id and the branch name, and only after validation;
#   - nothing else from the holding repository is ever printed: not its
#     link, no other commit id, no commit message, author, file name, ref
#     name or diff; git runs quietly and its error output is discarded.
#
# Nothing from the holding repository is checked out or executed: its
# objects are fetched into an empty bare repository (no work tree, hooks
# off, no system or global git config, a clean environment, https only) and
# pushed from there.
#
# The request (v5.1):
#   check    reads the three inputs (sha, branch, maintenance) from the
#            event file the runner provides (GITHUB_EVENT_PATH, key
#            "inputs"). The workflow passes NO input through "env:": the
#            runner prints a step's env block in the public log before the
#            script starts, so an input that fails validation would be
#            public there. Only validated values are written to the outputs.
#   publish  takes job 1's validated outputs from the environment:
#     REQ_SHA      full commit id, 40 lower-case hex digits
#     REQ_BRANCH   branch of this repository to update (it must exist)
#     REQ_MAINTENANCE  true: workflow maintenance (README of the kit,
#                section 6): changes under .github/ and to .gitattributes
#                files are allowed, on the default branch only; the job
#                then runs in the temporary maintenance environment. The
#                Workflows permission is asked for only when the commit
#                changes a file under .github/workflows/.
#     PUBLISH_APP_PRIVATE_KEY (environment secret)
# Both: DEFAULT_BRANCH (default branch of this repository), and from the
# runner GITHUB_REPOSITORY, GITHUB_REF, GITHUB_STEP_SUMMARY, GITHUB_OUTPUT.
# Settings: publish.conf next to this script (no override).
# Exit status: 0 done; 1 refused or failed (fixed reason in the summary).
set -euo pipefail

GA_PROG="publish-run"
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../../gh-agent-lib.sh
. "${SELF_DIR}/gh-agent-lib.sh"

MODE_ARG="${1:-}"
case "$MODE_ARG" in check|publish) ;; *) ga_die "usage: publish-run.sh check|publish" ;; esac

SETTINGS_FILE="${SELF_DIR}/publish.conf"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/publish-run.XXXXXX")"
chmod 700 "$WORK"
RTOK=""; WTOK=""
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
OUTPUT="${GITHUB_OUTPUT:-/dev/null}"
summary() { printf '%s\n' "$*" >> "$SUMMARY"; }
# revoke TOKEN: revoke an installation token; one more try if that fails;
# if it still fails, a fixed-text warning goes to the job summary and the
# log (v5.1: a failed revocation is never passed over in silence).
revoke() {
  [ -n "$1" ] || return 0
  ga_revoke_token "$1" && return 0
  sleep 2
  ga_revoke_token "$1" && return 0
  summary ""
  summary "**Warning:** a token of the publisher App could not be revoked (tried twice). It stays valid for at most one hour after it was issued."
  printf 'publish-run: WARNING: a token of the publisher App could not be revoked (tried twice); it stays valid for at most one hour after it was issued\n' >&2
  return 1
}
# shellcheck disable=SC2329  # called from the EXIT trap
cleanup() {
  # Tokens are revoked whatever happened; they would expire after one hour.
  revoke "$WTOK" || true
  revoke "$RTOK" || true
  WTOK=""; RTOK=""
  rm -rf "$WORK"
  ga_cleanup_resp
}
trap cleanup EXIT

# refuse TEXT: TEXT is always a fixed sentence written in this file.
refuse() { summary "**Refused:** $*"; ga_die "refused: $*"; }
say() { printf 'publish-run: %s\n' "$*"; }

# ------------------------------------------------------------ the request
if [ "$MODE_ARG" = "check" ]; then
  # Job 1: the raw inputs, from the event file only. REQ_* variables are
  # not read here. Nothing read from the file is printed before it passed
  # validation; a value that fails is never printed at all.
  EVENT_FILE="${GITHUB_EVENT_PATH:-}"
  { [ -n "$EVENT_FILE" ] && [ -f "$EVENT_FILE" ] && [ -r "$EVENT_FILE" ]; } || refuse "the request cannot be read (no event file from the runner)"
  ga_have_json_parser || refuse "the request cannot be read (no JSON reader on the runner)"
  SHA="$(ga_json_get inputs.sha < "$EVENT_FILE" 2>/dev/null)" || refuse "the request cannot be read (the event file is not valid)"
  BRANCH="$(ga_json_get inputs.branch < "$EVENT_FILE" 2>/dev/null)" || refuse "the request cannot be read (the event file is not valid)"
  MAINT_RAW="$(ga_json_get inputs.maintenance < "$EVENT_FILE" 2>/dev/null)" || refuse "the request cannot be read (the event file is not valid)"
  # Same defaults as the inputs in publish.yml.
  [ -n "$BRANCH" ] || BRANCH="main"
  [ -n "$MAINT_RAW" ] || MAINT_RAW="false"
else
  # Job 2: job 1's validated outputs (validated again below).
  SHA="${REQ_SHA:-}"
  BRANCH="${REQ_BRANCH:-}"
  MAINT_RAW="${REQ_MAINTENANCE:-false}"
fi
DEFBR="${DEFAULT_BRANCH:-}"

ga_check_sha "$SHA" || refuse "the commit id must be the full id: exactly 40 lower-case hex digits"
ga_check_branch_name "$BRANCH" || refuse "invalid branch name (letters, digits, . _ / - only; a branch, never a tag or a full ref)"
git check-ref-format "refs/heads/${BRANCH}" 2>/dev/null || refuse "invalid branch name (letters, digits, . _ / - only; a branch, never a tag or a full ref)"
ga_check_branch_name "$DEFBR" || refuse "the default branch of this repository is not known to the run"
case "$MAINT_RAW" in true) MAINT=1 ;; false|'') MAINT=0 ;; *) refuse "maintenance must be true or false" ;; esac

# This repository: owner/name, from the runner.
REPO_FULL="${GITHUB_REPOSITORY:-}"
ORG="${REPO_FULL%%/*}"; NAME="${REPO_FULL#*/}"
case "$ORG" in ''|-*|*[!A-Za-z0-9-]*) ga_die "GITHUB_REPOSITORY is not set" ;; esac
[ "$REPO_FULL" = "${ORG}/${NAME}" ] || ga_die "GITHUB_REPOSITORY is not set"
ga_check_repo_name "$NAME" || ga_die "GITHUB_REPOSITORY is not set"

# The scripts and the workflow must be the default branch's: a run started
# on any other ref is refused. (The environment's "deployment branches"
# setting is what enforces this on GitHub's side; this check only catches a
# mistake early.)
[ "${GITHUB_REF:-}" = "refs/heads/${DEFBR}" ] || refuse "this workflow only runs from the default branch of the repository"

# Maintenance concerns the workflow, which lives on the default branch.
if [ "$MAINT" = "1" ] && [ "$BRANCH" != "$DEFBR" ]; then
  refuse "a maintenance run can only update the default branch"
fi

# ------------------------------------------------------------ settings
SUFFIX="$(ga_kv_get "$SETTINGS_FILE" stage_suffix)"
CLIENT="$(ga_kv_get "$SETTINGS_FILE" publisher_app_client_id)"
case "$SUFFIX" in ''|*[!A-Za-z0-9._-]*) ga_die "publish.conf: stage_suffix is not set or invalid" ;; esac
STAGE="${NAME}${SUFFIX}"
ga_check_repo_name "$STAGE" || ga_die "publish.conf: the holding repository name is too long"

# ------------------------------------------------------------ clean git
# Every git command runs with: no system and no global config, only the
# variables listed here in its environment, hooks off, no credential helper
# but the one given for that command, no proxy, TLS verified, no redirects,
# https only (a test copy of the kit's library can allow http for local
# test servers; the library shipped to a public repository cannot), every
# object received or sent is checked (fsckObjects).
GIT_BIN="$(command -v git)" || ga_die "git is required"
SAFE_PATH="$(dirname "$GIT_BIN"):/usr/bin:/bin"
mkdir "$WORK/home"
if [ "$GA_HTTP_OK" = "1" ]; then PROTO_ALLOW="-c protocol.http.allow=always"; else PROTO_ALLOW=""; fi
# clean_exec CMD...: run CMD with nothing inherited. The variables GA_TOK
# and GA_WANT, when set by the caller, are the only ones passed on (a token
# never appears on a command line or in a file).
clean_exec() {
  (
    for v in $(env | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p'); do
      case "$v" in GA_TOK|GA_WANT) ;; *) unset "$v" 2>/dev/null || true ;; esac
    done
    export PATH="$SAFE_PATH" HOME="$WORK/home" LC_ALL=C TERM=dumb \
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat
    exec "$@"
  )
}
cgit() {
  # shellcheck disable=SC2086  # PROTO_ALLOW is empty or one -c pair
  clean_exec "$GIT_BIN" --git-dir="$WORK/repo.git" \
    -c core.hooksPath=/dev/null -c core.askPass= -c credential.helper= \
    -c http.proxy= -c http.sslVerify=true -c http.extraHeader= -c http.followRedirects=false \
    -c push.followTags=false -c push.gpgSign=false -c push.recurseSubmodules=no \
    -c fetch.recurseSubmodules=false -c commit.gpgSign=false -c gc.auto=0 \
    -c transfer.fsckObjects=true -c fetch.fsckObjects=true -c receive.fsckObjects=true \
    -c protocol.allow=never -c protocol.https.allow=always $PROTO_ALLOW \
    "$@"
}
# tgit TOKEN URL GITARGS...: cgit with a one-off credential helper that
# answers only for exactly URL, with TOKEN taken from the environment.
# shellcheck disable=SC2016  # the helper text is expanded by the shell git starts
TOKEN_HELPER='!f() { test "$1" = get || return 0; p=; h=; q=; while IFS= read -r l && test -n "$l"; do case "$l" in protocol=*) p="${l#protocol=}" ;; host=*) h="${l#host=}" ;; path=*) q="${l#path=}" ;; esac; done; test "$p://$h/$q" = "$GA_WANT" || return 0; printf "username=x-access-token\npassword=%s\n" "$GA_TOK"; }; f'
tgit() {
  local tok="$1" want="$2"; shift 2
  GA_TOK="$tok" GA_WANT="$want" cgit -c "credential.helper=${TOKEN_HELPER}" -c credential.useHttpPath=true "$@"
}

URL_PUB="${GA_GIT_URL}/${ORG}/${NAME}.git"
URL_STAGE="${GA_GIT_URL}/${ORG}/${STAGE}.git"
clean_exec "$GIT_BIN" init -q --bare "$WORK/repo.git" >/dev/null 2>&1 || ga_die "cannot create the temporary repository"

# public_heads: fetch every branch of the public repository, without a
# token, into refs/remotes/pub/ (replacing what an earlier call fetched).
public_heads() {
  cgit fetch -q --prune --no-tags --no-recurse-submodules --no-write-fetch-head "$URL_PUB" '+refs/heads/*:refs/remotes/pub/*' >/dev/null 2>&1
}
pub_head() {  # BRANCH -> commit id or nothing
  cgit rev-parse -q --verify "refs/remotes/pub/$1^{commit}" 2>/dev/null || true
}

public_heads || refuse "cannot read this repository's branches"
CUR="$(pub_head "$BRANCH")"
[ -n "$CUR" ] || refuse "this branch does not exist in this repository (a prepared commit must have the present head of the branch as its parent)"

# ============================================================ job 1: check
if [ "$MODE_ARG" = "check" ]; then
  [ "$CUR" != "$SHA" ] || refuse "nothing to publish: the branch is already at this commit"
  printf 'sha=%s\nbranch=%s\nmaintenance=%s\n' "$SHA" "$BRANCH" "$([ "$MAINT" = 1 ] && echo true || echo false)" >> "$OUTPUT"
  summary "### Publish request"
  summary ""
  # shellcheck disable=SC2016  # backticks are Markdown here
  summary "- Target: \`${ORG}/${NAME}\`, branch \`${BRANCH}\`"
  # shellcheck disable=SC2016
  summary "- Prepared commit: \`${SHA}\`"
  [ "$MAINT" != "1" ] || summary "- **Maintenance run: changes under .github/ (the publishing workflow and its scripts) are allowed.**"
  summary ""
  summary "After the approval this commit is published only if it has one parent and that parent is still the head of the branch."
  say "request recorded; waiting for the approval of the environment"
  exit 0
fi

# ============================================================ job 2: publish
[ "$CUR" != "$SHA" ] || refuse "nothing to publish: the branch is already at this commit"

# 1. A token for the holding repository only, read only. The write token
#    is asked for later (step 5), once the commit passed every check.
[ -n "$CLIENT" ] || ga_die "publish.conf: publisher_app_client_id is not set"
[ -n "${PUBLISH_APP_PRIVATE_KEY:-}" ] || refuse "the publisher key is not available to this job: the environment holds no secret PUBLISH_APP_PRIVATE_KEY"
(umask 077; printf '%s\n' "$PUBLISH_APP_PRIVATE_KEY" > "$WORK/key.pem")
unset PUBLISH_APP_PRIVATE_KEY
mask() { if [ "${GITHUB_ACTIONS:-}" = "true" ]; then printf '::add-mask::%s\n' "$1"; fi; }

# 1a. The App's own permissions, before any token exists (v5.2). GET /app
#     answers for the App that signed the JWT. Its permission names are
#     never printed: every message below is a fixed text.
#     APP_PERMS: "name:level" words; "?" when the answer holds no
#     permissions object.
PERMS_UNREAD="the permissions of the publisher App could not be read; nothing was published"
ga_have_json_parser || refuse "$PERMS_UNREAD"
APP_JWT="$(ga_jwt "$CLIENT" "$WORK/key.pem" 2>/dev/null)" || refuse "$PERMS_UNREAD"
ga_api GET /app "$APP_JWT"
APP_JWT=""
[ "$GA_STATUS" = "200" ] || refuse "$PERMS_UNREAD"
if command -v jq >/dev/null 2>&1; then
  APP_PERMS="$(jq -r 'if (.permissions | type) == "object" then (.permissions | to_entries | map("\(.key):\(.value)") | join(" ")) else "?" end' "$GA_RESP" 2>/dev/null)" || APP_PERMS="?"
else
  APP_PERMS="$(python3 -I -c 'import json,sys
p=json.load(open(sys.argv[1])).get("permissions")
print(" ".join("%s:%s" % (k, p[k]) for k in p) if isinstance(p, dict) else "?")' "$GA_RESP" 2>/dev/null)" || APP_PERMS="?"
fi
ga_cleanup_resp
case "$APP_PERMS" in ''|*'?'*) refuse "$PERMS_UNREAD" ;; esac
case "$APP_PERMS" in *[!a-z_:\ ]*) refuse "$PERMS_UNREAD" ;; esac
# app_has NAME:LEVEL -> 0 if the App holds exactly that.
app_has() { case " $APP_PERMS " in *" $1 "*) return 0 ;; esac; return 1; }
# app_extra ALLOWED_NAMES -> number of permissions outside that list.
app_extra() {
  local pp n=0
  for pp in $APP_PERMS; do
    case " $1 " in *" ${pp%%:*} "*) ;; *) n=$((n + 1)) ;; esac
  done
  printf '%s\n' "$n"
}
if [ "$MAINT" != "1" ] && [ "$(app_extra "contents metadata")" != "0" ]; then
  refuse "the publisher App holds a permission beyond Contents and Metadata; a routine publish refuses to run with it. Remove the extra permission in the App's settings (after workflow maintenance: Workflows, and the key made for it), then start a new run"
fi
app_has contents:write || refuse "the publisher App does not hold the permission Contents: Read and write; nothing was published"

RTOK="$(ga_app_repo_token "$CLIENT" "$WORK/key.pem" "$ORG" org "$STAGE" '{"contents":"read"}' 2>/dev/null)" \
  || refuse "the publisher App gave no token for the holding repository (is it installed there?)"
mask "$RTOK"

# 2. Exactly this commit from the holding repository. Objects only.
tgit "$RTOK" "$URL_STAGE" fetch -q --no-tags --no-recurse-submodules --no-write-fetch-head "$URL_STAGE" "$SHA" >/dev/null 2>&1 \
  || refuse "this commit cannot be fetched from the holding repository"
[ "$(cgit cat-file -t "$SHA" 2>/dev/null)" = "commit" ] || refuse "this id is not a commit"
[ "$(cgit rev-parse -q --verify "${SHA}^{commit}" 2>/dev/null)" = "$SHA" ] || refuse "this id is not a commit"
revoke "$RTOK" || true
RTOK=""

# 3. One parent, and that parent is the public head read at the start of
#    this job (after the approval).
PARENTS="$(cgit rev-list --parents -n 1 "$SHA" 2>/dev/null)" || refuse "this id is not a commit"
# shellcheck disable=SC2086  # split into words on purpose
set -- $PARENTS
[ "$#" = "2" ] || refuse "the prepared commit must have exactly one parent"
[ "$2" = "$CUR" ] || refuse "head moved, review again: the parent of the prepared commit is not the present head of the branch"

# 4. What the commit changes. Names are counted, never printed. Every
#    command's exit status is read on its own: a comparison that fails is a
#    refusal, never "no change" (v5.1).
COMPARE_FAILED="the prepared commit could not be compared with the present head of the branch; nothing was published"
rc=0
CHANGED="$(cgit diff-tree -r --no-renames --name-only "$CUR" "$SHA" 2>/dev/null)" || rc=$?
[ "$rc" = "0" ] || refuse "$COMPARE_FAILED"
rc=0
CHANGED_KEPT="$(cgit diff-tree -r --no-renames --name-only --diff-filter=d "$CUR" "$SHA" 2>/dev/null)" || rc=$?
[ "$rc" = "0" ] || refuse "$COMPARE_FAILED"
# count_lines TEXT ERE -> number of lines of TEXT that match ERE (a name
# with unusual characters is listed inside double quotes).
count_lines() { printf '%s\n' "$1" | grep -Ec -- "$2" || true; }
N_DOT="$(count_lines "$CHANGED" '^"?\.github(/|"?$)')"
N_WF="$(count_lines "$CHANGED" '^"?\.github/workflows/')"
N_ATTR="$(count_lines "$CHANGED_KEPT" '(^"?|/)\.gitattributes"?$')"
# 4a. Nothing under .github/ (the workflow, these scripts, other workflows
#     and actions), except in a maintenance run. First check: the names.
if [ "$N_DOT" != "0" ] && [ "$MAINT" != "1" ]; then
  refuse "the prepared commit changes files under .github/ (the publishing workflow and its scripts live there); a routine publish never changes them"
fi
# 4b. Second, independent check: the entry ".github" of the top tree (mode,
#     type and id) is the same in the public head and in the prepared
#     commit. Absent on both sides counts as the same.
rc=0
DOT_CUR="$(cgit ls-tree "$CUR" -- .github 2>/dev/null)" || rc=$?
[ "$rc" = "0" ] || refuse "$COMPARE_FAILED"
rc=0
DOT_NEW="$(cgit ls-tree "$SHA" -- .github 2>/dev/null)" || rc=$?
[ "$rc" = "0" ] || refuse "$COMPARE_FAILED"
if [ "$DOT_CUR" != "$DOT_NEW" ]; then
  [ "$MAINT" = "1" ] || refuse "the prepared commit changes files under .github/ (the publishing workflow and its scripts live there); a routine publish never changes them"
  # Maintenance: both checks must agree that .github/ changes.
  [ "$N_DOT" != "0" ] || refuse "$COMPARE_FAILED"
elif [ "$N_DOT" != "0" ]; then
  refuse "$COMPARE_FAILED"
fi
# 4c. No .gitattributes file added or changed, at any depth, except in a
#     maintenance run.
if [ "$N_ATTR" != "0" ] && [ "$MAINT" != "1" ]; then
  refuse "the prepared commit adds or changes a .gitattributes file (such a file can hide diffs on the page where the commit is reviewed); only a maintenance run publishes that"
fi

# 5. The write token, for this repository only. Workflow files need their
#    own permission: it is asked for only when this commit changes a file
#    under .github/workflows/ (possible in a maintenance run only).
if [ "$N_WF" != "0" ]; then WPERMS='{"contents":"write","workflows":"write"}'; else WPERMS='{"contents":"write"}'; fi
# 5a. Maintenance run: the App must hold exactly what this run needs
#     (v5.2): Contents and Metadata, and Workflows if and only if this
#     commit changes a workflow file. (A routine run was checked in 1a.)
if [ "$MAINT" = "1" ]; then
  if [ "$N_WF" != "0" ]; then
    [ "$(app_extra "contents metadata workflows")" = "0" ] || refuse "the publisher App holds a permission this maintenance run does not need (it needs Contents, Metadata and Workflows only); nothing was published"
    app_has workflows:write || refuse "this maintenance run changes a workflow file, and the publisher App does not hold the permission Workflows: Read and write; nothing was published"
  else
    [ "$(app_extra "contents metadata")" = "0" ] || refuse "the publisher App holds a permission this maintenance run does not need (it changes no workflow file, so it needs Contents and Metadata only); nothing was published"
  fi
fi
WTOK="$(ga_app_repo_token "$CLIENT" "$WORK/key.pem" "$ORG" org "$NAME" "$WPERMS" 2>/dev/null)" \
  || refuse "the publisher App gave no token for this repository (is it installed here; for a change to workflow files, does it hold the Workflows permission?)"
mask "$WTOK"
rm -f "$WORK/key.pem"

# 6. What is pushed: the commit itself. Its only ancestor that is not yet
#    public is none: its parent is the public head.
TREE="$(cgit rev-parse -q --verify "${SHA}^{tree}" 2>/dev/null)" || refuse "this id is not a commit"
PUSH_ID="$SHA"

# 7. Push one branch. No force option exists in this script; no tag is
#    ever named; GitHub refuses a push that is not a fast-forward.
rc=0
tgit "$WTOK" "$URL_PUB" push -q --no-verify --no-follow-tags --recurse-submodules=no \
  "$URL_PUB" "${PUSH_ID}:refs/heads/${BRANCH}" >/dev/null 2>&1 < /dev/null || rc=$?
revoke "$WTOK" || true
WTOK=""
[ "$rc" = "0" ] || refuse "the push was not accepted (the branch moved, a rule refused it, or the publisher App may not write here)"

# 8. Check what is public now: the branch is at the pushed commit and its
#    content is exactly the content of the reviewed commit.
public_heads || ga_die "pushed, but the result could not be read back"
NOW="$(pub_head "$BRANCH")"
[ "$NOW" = "$PUSH_ID" ] || ga_die "pushed, but the branch is not at the pushed commit: check the repository"
[ "$(cgit rev-parse -q --verify "${NOW}^{tree}" 2>/dev/null)" = "$TREE" ] || ga_die "pushed, but the content differs from the reviewed commit: check the repository"

summary "### Published"
summary ""
# shellcheck disable=SC2016
summary "- \`${ORG}/${NAME}\`, branch \`${BRANCH}\` is now at \`${PUSH_ID}\`"
summary "- Read back after the push: the branch head and its content are the prepared commit's"
say "published"
