#!/usr/bin/env bash

# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export CALLS="$tmp/calls"
export TEST_DIGEST="$(printf 'a%.0s' {1..64})"

cat > "$tmp/bin/openshell" <<'SH'
#!/usr/bin/env bash
printf '{"compute_drivers":[{"name":"%s"}]}\n' "${TEST_DRIVER:-kubernetes}"
SH
cat > "$tmp/bin/kubectl" <<'SH'
#!/usr/bin/env bash
echo "${TEST_CONTEXT:-k3d-local}"
SH
cat > "$tmp/bin/k3d" <<'SH'
#!/usr/bin/env bash
echo "k3d $*" >> "$CALLS"
if [[ "$1" == cluster ]]; then
    echo '[{"name":"local","serversRunning":1}]'
else
    exit "${TEST_IMPORT_STATUS:-0}"
fi
SH
cat > "$tmp/bin/docker" <<'SH'
#!/usr/bin/env bash
set -eu
echo "docker $*" >> "$CALLS"
case "$1" in
    --version) echo 'Docker test stub' ;;
    push)
        attempt=1
        if [[ -n "${TEST_PUSH_ATTEMPTS_FILE:-}" ]]; then
            if [[ -f "$TEST_PUSH_ATTEMPTS_FILE" ]]; then
                attempt=$(( $(cat "$TEST_PUSH_ATTEMPTS_FILE") + 1 ))
            fi
            printf '%s\n' "$attempt" > "$TEST_PUSH_ATTEMPTS_FILE"
        fi
        if [[ -n "${TEST_PUSH_FAIL_BEFORE:-}" && "$attempt" -le "$TEST_PUSH_FAIL_BEFORE" ]]; then
            echo "${TEST_PUSH_ERROR:-failed commit on ref: net/http: timeout awaiting response headers}" >&2
            exit 1
        fi
        if [[ "${2:-}" == --digestfile && "${TEST_SKIP_DIGEST:-0}" != 1 ]]; then
            printf '%s\n' "${TEST_PUSH_DIGEST:-sha256:$TEST_DIGEST}" > "$3"
        fi
        if [[ "${TEST_PUSH_STATUS:-0}" -ne 0 && -n "${TEST_PUSH_ERROR:-}" ]]; then
            echo "$TEST_PUSH_ERROR" >&2
        fi
        exit "${TEST_PUSH_STATUS:-0}"
        ;;
    image) printf '["%s@sha256:%s"]\n' "${TEST_INSPECT_REPOSITORY:-registry.test/team/gator}" "$TEST_DIGEST" ;;
esac
SH
chmod +x "$tmp/bin/"*
ln -s docker "$tmp/bin/podman"
export PATH="$tmp/bin:$PATH"

fail() { echo "error: $*" >&2; exit 1; }
log() { echo "$*" >&2; }
require_cmd() { command -v "$1" >/dev/null || fail "missing $1"; }
source "$SCRIPT_DIR/image.sh"

run_transport() (
    OPENSHELL_BIN=openshell
    GATEWAY=test
    AGENT_IMAGE="${TEST_IMAGE:-}"
    K3D_CLUSTER="${TEST_CLUSTER:-}"
    PUBLISH_IMAGE="${TEST_PUBLISH:-}"
    CONTAINER_ENGINE="${TEST_ENGINE:-docker}"
    if [[ "${TEST_USE_DEFAULT_PUSH_RETRY_DELAY:-0}" == 1 ]]; then
        unset OPENSHELL_AGENT_PUSH_RETRY_DELAY_SECONDS
    else
        export OPENSHELL_AGENT_PUSH_RETRY_DELAY_SECONDS="${TEST_PUSH_RETRY_DELAY:-0}"
    fi
    unset _CONTAINER_ENGINE_LOADED CONTAINER_ENGINE_TARGET
    prepare_agent_image_transport
    if [[ "$IMAGE_MODE" == prebuilt ]]; then
        echo "$AGENT_IMAGE"
    else
        deliver_agent_image "${PUBLISH_IMAGE:-openshell/agent-gator:test}"
        echo "$SANDBOX_FROM"
    fi
)

expect_failure() {
    if "$@" > "$tmp/out" 2> "$tmp/error"; then
        fail 'expected failure'
    fi
}

