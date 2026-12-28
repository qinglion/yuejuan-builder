#!/usr/bin/env bash
# Run in the unmodified client checkout before any build or signing steps.
set -euo pipefail

[[ "$GITHUB_REPOSITORY" == qinglion/yuejuan-builder &&
   "$GITHUB_EVENT_NAME" == workflow_dispatch &&
   "$GITHUB_REF" == refs/heads/ci/qingclaw-develop-1228 &&
   "$DEVELOP_PREVIEW" == true && "$REQUESTED_PUBLISH" == false &&
   "$QINGCLAW_DEPLOYMENT/$QINGCLAW_CHANNEL" == production/stable &&
   "$QINGCLAW_DSH_REF" =~ ^[0-9a-f]{40}$ &&
   "$QINGCLAW_VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)-rc\.(0|[1-9][0-9]*)\.[0-9]{8}\.[1-9][0-9]*$ ]] || {
  echo 'Expected a manual, retain-only, production/stable RC preview with the reviewed beta commit' >&2
  exit 1
}
git fetch --no-tags origin refs/heads/beta:refs/remotes/origin/beta
[[ "$(git rev-parse HEAD)" == "$QINGCLAW_DSH_REF" && "$(git rev-parse origin/beta)" == "$QINGCLAW_DSH_REF" ]] || {
  echo 'The selected SHA must equal both the checked-out client and the current beta tip' >&2
  exit 1
}
