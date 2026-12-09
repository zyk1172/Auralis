#!/usr/bin/env bash
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
set -euo pipefail

commit="${1:?Provide the release commit SHA}"
repository="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"

# A tag pushed alongside main can be picked up before its CI run is visible in the API.
for attempt in {1..6}; do
  run_id="$(gh api --method GET "repos/${repository}/actions/workflows/ci.yml/runs" \
    -f branch=main -f head_sha="${commit}" \
    --jq '[.workflow_runs[] | select(.event == "push" or .event == "workflow_dispatch")] | max_by(.run_number) | .id // empty')"
  if [[ -n "${run_id}" ]]; then break; fi
  if (( attempt < 6 )); then sleep 15; fi
done

if [[ -z "${run_id}" ]]; then
  echo "::error::Apple CI has no main-branch run for ${commit}. Run Apple CI on the release commit before publishing." >&2
  exit 1
fi

echo "Waiting for Apple CI at https://github.com/${repository}/actions/runs/${run_id}"
while true; do
  result="$(gh api "repos/${repository}/actions/runs/${run_id}" --jq 'if .status == "completed" then .conclusion else "pending" end')"
  case "${result}" in
    success) exit 0 ;;
    pending) sleep 30 ;;
    *)
      echo "::error::Apple CI did not pass for ${commit} (run ${run_id}, ${result})." >&2
      exit 1
      ;;
  esac
done