TEST_CLUSTER=local run_transport > "$tmp/out"
grep -Fq 'k3d image import --cluster local openshell/agent-gator:test' "$CALLS"
grep -Fxq 'openshell/agent-gator:test' "$tmp/out"
echo 'ok - Kubernetes local import targets the explicit k3d cluster'

TEST_PUBLISH=registry.test/team/gator:tooling run_transport > "$tmp/out"
grep -Fq 'docker push registry.test/team/gator:tooling' "$CALLS"
grep -Fxq "registry.test/team/gator@sha256:$TEST_DIGEST" "$tmp/out"
echo 'ok - registry delivery resolves a pinned digest'
TEST_PUBLISH=docker.io/team/gator:tooling TEST_INSPECT_REPOSITORY=team/gator \
    run_transport > "$tmp/out"
grep -Fxq "docker.io/team/gator@sha256:$TEST_DIGEST" "$tmp/out"
echo 'ok - Docker Hub digest normalization preserves the explicit registry'

: > "$CALLS"
pushed_digest="sha256:$(printf 'b%.0s' {1..64})"
TEST_ENGINE=podman TEST_PUBLISH=registry.test/team/gator:tooling \
    TEST_PUSH_DIGEST="$pushed_digest" run_transport > "$tmp/out"
grep -Fxq "registry.test/team/gator@$pushed_digest" "$tmp/out"
grep -Fq 'push --digestfile ' "$CALLS"
if grep -Fq 'image inspect' "$CALLS"; then
    fail 'Podman registry delivery used the local image digest'
fi
TEST_ENGINE=podman TEST_PUBLISH=registry.test/team/gator:tooling \
    TEST_PUSH_DIGEST=malformed expect_failure run_transport
TEST_ENGINE=podman TEST_PUBLISH=registry.test/team/gator:tooling \
    TEST_SKIP_DIGEST=1 expect_failure run_transport
TEST_ENGINE=podman TEST_PUBLISH=registry.test/team/gator:tooling \
    TEST_PUSH_STATUS=1 expect_failure run_transport
echo 'ok - Podman uses the pushed manifest digest and rejects missing or invalid digests'

: > "$CALLS"
TEST_IMAGE="registry.test/team/gator@sha256:$TEST_DIGEST" run_transport > "$tmp/out"
[[ ! -s "$CALLS" ]] || fail 'prebuilt path contacted local image/cluster tools'
echo 'ok - prebuilt path needs no local image engine or kube context'

expect_failure run_transport
grep -Fq 'Kubernetes needs' "$tmp/error"
TEST_CLUSTER=local TEST_CONTEXT=remote expect_failure run_transport
TEST_CLUSTER=missing expect_failure run_transport
TEST_CLUSTER=local TEST_IMPORT_STATUS=1 expect_failure run_transport
TEST_CLUSTER=local TEST_ENGINE=podman expect_failure run_transport
TEST_CLUSTER=local TEST_PUBLISH=registry.test/team/gator:tag expect_failure run_transport
TEST_CLUSTER=local TEST_IMAGE="registry.test/team/gator@sha256:$TEST_DIGEST" expect_failure run_transport
TEST_IMAGE=registry.test/team/gator:latest expect_failure run_transport
TEST_PUBLISH=registry.test/team/gator:tag TEST_PUSH_STATUS=1 expect_failure run_transport
TEST_PUBLISH=registry.test/team/gator:tag TEST_INSPECT_REPOSITORY=other.test/gator expect_failure run_transport
TEST_PUBLISH='implicit-tag' expect_failure run_transport
TEST_PUBLISH=implicit/repository:tag expect_failure run_transport
TEST_DRIVER=vm expect_failure run_transport
echo 'ok - ambiguous targets, conflicting options, and failed delivery fail closed'

TEST_DRIVER=docker run_transport > "$tmp/out"
grep -Fxq 'openshell/agent-gator:test' "$tmp/out"
echo 'ok - Docker delivery retains the local-engine path'
TEST_DRIVER=podman TEST_ENGINE=podman run_transport > "$tmp/out"
grep -Fxq 'openshell/agent-gator:test' "$tmp/out"
echo 'ok - Podman delivery retains the local-engine path'

