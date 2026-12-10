# Does a scan's cost grow with the telegram transcript?

Written 2026-12-09 for the `scan-cost` unit of the parallel-to-skift cutover work: checking that the almanac scan loop is cheap enough to keep running as is.

## Verdict

Yes, the transcript parse grows linearly with the transcript, at about 4 ms per MB. It is too small to act on today. A prod scan takes about 22 s, and the parse is about 0.3 s of that. Recommendation: **nothing now.** Revisit when the telegram transcript passes 250 MB, or when the container gets a tight memory limit.

Every claim below carries a label:

- **measured**: read off prod or a local run.
- **inferred**: derived from measured numbers or from the code.
- **guess**: neither, flagged as such.

## What reads the transcripts

The tool-failures parse now lives in `src/transcript.rs` (`transcript::read`). It is the only production caller in the Rust code: the `bugsink-issues` scan (`src/workflows/bugsink_issues.rs`). It hands the errors to `bugsink::ship_from`, which sends the ones newer than the Bugsink cursor minus `OVERLAP` (one hour). **inferred** from the code.

The Go port (`transcript/transcript.go` `ReadDir`, called from `brine/bugsinkissues.go`) has the same whole-read shape and was not measured. If the Go path becomes prod, re-measure before relying on the trigger below.

Every scan reads every `.jsonl` file whole (`fs::read`), parses every line into a `serde_json::Value`, and keeps a map of every tool call id it has seen. Nothing in it remembers a byte offset. So its cost is proportional to the total bytes on disk, not to the bytes added since the last scan. **inferred** from the code, confirmed by the scaling runs below.

The puller does not have this problem. `puller/pull.sh` keeps a per-session cursor in `.cursors.json` and appends only new events. **inferred** from the code.

## Transcript size

| what | value | label |
|---|---|---|
| telegram transcript, 2026-12-09 21:51 | 69,325,542 bytes (69.3 MB) | measured, `ls -l` |
| all 13 transcripts | 72.7 MB; telegram is 95% | measured |
| telegram transcript, 2026-11 | 51 MB | `compose.prod.yaml` comment ("51 MB in 2026-11"), day not given, not re-measured |
| growth since then | about 0.6 MB/day if that was early November | inferred from the two sizes |
| bytes by event month: Sep 12.7 MB, Oct 24.4 MB, Nov 29.8 MB, Dec 1-9 2.5 MB | 0.3 to 1 MB/day | measured, by each line's `timestamp` |

## Prod scan duration

The daemon logs `scheduled scan finished` with `seconds` after each scheduled scan. That covers all three scans in order: `host-state`, `bugsink-issues`, `security-alerts`. The container was recreated at 2026-12-10T01:44Z (the skift deploy), so `docker compose logs` holds only five scans, not a day. Older logs went with the old container, and the store keeps no scan timings (`runs` holds workflow runs only). **measured.**

The `transcript-shipper: sent ...` line marks the moment the parse and the Bugsink send are done. It splits each scan in two:

| scan start (UTC) | total | start to shipper line | shipper line to end |
|---|---|---|---|
| 01:44:04 | 21.66 s | 0.27 s | 21.39 s |
| 01:59:27 | 21.45 s | 0.45 s | 21.00 s |
| 02:14:49 | 28.36 s | 0.35 s | 28.01 s |
| 02:30:19 | 22.12 s | 0.37 s | 21.75 s |
| 02:45:42 | 22.47 s | 0.37 s | 22.10 s |

- The scan start is the end time minus `seconds`. **inferred.**
- The start-to-shipper window holds `host-state`, the transcript parse, and one HTTP POST to Bugsink. The parse is at most 0.27 to 0.45 s of a 21 to 28 s scan, so 1 to 2%. **measured** as an upper bound.
- The other 21 s or more is the Bugsink API reads and the security-alerts GitHub reads. The logs can't split those two. The 37 open Bugsink issues each cost three sequential API calls (tags, history, events), so they are a likely large share. That share is a **guess**.
- Scans start about 15 min 22 s apart, so the 15-minute timer starts when the previous scan ends. **inferred.**

## Parse time, measured locally

The logs can't isolate the parse, so I timed `transcript::read` directly:

- **Setup:** a release build of a scratch crate that depends on this checkout at `origin/main` (`5cf8c0a`), with `ALMANAC_MODE` unset. It ran against copies of the prod transcripts. The bench is a macOS-native release build; prod is a debian-slim container, so absolute times may differ there.
- **Inputs:**
  - `rest`: the 12 small files, 3.4 MB.
  - `x1`: the real set, 72.7 MB.
  - `x2` and `x4`: the real set with the telegram file concatenated 2 and 4 times.
- **Runs:** seven per input, alternating inputs run by run. The Mac's load average was 30 to 40 from other builds, so the ranges are wide.

| input | bytes | median | range | file read alone | errors found |
|---|---|---|---|---|---|
| rest | 3.4 MB | 11 ms | 11-13 ms | 0.9 ms | 28 |
| x1 | 72.7 MB | 298 ms | 274-390 ms | 7 ms | 394 |
| x2 | 142.0 MB | 547 ms | 512-668 ms | 16 ms | 394 |
| x4 | 280.7 MB | 1140 ms | 1083-1544 ms | 41 ms | 394 |

All measured. What they show:

