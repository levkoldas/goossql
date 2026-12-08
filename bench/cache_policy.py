#!/usr/bin/env python3
"""Compare production scan-aware CLOCK with S3-FIFO on recorded read-only SQL page demands."""
import argparse
from collections import Counter, OrderedDict
from dataclasses import dataclass
import json
from pathlib import Path
import random
import re
import shlex
import subprocess

from build_metadata import ROOT, identity
from support import save_json

SDK = ROOT / "build/public"
IMAGE_WRITER = ROOT / "build/tests/canonical_image"
REFERENCES = {"paper": "https://doi.org/10.1145/3600006.3613147",
              "reference": "https://github.com/Thesys-lab/sosp23-s3fifo"}
PAGE_BYTES = 4096
PIN_CAPACITY = 16
ROWS = 44
PAYLOAD = 3072
SEED = 20261204
HOT_KEYS = (3, 12, 24, 36, 40)
FRAME_COUNTS = (16, 24, 32)


def directory_slots(entries):
    return 1 << (max(2, 2 * entries) - 1).bit_length()


def cache_bytes(frames, charges):
    return (charges["ROOT"] + frames * (PAGE_BYTES + charges["FRAME"]) + PIN_CAPACITY * charges["PIN"]
            + directory_slots(frames) * charges["SLOT"])


def candidate_layout(frames, charges):
    """Keep all production charges and account for bounded additional storage.

    Two 32-bit links and a queue/frequency byte fit in 16 bytes per resident.
    Ghosts reserve full 64-bit IDs plus two links, and use a separate <=50%-full
    directory with production-sized slots. 64 bytes cover the queue controls.
    These are proposed native capacity charges, not Python replay object sizes.
    """
    ghosts = frames - (frames + 9) // 10
    extra = {"controls": 64, "resident_links_and_credit": 16 * frames,
             "ghost_ids_and_links": 16 * ghosts, "ghost_directory": directory_slots(ghosts) * charges["SLOT"]}
    return cache_bytes(frames, charges) + sum(extra.values()), extra


class S3FIFO:
    """Fixed-size pages. SOSP §4.1 credits with the reference's elastic S/M split."""

    def __init__(self, capacity):
        self.capacity = capacity
        self.main_limit = capacity - (capacity + 9) // 10
        self.small, self.main, self.ghost = OrderedDict(), OrderedDict(), OrderedDict()

    def access(self, page):
        for queue in (self.small, self.main):
            if page in queue:
                queue[page] = min(queue[page] + 1, 3)
                return True

        from_ghost = page in self.ghost
        if from_ghost:
            del self.ghost[page]
        while len(self.small) + len(self.main) == self.capacity:
            if len(self.main) > self.main_limit or not self.small:
                while True:
                    victim, credit = self.main.popitem(last=False)
                    if not credit:
                        break
                    self.main[victim] = credit - 1
            else:
                while self.small:
                    victim, credit = self.small.popitem(last=False)
                    if credit >= 2:
                        self.main[victim] = 0
                    else:
                        self.ghost[victim] = None
                        if len(self.ghost) > self.main_limit:
                            self.ghost.popitem(last=False)
                        break
        (self.main if from_ghost else self.small)[page] = 0
        return False


def instrument(source):
    # Local copy of emitted C only. Fail closed if the pinned emitter changes
    # signature/body style or generates more than one native specialization.
    pattern = (r"^static (gs_page_cache_Result_g\d+) (gs_page_cache_acquire_metered_g\d+)"
               r"\(([^\n]+)\) \{\n.*?^\}\n")
    matches = list(re.finditer(pattern, source, re.MULTILINE | re.DOTALL))
    if len(matches) != 1:
        raise ValueError(f"expected 1 generated native cache-acquire definition, found {len(matches)}")
    match = matches[0]
    result, name, parameters = match.groups()
    arg_names = [param.strip().rsplit(None, 1)[-1].lstrip("*") for param in parameters.split(",")]
    if not {"c_g", "page_id_g", "scan_g"}.issubset(arg_names):
        raise ValueError(f"unexpected cache-acquire parameters: {arg_names}")
    forward = ", ".join(arg_names)
    original = match[0].replace(f" {name}(", f" {name}_untraced(", 1)
    wrapper = f"""
extern void cache_trace_access(uint64_t, uint64_t, uint64_t, unsigned, unsigned, int32_t);
static {result} {name}({parameters}) {{
    uint64_t pins = c_g.control_g->pin_count_g;
    {result} result = {name}_untraced({forward});
    cache_trace_access(c_g.control_g->identity_g, pins, page_id_g, scan_g, result.hit_g, result.status_g);
    return result;
}}
"""
    return source[:match.start()] + original + wrapper + source[match.end():]


