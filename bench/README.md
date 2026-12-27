# Independent Linux file benchmark

This compares two copies of the same loopback HTTP/1.1 fixture. Both use
`zig-sendfile` with a 64 KiB output buffer, a fresh positional reader per
request and a shared immutable file. The candidate sets `immutable_files`.
The baseline leaves it disabled. Each completed candidate response must
send at least one byte via Linux `sendfile` and each baseline response
must use zero direct bytes. A mismatch terminates that process.

Run with Zig 0.17.1 and a `zig-http-bench` build supporting
`run --expect-body-file`. These commands start at the package root.

```bash
(cd bench && zig build test install -Doptimize=fast)
out=$(mktemp -d)
for size in 1 16; do
    bash bench/run.sh "$size" --clients 4 --pairs 6 --order randomized \
        --seed 20261227 --warmup-ms 200 --duration-ms 1500 > "$out/$size.ndjson"
    zig-http-bench report "$out/$size.ndjson" --html "$out/$size.html"
    zig-http-bench check "$out/$size.ndjson" --max-cpu-ratio 1.00
done
```

The first argument sets the file size in MiB. The script starts each
process on a separate ephemeral port, supplies both PIDs for CPU sampling
and removes the temporary data after stopping both processes. Each timed
request includes a byte comparison with the deterministic binary payload.
The generator and server share loopback and memory bandwidth. A sustained
CPU gain per request may have a smaller effect on end-to-end throughput.

Set `BENCH` to override the driver executable. For an isolated run, set
`SERVER_CPUS` to pin both servers with Linux `taskset` and pass
`--client-cpus` to the driver. Choose disjoint physical cores. For a quick
functional check use `--clients 2 --pairs 1 --requests 8` without the
duration or warmup options. One pair yields an inconclusive comparison.

## Linux measurements

Zig 0.17.1 fast build, Linux Ryzen 7 7840HS, driver revision
`a44040c`, December 26, 2026 local time. The generator used CPUs
`0-3,8-11` and the fixture processes used `4-7,12-15`. Both siblings of
each physical core stayed together. All runs checked every response
against the same input file. Each row covers six randomized pairs of
four clients with seed 20261227. Values are median direct-to-buffered
ratios with paired 95% bootstrap intervals.

| Workload | CPU per request | Requests per second | p99 latency |
| --- | ---: | ---: | ---: |
| 1 MiB continuous | 0.340 [0.332, 0.347] | 0.975 [0.942, 0.991] | 1.110 [0.798, 1.485] |
| 16 MiB continuous | 0.322 [0.314, 0.325] | 1.011 [0.980, 1.060] | 0.803 [0.671, 1.336] |
| 1 MiB paced | 0.378 [0.361, 0.395] | 1.000 [1.000, 1.006] | 0.115 [0.080, 0.190] |
| 16 MiB paced | 0.373 [0.367, 0.380] | 0.999 [0.998, 1.000] | 1.132 [0.827, 1.269] |

The continuous tests used the warmup and duration above. At 1 MiB,
server CPU time per response fell from 246 to 83 µs. At 16 MiB it
fell from 3,878 to 1,248 µs. The generator consumed nearly four CPU
cores validating the 1 MiB transfers. Run order affected latency for
both sizes. These tests establish no general end-to-end speedup.

The first paced trial used a 250 ms warmup and a two-second deadline
at 2,048 requests/s with 1 MiB bodies. The generator missed 4 of 24,576
scheduled starts for direct transfers and 18 for buffered transfers
in the measured phases. Some warmups also missed scheduled starts.
The driver correctly failed that trial. All started requests completed
with the correct bytes.

The two paced rows instead used an exact 4 GiB per phase at 2 GiB/s
with no warmup. This permits late requests to finish. Latency includes
any scheduling delay. All 52,224 requests completed. The 1 MiB run
passed the strict throughput, latency and CPU gates. At 16 MiB the p99
interval crossed the 1.10 ceiling. The CPU reduction held in both runs.

```bash
for size in 1 16; do
    SERVER_CPUS=4-7,12-15 bash bench/run.sh "$size" --client-cpus 0-3,8-11 \
        --clients 4 --pairs 6 --order randomized --seed 20261227 --cooldown-ms 500 \
        --rate "$((2048 / size))" --requests "$((4096 / size))" > "$out/paced-$size.ndjson"
    zig-http-bench check "$out/paced-$size.ndjson" --max-cpu-ratio 1.00 --strict
done
```
