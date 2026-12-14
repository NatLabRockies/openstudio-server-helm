#!/bin/bash
# Self-check of the stage hash in a submit script: ./test_repo_sha.sh [script]   (no cluster)
# A change of project must keep the hash. Each other change of the repo must change it.
set -eu
S="${1:-$(dirname "$0")/submit_from_jump_pod.sh}"; T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
G="$T/gem"; mkdir -p "$G/lib" "$G/outputs/pa" "$G/spec/files/weather"
echo code > "$G/lib/a.rb"; echo w > "$G/spec/files/weather/x.epw"; echo data > "$G/outputs/pa/batch.json"
cfg() { printf 'project_structure:\n  project_name: %s\n  configs_name: configs.yml\nother: %s\n' "$1" "$2" > "$G/configs.yml.tmp"; mv "$G/configs.yml.tmp" "$G/configs.yml"; }
NO_CACHE=0
eval "$(sed -n '/^REPO_EXCLUDES=(/,/REPO_EXCLUDES+=/p; /^repo_sha() {/,/^}/p' "$S")"
if ! declare -F repo_sha > /dev/null; then  # a script from before the function: its hash lines as they are
  eval "repo_sha() { local GEM_DIR=\"\$1\"; $(sed -n '/^REPO_SHA="\$( {/,/cut -c1-32)"$/p' "$S"); echo \"\$REPO_SHA\"; }"
fi
cfg pa 1; h="$(repo_sha "$G")"; [ ${#h} -eq 32 ]
[ "$(repo_sha "$G")" = "$h" ]                                   # no change: same hash
sleep 1; cfg pb 1; [ "$(repo_sha "$G")" = "$h" ] || { echo "FAIL: a change of project changed the hash"; exit 1; }
echo more > "$G/outputs/pa/new.json"; [ "$(repo_sha "$G")" = "$h" ]   # outputs is not part of the stage
cfg pb 2; [ "$(repo_sha "$G")" != "$h" ]; cfg pb 1; [ "$(repo_sha "$G")" = "$h" ]   # another key in configs.yml
echo code2 > "$G/lib/a.rb"; h2="$(repo_sha "$G")"; [ "$h2" != "$h" ]  # a change in a repo file
echo top > "$G/Rakefile"; h3="$(repo_sha "$G")"; [ "$h3" != "$h2" ]   # a new file in the top folder
echo w > "$G/spec/files/weather/y.epw"; [ "$(repo_sha "$G")" != "$h3" ]  # a new weather file
# a submit that passes its time limit goes on in the pod and the next attempt makes the batch a second time (batch 5996, run 8)
grep -q "OSA_SUBMIT_TIMEOUT_SECONDS='\${OSA_SUBMIT_TIMEOUT_SECONDS:-3600}'" "$S" || { echo "FAIL: the launch line does not set the submit time limit"; exit 1; }
echo "test_repo_sha: ok"