def fixture(output):
    setup = ["CREATE TABLE cache_trace(id BIGINT PRIMARY KEY, payload BLOB NOT NULL)",
             f"INSERT INTO cache_trace WITH RECURSIVE q(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM q WHERE i<{ROWS}) "
             f"SELECT i,X'{bytes(range(256)).hex() * (PAYLOAD // 256)}' FROM q"]
    sql = output / "setup.sql"
    sql.write_text(";\n".join(setup) + ";\n", encoding="utf-8")
    database = output / "pages.gsdb"
    with database.open("xb") as stream:
        subprocess.run([IMAGE_WRITER, *setup], stdout=stream, check=True, cwd=ROOT)
    rng = random.Random(SEED)
    cold_keys = tuple(key for key in range(1, ROWS + 1) if key not in HOT_KEYS)
    workload = [("H", key) for key in HOT_KEYS] * 3
    for cycle in range(16):
        if cycle % 2 == 0:
            workload.append(("S", 0))
        for _ in range(16):
            workload.append(("H", rng.choice(HOT_KEYS)) if rng.randrange(8) else ("C", rng.choice(cold_keys)))
    demands = output / "workload.txt"
    demands.write_text("".join(f"{kind} {key}\n" for kind, key in workload), encoding="ascii")
    return sql, database, demands, workload


@dataclass
class Tally:
    requests: int = 0
    clock_misses: int = 0
    s3fifo_misses: int = 0
    scan_hints: int = 0
    index_probes: int = 0

    def record(self, scan, hit, fifo_hit):
        self.requests += 1
        self.scan_hints += scan
        self.clock_misses += not hit
        self.s3fifo_misses += not fifo_hit

    def report(self):
        return {**vars(self), "clock_miss_ratio": self.clock_misses / self.requests,
                "s3fifo_miss_ratio": self.s3fifo_misses / self.requests}


