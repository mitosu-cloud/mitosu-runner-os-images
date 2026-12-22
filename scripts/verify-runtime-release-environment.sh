#!/usr/bin/env bash
set -euo pipefail

if [[ ${GITHUB_REPOSITORY:-} != mitosu-cloud/mitosu-runner-os-images ||
      ${GITHUB_REF:-} != refs/heads/main ]]; then
  printf '%s\n' 'Runtime release requires the main branch of mitosu-cloud/mitosu-runner-os-images.' >&2
  exit 1
fi

# The repository is public. Read the policy without the publishing token.
if ! policy=$(curl --disable --proto '=https' --fail --silent --show-error \
  --connect-timeout 5 --max-time 20 \
  --header 'Accept: application/vnd.github+json' \
  --header 'X-GitHub-Api-Version: 2026-03-10' \
  "https://api.github.com/repos/$GITHUB_REPOSITORY/environments/runtime-release"); then
  printf '%s\n' 'Could not read the runtime-release environment policy.' >&2
  exit 1
fi

if ! jq --exit-status --slurp '
  length == 1 and (.[0] |
    .name == "runtime-release"
    and .can_admins_bypass == false
    and ([.protection_rules[] | select(.type == "required_reviewers")] |
      length == 1 and .[0].prevent_self_review == true
      and (.[0].reviewers | type == "array" and length > 0)))
' <<< "$policy" >/dev/null; then
  printf '%s\n' 'Runtime release requires reviewers, prevention of self-review, and disabled administrator bypass.' >&2
  exit 1
fi

printf '%s\n' 'Verified the independent review policy for runtime-release.'
