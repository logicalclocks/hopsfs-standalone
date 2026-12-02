#!/bin/bash
# jenkins-run.sh
#
# Runs a Jenkins job for a GitHub Actions step and reports it back: starts the
# build through buildWithParameters, waits for it to leave the queue, streams
# its console into the step's log, and exits 0 only when the build ends in
# SUCCESS. When the runner cancels the step (SIGINT, then SIGTERM 7.5 s later,
# then SIGKILL), it cancels the Jenkins side too: the queue item while the
# build waits, the build once it runs.
#
# Usage: jenkins-run.sh <job> <commit sha> [<pull request number>]
#
# The Jenkins job takes the parameters sha1 and PR_NUMBER. The commit must be
# fetchable from the repository the job checks out: the workflows pass the
# merge commit GitHub prepares for a pull request, under refs/pull/<n>/merge,
# which the jobs fetch.
#
# Environment (the runner's .env):
#   JENKINS_URL    Jenkins root, e.g. http://127.0.0.1:8080
#   JENKINS_USER   the Jenkins user the API token belongs to
#   JENKINS_TOKEN  that user's API token

set -euo pipefail

[ "$#" -ge 2 ] && [ "$#" -le 3 ] || { sed -n '2,/^$/s/^# \{0,1\}//p' "$0" >&2; exit 2; }
JOB=$1
SHA=$2
PR_NUMBER=${3:-}

die() {
  echo "$0: $*" >&2
  exit 1
}

[[ "$JOB" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid job name: $JOB"
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || die "not a full commit sha: $SHA"
[[ "$PR_NUMBER" =~ ^[0-9]*$ ]] || die "not a pull request number: $PR_NUMBER"
: "${JENKINS_URL:?is not set; set it in the .env file of the runner}"
: "${JENKINS_USER:?is not set; set it in the .env file of the runner}"
: "${JENKINS_TOKEN:?is not set; set it in the .env file of the runner}"
JENKINS_URL=${JENKINS_URL%/}

HEADERS=$(mktemp)
trap 'rm -f "$HEADERS"' EXIT

QUEUE_ID=""
BUILD_PATH=""

# The token reaches curl through a config on a pipe (printf is a builtin), so
# it never shows in the process list of this shared machine. API-token auth
# needs no CSRF crumb (Jenkins 2.96 and newer).
jenkins() {
  curl --silent --show-error --fail --connect-timeout 5 --max-time 10 \
    --config <(printf 'user = "%s:%s"\n' "$JENKINS_USER" "$JENKINS_TOKEN") "$@"
}

# Jenkins writes its configured root URL into Location headers and API
# answers, which may be the machine's VPN name; every call goes to
# JENKINS_URL instead, with only the path kept.
path_of() {
  local rest=${1#*://}
  rest=${rest#*/}
  echo "${rest%/}/"
}

json_field() {
  python3 -c '
import json, sys
value = json.load(sys.stdin)
for key in sys.argv[1].split("."):
    value = value.get(key) if isinstance(value, dict) else None
print("" if value is None else str(value).lower() if isinstance(value, bool) else value)
' "$1"
}

# sleep in the background and wait for it, so a signal runs the trap at once
# instead of after the sleep: the runner leaves 10 s before it kills the step.
nap() {
  sleep "$1" &
  wait $! || true
}

cancel() {
  trap '' INT TERM
  if [ -n "$BUILD_PATH" ]; then
    echo "Cancelled: stopping $JENKINS_URL/$BUILD_PATH"
    jenkins --max-time 4 -X POST -o /dev/null "$JENKINS_URL/${BUILD_PATH}stop" || true
  elif [ -n "$QUEUE_ID" ]; then
    echo "Cancelled: removing queue item $QUEUE_ID"
    jenkins --max-time 4 -X POST -o /dev/null "$JENKINS_URL/queue/cancelItem?id=$QUEUE_ID" || true
    # The item may have become a build between the last poll and the cancel.
    BUILD_PATH=$(jenkins --max-time 2 "$JENKINS_URL/queue/item/$QUEUE_ID/api/json" 2>/dev/null |
      json_field executable.url) || true
    if [ -n "$BUILD_PATH" ]; then
      BUILD_PATH=$(path_of "$BUILD_PATH")
      jenkins --max-time 2 -X POST -o /dev/null "$JENKINS_URL/${BUILD_PATH}stop" || true
    fi
  fi
  exit 130
}
trap cancel INT TERM

echo "Starting Jenkins job $JOB for $SHA${PR_NUMBER:+ (PR #$PR_NUMBER)}"
jenkins --max-time 30 -X POST -D "$HEADERS" -o /dev/null \
  --data-urlencode "sha1=$SHA" --data-urlencode "PR_NUMBER=$PR_NUMBER" \
  "$JENKINS_URL/job/$JOB/buildWithParameters"
location=$(tr -d '\r' < "$HEADERS" | sed -n 's/^[Ll]ocation: *//p' | tail -1)
[ -n "$location" ] || die "Jenkins answered without a queue item in Location"
QUEUE_PATH=$(path_of "$location")
QUEUE_ID=$(basename "$QUEUE_PATH")
echo "Queued as item $QUEUE_ID"

while [ -z "$BUILD_PATH" ]; do
  item=$(jenkins "$JENKINS_URL/${QUEUE_PATH}api/json")
  [ "$(json_field cancelled <<< "$item")" != "true" ] || die "queue item $QUEUE_ID was cancelled in Jenkins"
  build_url=$(json_field executable.url <<< "$item")
  if [ -n "$build_url" ]; then
    BUILD_PATH=$(path_of "$build_url")
  else
    nap 3
  fi
done
echo "Running $JENKINS_URL/$BUILD_PATH"
echo "------------------------------------------------------------------------"

offset=0
while :; do
  jenkins -D "$HEADERS" "$JENKINS_URL/${BUILD_PATH}logText/progressiveText?start=$offset"
  offset=$(tr -d '\r' < "$HEADERS" | sed -n 's/^X-Text-Size: *//p' | tail -1)
  [ -n "$offset" ] || die "no X-Text-Size in Jenkins's console answer"
  tr -d '\r' < "$HEADERS" | grep -qi '^X-More-Data: *true' || break
  nap 3
done

# The console can close a moment before the build records its result.
while :; do
  build=$(jenkins "$JENKINS_URL/${BUILD_PATH}api/json?tree=building,result")
  [ "$(json_field building <<< "$build")" = "true" ] || break
  nap 2
done
result=$(json_field result <<< "$build")
echo "------------------------------------------------------------------------"
echo "Jenkins build $JENKINS_URL/$BUILD_PATH finished: $result"
[ "$result" = "SUCCESS" ]
