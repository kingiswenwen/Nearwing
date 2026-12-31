"""Summarize synthetic macOS bridge runs. No screenshots, payloads or device details."""
import csv
import math
from pathlib import Path
import re
import sys


def extract(pattern, text):
    matches = re.findall(pattern, text)
    if len(matches) != 1:
        raise ValueError(f"expected one match for {pattern} (found {len(matches)})")
    return matches[0]


def parse_profile(log, profile, frames):
    if profile not in ("clock", "pull", "scroll", "automatic", "h264") or not 301 <= frames <= 18_000:
        raise ValueError("use clock, pull, scroll, automatic or h264 with 301 to 18000 frames")
    # The single automatic case must actually negotiate HEVC in the Swift
    # viewer. Never let that case replace either of the two explicit codecs.
    if profile == "automatic":
        titles = {"automatic_mac_codec_negotiates_hevc_at_1080p60": "H.265"}
    elif profile == "h264":
        titles = {"manual_grant_native_host_to_native_viewer_h264": "H.264"}
    else:
        titles = {"manual_grant_native_host_to_native_viewer_h264": "H.264",
                  "unattended_native_host_to_native_viewer_hevc": "H.265"}
    extract(rf"test result: ok\. {len(titles)} passed; 0 failed;", log)
    parts = re.split(r"test host::tests::bridge::(\w+) \.\.\.", log)
    if len(parts) != 1 + 2 * len(titles) or set(parts[1::2]) != set(titles):
        raise ValueError("missing or mismatched video results")
    results = []
    for title, s in zip(parts[1::2], parts[2::2]):
        fps, p50, p95, maximum = map(float, extract(
            r"native received 1920×1080 target=60 measured=([\d.]+) fps interval p50=([\d.]+)ms p95=([\d.]+)ms max=([\d.]+)ms", s))
        intervals, p99, double, over50, over100 = extract(
            r"cadence received intervals=(\d+) p99=([\d.]+)ms double=(\d+) over50=(\d+) over100=(\d+)", s)
        if int(intervals) != frames - 1:
            raise ValueError("unexpected number of frame intervals")
        worst = float(extract(r"window received frames=300 lowest=([\d.]+) fps", s))
        submitted, skipped, recovered, decoded = map(int, extract(
            r"submission accepted=(\d+) skipped=(\d+) recovered=(\d+) decoded=(\d+)", s))
        host, viewer, rust, median, peak, count = extract(
            r"session footprint hostPeak=([\d.]+) viewerPeak=([\d.]+) rustPeak=([\d.]+) "
            r"combinedP50=([\d.]+) combinedPeak=([\d.]+) MiB samples=(\d+)", s)
        if int(count) < frames//8:
            raise ValueError("insufficient joint memory samples")
        ready, shown = [list(map(int,extract("timing "+key+r" ([0-9 ]+)",s).split())) for key in ("ready","shown")]
        if len(ready) != len(shown) or len(shown) != frames//13:
            raise ValueError("incomplete paired timing samples")
        # Both processes are on this Mac. The 32-bit microsecond clock wraps
        # much more slowly than the bridge's frame timeout.
        age = sorted(((b - a) % (2**32))/1000 for a, b in zip(ready, shown))
        if age[-1] > 12000:
            raise ValueError("invalid frame order or expired sample")
        row = dict(profile=profile, codec=titles[title],
                   frames=frames, received_fps=fps,worst_5s=worst, p50_ms=p50,p95_ms=p95,p99_ms=float(p99),
                   max_ms=maximum, double=int(double),over50=int(over50),over100=int(over100),
                   decoded=decoded,submitted=submitted,skipped=skipped,recovered=recovered,
                   ready_p50_ms=age[(len(age)-1)//2],ready_p95_ms=age[math.ceil(len(age)*.95)-1],
                   ready_max_ms=age[-1],host_peak_mib=float(host),viewer_peak_mib=float(viewer),
                   rust_peak_mib=float(rust),memory_median_mib=float(median),memory_peak_mib=float(peak))
        if profile == "h264" or "video wireBytes=" in s:
            total, largest = map(int, extract(r"video wireBytes=(\d+) maxWireBytes=(\d+)", s))
            if not 0 < largest <= 8 * 1024 * 1024 or not largest <= total <= frames * largest:
                raise ValueError("inconsistent video byte count")
            row.update(wire_bytes=total, max_wire_bytes=largest)
        if frames > 3600:
            levels = list(map(float, extract(r"session footprint fifths MiB ([0-9. ]+)", s).split()))
            if (len(levels) != 5 or int(count) != frames//6 + 1 or
                    not all(0 < n <= row["memory_peak_mib"] for n in levels)):
                raise ValueError("incomplete sustained memory measurements")
            row.update({f"memory_segment_{i}_mib": n for i, n in enumerate(levels, 1)})
        if profile in ("clock", "scroll", "automatic", "h264"):
            produced, selected, replaced, first, source_fps, delay = extract(
                r"independent produced=(\d+) selected=(\d+) superseded=(\d+) first=(\d+) sourceFPS=([\d.]+) ageP95=([\d.]+)ms",s)
            if int(produced)!=int(selected)+int(replaced) or int(selected)!=frames:
                raise ValueError("inconsistent source frame accounting")
            row.update(superseded=int(replaced),before_first=int(first)-1,source_fps=float(source_fps),buffer_p95_ms=float(delay))
        results.append(row)
    return results


def faults(row):
    issues=[]
    if row["decoded"]!=row["frames"] or row["submitted"]!=row["frames"] or row["skipped"] or row["recovered"]:
        issues.append("incomplete presentation")
    if not 59.5<=row["received_fps"]<=61 or row["worst_5s"]<58:
        issues.append("frame rate")
    if row["p99_ms"] >= 1000/30 or row["over50"] or row["over100"] or row["max_ms"]>=50:
        issues.append("long intervals")
    if row.get("superseded",0) > row["frames"]*.005:
        issues.append("capture backlog")
    if row["ready_p95_ms"]>=1000/30:
        issues.append("video queue delay")
    return issues


def main():
    folder = Path(sys.argv[1])
    n=int(sys.argv[2])
    rows=[]
    if sys.argv[3:] == ["--automatic"]:
        modes, name = ("automatic",), "automatic.csv"
    elif sys.argv[3:] == ["--h264"]:
        modes, name = ("h264",), "h264.csv"
    elif sys.argv[3:] == ["--scroll"]:
        modes, name = ("scroll",), "scroll.csv"
    elif len(sys.argv) == 3:
        modes, name = ("clock", "pull"), "results.csv"
    else:
        raise SystemExit("Choose --scroll, --h264 or --automatic.")
    for mode in modes:
        rows += parse_profile((folder/(mode+".log")).read_text(),mode,n)
    with (folder/name).open("w",newline="") as file:
        writer=csv.DictWriter(file,fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    for row in rows:
        print(row["profile"],row["codec"],row["received_fps"],"FPS, P99",row["p99_ms"],
              "ms, peak",row["memory_peak_mib"],"MiB",", ".join(faults(row)) or "OK")
    if any(faults(r) for r in rows):
        raise SystemExit("The measured 1080p60 budget was missed. Inspect the per-stage traces.")


if __name__=="__main__":
    main()
