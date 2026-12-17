#!/usr/bin/env bash
# Anthropic access for a workflow run, without a stored key.
#
# GitHub signs an identity token for the run, and Anthropic exchanges it for a short-lived
# credential if the federation rule accepts this repository (workload identity
# federation). The job needs the `id-token: write` permission, and the workflow sets the
# ids of the rule and of what it gives access to (ANTHROPIC_FEDERATION_RULE_ID and so on).
#
#   anthropic.sh access-token              exchange an identity token once, print the credential
#   anthropic.sh run <prompt-file> [...]   run Claude Code on the prompt; further arguments
#                                          are passed on to it
set -euo pipefail

AUDIENCE=https://api.anthropic.com

die() {
  echo "anthropic: $*" >&2
  exit 1
}

: "${ANTHROPIC_FEDERATION_RULE_ID:?the workflow has to set the id of the federation rule}"
: "${ANTHROPIC_ORGANIZATION_ID:?the workflow has to set the id of the organization}"

# A fresh identity token of this run, for Anthropic.
identity_token() {
  [[ -n ${ACTIONS_ID_TOKEN_REQUEST_URL:-} && -n ${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-} ]] ||
    die "this job may not request an identity token (id-token: write)"
  curl -sS --fail-with-body --retry 3 \
    -H "authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$AUDIENCE" |
    jq -er '.value'
}

access_token() {
  local jwt
  jwt=$(identity_token)
  jq -n \
    --arg assertion "$jwt" \
    --arg rule "$ANTHROPIC_FEDERATION_RULE_ID" \
    --arg organization "$ANTHROPIC_ORGANIZATION_ID" \
    --arg account "${ANTHROPIC_SERVICE_ACCOUNT_ID:-}" \
    --arg workspace "${ANTHROPIC_WORKSPACE_ID:-}" \
    '{
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion: $assertion,
      federation_rule_id: $rule,
      organization_id: $organization
    }
    + (if $account == "" then {} else {service_account_id: $account} end)
    + (if $workspace == "" then {} else {workspace_id: $workspace} end)' |
    curl -sS https://api.anthropic.com/v1/oauth/token \
      -H "content-type: application/json" \
      --data @- |
    jq -er '.access_token // error("Anthropic refused the exchange: " + tojson)'
}

run() {
  local prompt=$1 token_file refresher status=0
  shift
  token_file=$(mktemp "${RUNNER_TEMP:-/tmp}/anthropic-identity.XXXXXX")
  identity_token >"$token_file"

  # Claude Code does the exchange itself and repeats it when its credential runs out,
  # reading the identity token from the file each time. GitHub's identity tokens last
  # about five minutes and the credential about twice what is left of one, so a new token
  # is kept in the file for as long as the run takes.
  (
    while sleep 20; do
      identity_token >"$token_file.new" 2>/dev/null && mv "$token_file.new" "$token_file"
    done
  ) &
  refresher=$!
  # shellcheck disable=SC2064
  trap "kill $refresher 2>/dev/null || true; rm -f '$token_file' '$token_file.new'" EXIT

  export ANTHROPIC_IDENTITY_TOKEN_FILE=$token_file
  export ANTHROPIC_FEDERATION_RULE_ID ANTHROPIC_ORGANIZATION_ID
  export DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
  # Nothing of the repository is loaded as configuration: no CLAUDE.md, no project
  # settings and their hooks, no MCP servers, no commands or skills.
  export CLAUDE_CODE_DISABLE_CLAUDE_MDS=1
  # A key or a token in the environment would be used instead of the federation, even an
  # empty one.
  unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN

  # What Claude Code starts cannot ask for identity tokens of its own.
  env -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN \
    timeout "${AGENT_TIMEOUT:-30m}" \
    claude --print "$(cat "$prompt")" \
    --model "${SYNC_MODEL:-claude-opus-5-5}" \
    --setting-sources user \
    --strict-mcp-config \
    --disable-slash-commands \
    "$@" || status=$?
  return "$status"
}

case ${1:-} in
access-token) access_token ;;
run)
  [[ $# -ge 2 ]] || die "usage: anthropic.sh run <prompt-file> [claude arguments]"
  run "${@:2}"
  ;;
*) die "usage: anthropic.sh access-token | run <prompt-file> [claude arguments]" ;;
esac
