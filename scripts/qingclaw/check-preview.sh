#!/usr/bin/env bash
# Run in the unmodified client checkout before any build or signing steps.
set -euo pipefail

[[ "$GITHUB_REPOSITORY" == qinglion/yuejuan-builder &&
   "$GITHUB_EVENT_NAME" == workflow_dispatch &&
   "$GITHUB_REF" == refs/heads/ci/qingclaw-develop-1228 &&
   "$DEVELOP_PREVIEW" == true && "$REQUESTED_PUBLISH" == false &&
   "$QINGCLAW_DEPLOYMENT/$QINGCLAW_CHANNEL" == production/stable &&
   "$QINGCLAW_DSH_SHA" =~ ^[0-9a-f]{40}$ &&
   "$QINGCLAW_VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)-rc\.(0|[1-9][0-9]*)\.[0-9]{8}\.[1-9][0-9]*$ ]] || {
  echo 'Expected a manual, retain-only, production/stable RC preview with the reviewed release commit' >&2
  exit 1
}
ref=refs/remotes/origin/release
case "$QINGCLAW_DSH_REF" in
  release) ;;
  dsh-v?*)
    ref="refs/tags/$QINGCLAW_DSH_REF"
    git check-ref-format "$ref"
    git fetch --no-tags origin "$ref:$ref"
    ;;
  *) echo 'Preview must build release or a dsh-v* release tag' >&2; exit 1 ;;
esac
git fetch --no-tags origin refs/heads/release:refs/remotes/origin/release
[[ "$(git rev-parse HEAD)" == "$QINGCLAW_DSH_SHA" &&
   "$(git rev-parse --verify "$ref^{commit}")" == "$QINGCLAW_DSH_SHA" ]] &&
  git merge-base --is-ancestor HEAD refs/remotes/origin/release || {
    echo 'The selected SHA must match the checkout and the trusted release ref' >&2
    exit 1
  }