cat > "$tmp/bin/sleep" <<'SH'
#!/usr/bin/env bash
echo "sleep $*" >> "$CALLS"
SH
chmod +x "$tmp/bin/sleep"

# Transient Docker push failure recovers on retry and resolves RepoDigests.
: > "$CALLS"
rm -f "$tmp/attempts"
TEST_USE_DEFAULT_PUSH_RETRY_DELAY=1 TEST_PUSH_ATTEMPTS_FILE="$tmp/attempts" TEST_PUSH_FAIL_BEFORE=1 \
    TEST_PUSH_ERROR='net/http: timeout awaiting response headers' \
    TEST_PUBLISH=registry.test/team/gator:tooling \
    run_transport > "$tmp/out" 2> "$tmp/error"
[[ "$(grep -c '^docker push registry.test/team/gator:tooling$' "$CALLS")" == 2 ]] || fail 'expected 2 docker push attempts'
grep -Fq 'sleep 5' "$CALLS" || fail 'expected default 5s backoff between retries'
grep -Fq 'push attempt 1/3 failed: net/http: timeout awaiting response headers; retrying in 5s' "$tmp/error" || fail 'missing retry log for docker attempt 1'
grep -Fxq "registry.test/team/gator@sha256:$TEST_DIGEST" "$tmp/out" || fail 'expected pinned digest output after docker retry'
echo 'ok - transient Docker push failures retry with logging and still resolve digest'

# Transient Podman push failure recovers on retry and resolves the final --digestfile.
: > "$CALLS"
rm -f "$tmp/attempts"
TEST_ENGINE=podman TEST_PUSH_ATTEMPTS_FILE="$tmp/attempts" TEST_PUSH_FAIL_BEFORE=2 \
    TEST_PUSH_ERROR='blob upload timeout' \
    TEST_PUBLISH=registry.test/team/gator:tooling \
    TEST_PUSH_DIGEST="$pushed_digest" \
    run_transport > "$tmp/out" 2> "$tmp/error"
[[ "$(grep -c 'push --digestfile ' "$CALLS")" == 3 ]] || fail 'expected 3 podman push attempts'
grep -Fq 'push attempt 1/3 failed: blob upload timeout; retrying in 0s' "$tmp/error" || fail 'missing retry log for podman attempt 1'
grep -Fq 'push attempt 2/3 failed: blob upload timeout; retrying in 0s' "$tmp/error" || fail 'missing retry log for podman attempt 2'
grep -Fxq "registry.test/team/gator@$pushed_digest" "$tmp/out" || fail 'expected pinned digest output after podman retries'
echo 'ok - transient Podman push failures retry with logging and still resolve digest'

# Persistent push failure (e.g. authentication error) exhausts bounded attempts and surfaces actionable error.
: > "$CALLS"
rm -f "$tmp/attempts"
TEST_PUSH_ATTEMPTS_FILE="$tmp/attempts" TEST_PUSH_STATUS=1 \
    TEST_PUSH_ERROR='unauthorized: authentication required' \
    TEST_PUBLISH=registry.test/team/gator:tooling \
    expect_failure run_transport
[[ "$(cat "$tmp/attempts")" == 3 ]] || fail 'expected bounded 3 push attempts on persistent failure'
grep -Fq 'push attempt 1/3 failed: unauthorized: authentication required; retrying in 0s' "$tmp/error" || fail 'missing persistent failure attempt 1 log'
grep -Fq 'push attempt 2/3 failed: unauthorized: authentication required; retrying in 0s' "$tmp/error" || fail 'missing persistent failure attempt 2 log'
grep -Fq 'error: image push failed after 3/3 attempts: unauthorized: authentication required' "$tmp/error" || fail 'missing actionable persistent push error'
echo 'ok - persistent push failure stops after bounded retries with actionable error'

OPENSHELL_AGENT_PUSH_MAX_ATTEMPTS=0 TEST_PUBLISH=registry.test/team/gator:tooling expect_failure run_transport
TEST_PUSH_RETRY_DELAY=bad TEST_PUBLISH=registry.test/team/gator:tooling expect_failure run_transport
echo 'ok - invalid push retry settings fail closed'
