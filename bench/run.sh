#!/usr/bin/env bash
# One validated comparison per NDJSON file. Pass load settings after the size.
set -euo pipefail
case ${1:-} in
    1|16) size=$1; shift ;;
    *) echo 'Usage: bash run.sh 1|16 [zig-http-bench run load options]' >&2; exit 2 ;;
esac

fixture=$(dirname "$0")/zig-out/bin/sendfile-fixture
bench=${BENCH:-zig-http-bench}
placement=()
if [[ -n ${SERVER_CPUS:-} ]]; then placement=(taskset -c "$SERVER_CPUS"); fi
pids=()
tmp=$(mktemp -d)
cleanup() {
    for pid in "${pids[@]}"; do
        kill "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    done
    for file in "$tmp/payload" "$tmp/direct" "$tmp/buffered"; do
        if [[ -f $file ]]; then rm -- "$file"; fi
    done
    rmdir -- "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

"$fixture" prepare "$tmp/payload" "$size"
ports=()
for mode in direct buffered; do
    "${placement[@]}" "$fixture" "$mode" "$tmp/payload" > "$tmp/$mode" &
    pid=$!
    pids+=("$pid")
    port=
    for ((i=0; i<500; ++i)); do
        if [[ -s $tmp/$mode ]] && read -r port < "$tmp/$mode"; then break; fi
        kill -0 "$pid"
        sleep 0.01
    done
    if [[ ! $port =~ ^[0-9]+$ ]]; then echo "$mode fixture failed to start" >&2; exit 1; fi
    ports+=("$port")
done

"$bench" run --url "http://127.0.0.1:${ports[0]}/" --pid "${pids[0]}" \
    --baseline "http://127.0.0.1:${ports[1]}/" --baseline-pid "${pids[1]}" \
    --name "file_${size}m" --expect-body-file "$tmp/payload" "$@"
for pid in "${pids[@]}"; do kill -0 "$pid"; done