def compare(trace, baseline, workload, budget, candidate_frames):
    fifo = S3FIFO(candidate_frames)
    tally = {kind: Tally() for kind in ("S", "H", "C", "total")}
    current = None
    hits = misses = 0
    pages, caches = set(), set()
    measured = []
    measured_scans, low_priority = set(), set()
    with trace.open(encoding="ascii") as recorded, baseline.open(encoding="ascii") as control:
        untraced = iter(control)
        for line in recorded:
            event, *fields = line.split()
            if event == "A":
                cache, pins, page, scan, hit = map(int, fields)
                if pins or scan not in (0, 1) or hit not in (0, 1):
                    raise ValueError("invalid cache demand or overlapping pins: candidate replay not applicable")
                caches.add(cache)
                fifo_hit = fifo.access(page)  # include open and prepare demands in warm state
                if current is not None:
                    pages.add(page)
                    if current == "S":
                        measured_scans.add(page)
                        if scan:
                            low_priority.add(page)
                    hits += hit
                    misses += not hit
                    tally[current].record(scan, hit, fifo_hit)
                    tally["total"].record(scan, hit, fifo_hit)
                continue
            if line != next(untraced, None):
                raise ValueError("instrumented SQL counters differ from the unmodified SDK")
            if event == "B":
                live, retained = map(int, fields)
                # Live is a subset of retained; these frames are all live.
                if live != budget or retained != budget:
                    raise ValueError(f"production cache budget: live={live}, retained={retained}, computed={budget}")
            elif event == "S" and current is None:
                current, key = fields
                measured.append((current, int(key)))
                hits = misses = 0
            elif event == "E" and current is not None:
                actual_hits, actual_misses, probes = map(int, fields)
                if (hits, misses) != (actual_hits, actual_misses):
                    raise ValueError(f"trace and public counters disagree at {measured[-1]}: "
                                     f"trace={(hits, misses)}, public={(actual_hits, actual_misses)}")
                tally[current].index_probes += probes
                tally["total"].index_probes += probes
                current = None
            else:
                raise ValueError(f"unexpected cache trace record {line!r}")
        if next(untraced, None) is not None:
            raise ValueError("instrumented SQL did not finish all control statements")
    if current is not None or measured != workload or len(caches) != 1 or 0 in caches:
        raise ValueError("trace did not cover the whole workload on a single clean cache")
    return tally, len(pages), len(measured_scans), len(low_priority)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cc", default="cc")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True)
    sdk = SDK / "libgoossql.a"
    generated = SDK / "goossql_generated.c"
    generated_header = SDK / "goossql_generated.h"
    build_record = SDK / "build-metadata.json"
    sdk_record = json.loads(build_record.read_text(encoding="utf-8"))
    inputs = [identity(path) for path in (sdk, generated, generated_header, build_record, IMAGE_WRITER,
                                          ROOT / "bench/cache_trace.c", Path(__file__))]
    # A trace must refer to exactly the C unit and header used by the baseline.
    sdk_generated = sdk_record["sdk_version"]["record"]["inputs"]["generated"]
    if (sdk_record["engine"]["sha256"] != inputs[0]["sha256"] or
            sdk_generated != {"c": inputs[1]["sha256"], "header": inputs[2]["sha256"]}):
        raise ValueError("generated inputs differ from recorded SDK build")
    sql, database, demands, workload = fixture(output)
    traced_c = output / "traced.c"
    traced_c.write_text(instrument(generated.read_text(encoding="utf-8")), encoding="utf-8")
    traced_o = output / "traced.o"
    trace_runner, baseline_runner = output / "trace", output / "baseline"
    cc = shlex.split(args.cc)
    compile_command = [*cc, "-std=c11", "-O0", "-fvisibility=hidden", "-DGOOSSQL_BUILDING_LIBRARY",
                       "-fno-fast-math", "-ffp-contract=off", "-Ibuild/public", "-pthread", "-c", traced_c, "-o", traced_o]
    link = [*cc, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-Iinclude", "-Itools/shell", "bench/cache_trace.c"]
    commands = [compile_command, [*link, traced_o, sdk, "-o", trace_runner, "-lm", "-pthread"],
                [*link, sdk, "-o", baseline_runner, "-lm", "-pthread"]]
    for command in commands:
        subprocess.run(command, cwd=ROOT, check=True)

    cache_source = ROOT / "src/page_cache.goose"
    charges = {name: int(value) for name, value in re.findall(r"^const (\w+)_CHARGE: u64 = (\d+);$",
                                                              cache_source.read_text(), re.MULTILINE)}
    configurations = []
    files = [sql, database, demands]
    for frames in FRAME_COUNTS:
        budget = cache_bytes(frames, charges)
        candidate_frames = next(count for count in range(frames, 0, -1) if candidate_layout(count, charges)[0] <= budget)
        candidate_bytes, extra = candidate_layout(candidate_frames, charges)
        trace, baseline = output / f"frames-{frames}.trace", output / f"frames-{frames}.control"
        for runner, log in ((trace_runner, trace), (baseline_runner, baseline)):
            command = [runner, database, str(frames), str(PIN_CAPACITY), str(ROWS), str(PAYLOAD)]
            commands.append(command)
            with demands.open("rb") as stdin, log.open("xb") as stdout:
                subprocess.run(command, stdin=stdin, stdout=stdout, check=True, cwd=ROOT)
        tally, unique, scan_unique, scan_hints = compare(trace, baseline, workload, budget, candidate_frames)
        if not scan_hints or scan_unique <= frames:
            raise ValueError(f"scan footprint {scan_unique}, with {scan_hints} low-priority pages, "
                             f"did not exercise CLOCK scan eviction at {frames} frames")
        files.extend((trace, baseline))
        configurations.append({"budget_bytes": budget, "clock_frames": frames, "s3fifo_frames": candidate_frames,
                               "s3fifo_charged_bytes": candidate_bytes, "s3fifo_extra_charges": extra,
                               "unique_measured_pages": unique, "unique_scan_pages": scan_unique,
                               "unique_scan_admission_pages": scan_hints,
                               "results": {kind: row.report() for kind, row in tally.items()}})

    save_json(output / "evidence.json", {"version": 1, "inputs": [*inputs, identity(cache_source)],
              "artifacts": [identity(path) for path in files], "commands": [[str(arg) for arg in argv] for argv in commands],
              "workload": {"seed": SEED, "rows": ROWS, "hot_keys": HOT_KEYS, "counts": Counter(k for k, _ in workload)},
              "common_charges": {"page_bytes": PAGE_BYTES, "pin_capacity": PIN_CAPACITY, **charges},
              "references": REFERENCES, "comparison": "native read-only CLOCK vs demand replay, not latency or durability",
              "configurations": configurations})
    print(output / "evidence.json")


if __name__ == "__main__":
    main()
