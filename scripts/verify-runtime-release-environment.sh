#!/usr/bin/env bash
set -euo pipefail

if [[ ${GITHUB_REPOSITORY:-} != mitosu-cloud/mitosu-runner-os-images ||
      ${GITHUB_REF:-} != refs/heads/main ||
      ${GITHUB_EVENT_NAME:-} != workflow_dispatch ||
      ${GITHUB_ACTOR_ID:-} != 1031878 ||
      ${GITHUB_ACTOR:-} != edhemphill ||
      ${GITHUB_TRIGGERING_ACTOR:-} != edhemphill ]]; then
  printf '%s\n' 'Runtime release requires the approved greenfield operator dispatching main.' >&2
  exit 1
fi

# Read the public policy without using a publishing token.
policy_url="https://api.github.com/repos/$GITHUB_REPOSITORY/environments/runtime-release"
if ! policy=$(curl --disable --proto '=https' --fail --silent --show-error \
  --connect-timeout 5 --max-time 20 \
  --header 'Accept: application/vnd.github+json' \
  --header 'X-GitHub-Api-Version: 2026-03-10' "$policy_url"); then
  printf '%s\n' 'Could not read the runtime-release environment policy.' >&2
  exit 1
fi

if ! jq --exit-status --slurp '
  length == 1 and (.[0] |
    .id == 24126755831 and .name == "runtime-release"
    and .can_admins_bypass == false
    and .deployment_branch_policy.protected_branches == false
    and .deployment_branch_policy.custom_branch_policies == true
    and (.protection_rules | type == "array" and length == 2
      and ([.[] | select(.type == "branch_policy")] | length == 1)
      and ([.[] | select(.type == "required_reviewers")] |
        length == 1 and .[0].prevent_self_review == false
        and (.[0].reviewers | type == "array" and length == 1
          and .[0].type == "User" and .[0].reviewer.id == 1031878
          and .[0].reviewer.login == "edhemphill"))))
' <<< "$policy" >/dev/null; then
  printf '%s\n' 'Runtime release requires the pinned operator environment with administrator bypass disabled.' >&2
  exit 1
fi

if ! branches=$(curl --disable --proto '=https' --fail --silent --show-error \
  --connect-timeout 5 --max-time 20 \
  --header 'Accept: application/vnd.github+json' \
  --header 'X-GitHub-Api-Version: 2026-03-10' "$policy_url/deployment-branch-policies"); then
  printf '%s\n' 'Could not read the runtime-release branch policy.' >&2
  exit 1
fi

if ! jq --exit-status --slurp '
  length == 1 and (.[0] |
    .total_count == 1
    and (.branch_policies | type == "array" and length == 1
      and .[0].id == 62842762 and .[0].name == "main" and .[0].type == "branch"))
' <<< "$branches" >/dev/null; then
  printf '%s\n' 'Runtime release requires the pinned main-only branch policy.' >&2
  exit 1
fi

printf '%s\n' 'Verified the pinned greenfield operator and main-only runtime-release policy.'