- **Linear JSON cost:** 3.4 to 4.1 ms per MB at every size. Doubling the bytes doubles the time. Caveat: `x2` and `x4` repeat the same ids, so the `calls` and `seen` maps don't grow with them. These runs show the JSON cost is linear. They don't show the whole `read` stays linear as the maps grow.
- **The work happened:** each run found the same 394 errors, and none was skipped as not-JSON or undated. The duplicated lines in `x2` and `x4` were parsed and then dropped by the id dedup. The `x1` time, 0.27 to 0.39 s, matches prod's 0.27 to 0.45 s start-to-shipper window. That match is loose: all five prod scans came from the first hour after a redeploy.
- **The limiter is JSON parsing on one core.** Reading the files is 2 to 4% of the time at `x1` and up (about 8% for `rest`). A loop that only runs `serde_json::from_slice::<Value>` over every line of `x1` takes 292 to 548 ms (median 357 ms, 7 runs), no more than the whole `read` (median 298 ms), within the noise. So the classifying and regex work around the parse costs little at this size. **measured**, by comparison rather than a profiler.
- **Memory:** a single `x1` read peaks at 83 MB resident, against 12 MB for `rest`. The whole file is held in memory during the parse. The prod container idles at 13 MiB and has no memory limit. **measured** locally (macOS, per the caveat above). Prod's peak is **inferred** to be similar.

## When it would matter

At 4 ms per MB, the parse reaches 1 s at about 250 MB of transcript. At 0.3 to 1 MB per day, that is 6 months to 1.5 years away. Even then it would be about 5% of today's 22 s scan, every 15 minutes. **inferred.**

Peak memory grows the same way, at about 1.15x the transcript (83 MB for 72.7 MB): about 290 MB per scan at 250 MB of transcript. That is harmless on this Mac unless someone adds a container memory limit. **inferred.**

The parse time also matters for a second reason, apart from its share of a scan. `transcript::read` is synchronous CPU and file I/O, called inside `async fn scan` (`src/workflows/bugsink_issues.rs:194`) with no `spawn_blocking`. While it runs, it blocks a runtime thread. At 0.3 s that is harmless. At 1 s it holds a thread for a full second every 15 minutes. **inferred** from the code.

## Recommendation

**Nothing now.** Today the parse costs about 0.3 s every 15 minutes. Most of a scan's time probably goes to network reads that don't depend on transcript size. That is a **guess**, by elimination: the parse is 1 to 2% and the rest is Bugsink and GitHub calls.

Revisit when any of these happens:

- The telegram transcript passes 250 MB.
- The prod parse passes about 1 s. The reason is the runtime-blocking point above, not its share of a scan: 10% of a scan would not fire before 250 MB anyway.
- The almanac container gets a memory limit under about 1.5 times the transcript size. Measured peak is 1.15x, and 1.5x leaves margin for a larger prod peak.

If it is revisited, there are two options:

- **Per-file byte offsets.** Each scan parses only new bytes. It keeps file names, and so the hashed `session` tag, stable. Costs:
  - It has to store an offset per file next to the Bugsink cursor.
  - It has to survive a truncated or replaced file. If a file is smaller than its offset, read it from the start.
  - Tool-call ids only resolve when the call and its result fall in the same read, so the offset should back up by a margin.
- **Rotation in the puller**, for example a new file per month, plus a read that skips files untouched since the cursor minus `OVERLAP`. This bounds the parse to the current month. Cost: each rotation changes the file name. That changes the `session` key Bugsink groups by, and it needs a change to `puller/pull.sh`.

Offsets are the better fit. They bound the work to what changed and don't change any key. That preference is **inferred** from the code. Neither option was prototyped.

## Reproduce

Copy the transcripts dir to a scratch area. Build this crate there in release, pointing `brined-almanac` at a checkout by path. Run `scan-cost-bench 7 <dir> <dir> ...`.

```rust
use std::{env, fs, path::Path, time::Instant};

fn io_only(dir: &Path) -> u64 {
    let mut bytes = 0;
    for e in fs::read_dir(dir).unwrap() {
        let p = e.unwrap().path();
        if p.extension().is_some_and(|x| x == "jsonl") {
            bytes += fs::read(&p).unwrap().len() as u64;
        }
    }
    bytes
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let runs: usize = args[0].parse().unwrap();
    println!("dir\trun\tbytes\tio_ms\tread_ms\terrors");
    for run in 0..runs {
        for d in &args[1..] {
            let dir = Path::new(d);
            let t = Instant::now();
            let bytes = io_only(dir);
            let io = t.elapsed().as_secs_f64() * 1e3;
            let t = Instant::now();
            let r = brined_almanac::transcript::read(dir).unwrap();
            let rd = t.elapsed().as_secs_f64() * 1e3;
            println!("{d}\t{run}\t{bytes}\t{io:.1}\t{rd:.1}\t{}", r.errors.len());
        }
    }
}
```

## Follow-ups

- **Per-scan timing.** Log each scan's duration on its own, or at least `bugsink-issues` and `security-alerts`. Today the 21 s that isn't the parse can't be attributed from the logs.
- **Keep logs across deploys.** A redeploy drops every earlier scan line. Keep a log file in `$STATE`, or ship the logs somewhere, so the next look at this has more than an hour of history.
