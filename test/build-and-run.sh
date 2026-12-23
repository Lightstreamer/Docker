#!/usr/bin/env bash
# Build every image, and for every full-edition variant, run it and verify
# the server answers HTTP 2xx on port 8080 within 60 seconds (smoke test).
# Base-edition variants are built (which validates the Dockerfile) but not
# run — they ship without conf/*.xml and cannot start standalone.
#
# The probe URL is /lightstreamer/healthcheck. The server answers 200 there
# only if the healthcheck is enabled in its configuration (in 8.x it answers
# 4xx otherwise), so on 8.x this is a real health check, and the image's conf
# must enable it. On 7.x the feature is disabled in the shipped configuration
# and the server still answers 200 (its generic "invalid URI" page, as for any
# /lightstreamer/* URL, observed on 7.4.9), so there a 2xx only proves that
# the server started and serves HTTP.
#
# Tests whatever is currently on disk. Run ./update.sh first if versions.json
# or a template changed.
#
# Exit 0 on all-green. Non-zero if any build or run fails.

set -Eeuo pipefail

cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."

command -v docker >/dev/null || { echo "docker is required" >&2; exit 1; }
command -v curl >/dev/null   || { echo "curl is required" >&2; exit 1; }

shopt -s nullglob
image_dirs=( [0-9]*/*/Dockerfile )
image_dirs=( "${image_dirs[@]%/Dockerfile}" )
(( ${#image_dirs[@]} > 0 )) || { echo "no images to test (run ./update.sh first?)" >&2; exit 1; }

# Clean up any leftover test containers on exit (Ctrl-C, errors, normal exit).
cleanup() {
    # shellcheck disable=SC2046
    docker ps -aq --filter 'label=lightstreamer-check' \
        | xargs -r docker rm -f >/dev/null 2>&1 || true
}
trap cleanup EXIT

pass=0 fail=0 skip=0
failures=()

for dir in "${image_dirs[@]}"; do
    tag="lightstreamer-check:$(tr '/' '-' <<<"$dir")"
    printf '\n=== %s ===\n' "$dir"

    # --- build ---
    if ! docker build -t "$tag" "$dir" >/tmp/build.log 2>&1; then
        echo "BUILD FAILED"
        tail -20 /tmp/build.log
        fail=$((fail + 1))
        failures+=("build: $dir")
        continue
    fi
    echo "build OK"

    # --- run (skip for base — no conf) ---
    if [[ "$dir" == *-base ]]; then
        echo "run:  SKIP (base edition; needs downstream conf)"
        skip=$((skip + 1))
        pass=$((pass + 1))
        continue
    fi

    cid=$(docker run -d --label lightstreamer-check \
              -p 127.0.0.1:0:8080 "$tag")
    port=$(docker port "$cid" 8080 | awk -F: '{print $NF; exit}')

    # Wait up to 60s for the server to answer 2xx on the probe URL (see the
    # header note), OR for the container to die. `curl -f` makes non-2xx
    # count as failure, so we keep polling while the server is still starting.
    started=false
    deadline=$((SECONDS + 60))
    while (( SECONDS < deadline )); do
        if curl -fsS --connect-timeout 3 --max-time 5 \
                -o /dev/null "http://127.0.0.1:${port}/lightstreamer/healthcheck" 2>/dev/null; then
            started=true
            break
        fi
        if ! docker ps -q --no-trunc | grep -q "$cid"; then
            break   # container exited early
        fi
        sleep 1
    done

    if $started; then
        echo "run:  OK (HTTP server responded on port ${port})"
        pass=$((pass + 1))
    else
        echo "RUN FAILED — last 30 lines of container logs:"
        docker logs "$cid" 2>&1 | tail -30 | sed 's/^/  /'
        fail=$((fail + 1))
        failures+=("run: $dir")
    fi
    docker rm -f "$cid" >/dev/null 2>&1 || true
done

echo
echo '========================================'
printf 'Total images:            %d\n' "${#image_dirs[@]}"
printf '  Passed:                %d\n' "$pass"
printf '  Failed:                %d\n' "$fail"
printf '  Runtime skipped (base): %d\n' "$skip"

if (( fail > 0 )); then
    echo
    echo 'Failures:'
    printf '  %s\n' "${failures[@]}"
    exit 1
fi
