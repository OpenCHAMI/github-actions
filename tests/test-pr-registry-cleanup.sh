#!/usr/bin/env bash
# SPDX-FileCopyrightText: © 2026 OpenCHAMI a Series of LF Projects, LLC
# SPDX-License-Identifier: MIT

set -euo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
workflow=${1:-"$root/.github/workflows/pr-registry-cleanup.yml"}
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Anchor on the job and run-block indentation, not the selector implementation.
extract_step() {
  awk '
    /^  cleanup:$/ { job = 1; next }
    job && /^  [^ ]/ { exit }
    job && /^        run: \|$/ { block = 1; next }
    block && /^          / { print substr($0, 11); lines++; next }
    block && /^$/ { print; next }
    block { exit }
    END { if (!lines) exit 1 }
  ' "$1" > "$temp/step.sh"
}

mkdir "$temp/bin"
cat > "$temp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
endpoint='/orgs/example/packages/container/tools%2Fwidget/versions'
if [[ $# -eq 3 && $1 == api && $2 == --paginate && $3 == "$endpoint" ]]; then
  printf 'LIST\n' >> "$CALLS"
  printf '%s\n' "$PAGES"
  [[ $LIST_FAIL == false ]] || exit 1
elif [[ $# -eq 4 && $1 == api && $2 == --method && $3 == DELETE && $4 == "$endpoint/"* ]]; then
  id=${4##*/}
  [[ $id != *[!0-9]* && -n $id ]] || exit 90
  printf '%s\n' "$id" >> "$DELETES"
  [[ $id != "$DELETE_FAIL" ]] || exit 1
else
  printf 'Unexpected gh invocation: %s\n' "$*" >> "$UNEXPECTED"
  exit 90
fi
STUB
chmod +x "$temp/bin/gh"
export PATH="$temp/bin:$PATH"
export OWNER=example PACKAGE=tools/widget BASE_TAG=pr-12 GH_TOKEN=stub-only
export CALLS="$temp/calls" DELETES="$temp/deletes" UNEXPECTED="$temp/unexpected"
export PAGES LIST_FAIL DELETE_FAIL
failures=0
checks=0

check() {
  local name=$1 expected=$2 outcome=$3 status=0 actual calls
  : > "$CALLS"
  : > "$DELETES"
  : > "$UNEXPECTED"
  bash -e -o pipefail "$temp/step.sh" > "$temp/output" 2>&1 || status=$?
  actual=$(awk 'BEGIN { sep = "" } { printf "%s%s", sep, $0; sep = "," }' "$DELETES")
  calls=$(< "$CALLS")
  checks=$((checks + 1))
  if [[ $actual == "$expected" && $calls == LIST && ! -s $UNEXPECTED ]] &&
    { [[ $outcome == success && $status -eq 0 ]] || [[ $outcome == failure && $status -ne 0 ]]; }; then
    printf 'PASS %s: DELETE=[%s] status=%s\n' "$name" "$actual" "$status"
  else
    printf 'FAIL %s: expected DELETE=[%s] %s; observed DELETE=[%s] status=%s\n' \
      "$name" "$expected" "$outcome" "$actual" "$status"
    failures=$((failures + 1))
  fi
}

# Prove extraction and the stub work independently of the repository workflow.
cat > "$temp/control.yml" <<'CONTROL'
jobs:
  unrelated:
    steps:
      - run: exit 99
  cleanup:
    steps:
      - name: Positive control
        run: |
          gh api --paginate /orgs/example/packages/container/tools%2Fwidget/versions > /dev/null
          gh api --method DELETE /orgs/example/packages/container/tools%2Fwidget/versions/900
  later:
    steps:
      - run: exit 99
CONTROL
PAGES='[]' LIST_FAIL=false DELETE_FAIL=''
extract_step "$temp/control.yml"
check 'self-contained positive control' 900 success
extract_step "$workflow"

PAGES='[
  {"id":1,"metadata":{"container":{"tags":["pr-12"]}}},
  {"id":2,"metadata":{"container":{"tags":["pr-12","pr-12-arm64","pr-12.dirty","pr-12_build"]}}},
  {"id":3,"metadata":{"container":{"tags":["pr-12-arm64"]}}},
  {"id":4,"metadata":{"container":{"tags":["pr-12.dirty"]}}},
  {"id":5,"metadata":{"container":{"tags":["pr-12_build"]}}}
]'
check 'exact and qualified-only ownership; nested URI' '1,2,3,4,5' success

for alias in latest stable v1.0.0 pr-13 pr-123; do
  for target in pr-12 pr-12-arm64; do
    PAGES=$(jq -cn --arg alias "$alias" --arg target "$target" '[
      {id:10,metadata:{container:{tags:[$target,$alias]}}},
      {id:11,metadata:{container:{tags:[$alias,$target]}}}
    ]')
    check "shared $target + $alias in both orders" '' success
  done
done

PAGES='[
  {"id":20,"metadata":{"container":{"tags":[]}}},
  {"id":21,"metadata":{"container":{}}},
  {"id":22,"metadata":{"container":{"tags":null}}},
  {"id":23},
  {"id":24,"metadata":{"container":{"tags":["pr-123","pr-12x"]}}}
]'
check 'empty, missing, null and boundary tags' '' success

PAGES='[{"id":30,"metadata":{"container":{"tags":["pr-12"]}}}]
[{"id":31,"metadata":{"container":{"tags":["pr-12_arm64"]}}},
 {"id":32,"metadata":{"container":{"tags":["stable","pr-12"]}}}]'
check 'paginated arrays' '30,31' success

PAGES='[{"id":40,"metadata":{"container":{"tags":["pr-12"]}}}]'
LIST_FAIL=true
check 'list API failure after eligible output' '' failure
LIST_FAIL=false
PAGES='[{"id":41,"metadata":{"container":{"tags":["pr-12"]}}}]
not-json'
check 'malformed JSON after eligible page' '' failure

PAGES='[{"id":50,"metadata":{"container":{"tags":["pr-12"]}}},
 {"id":51,"metadata":{"container":{"tags":["pr-12-arm64"]}}}]'
DELETE_FAIL=50
check 'DELETE failure surfaces and later eligible version is attempted' '50,51' failure

printf '%s checks; %s failures\n' "$checks" "$failures"
[[ $failures -eq 0 ]]
