"""Measure an already playing OmniMusic queue on one explicit Android device.

For the acceptance fixture, start the three Studio tracks on repeat and lock
the device first. For screen-on measurements use --require-foreground instead.
This probe does not change playback, power or system volume. Use --csv and
--run to recheck a saved sample series, optionally with --max-pss-mb 120.
"""

import argparse
import csv
import json
import math
import re
import statistics
import subprocess
import sys
import time


PACKAGE = "io.github.daemonx666.omnimusic"


def parse_sample(raw):
    """Keep only numeric measurements and playback state, never track names."""
    sections = raw.split("\n--omni--\n")
    if len(sections) != 5:
        raise ValueError("Incomplete Android service output")
    uptime, power, pid, sessions, memory = sections
    marker = re.search(r"^\s*package=" + re.escape(PACKAGE) + r"\s*$", sessions, re.M)
    if not marker:
        raise ValueError("OmniMusic media session not found")
    session = re.split(r"^\s*package=", sessions[marker.end():], maxsplit=1, flags=re.M)[0]

    def field(pattern, text):
        match = re.search(pattern, text)
        if not match:
            raise ValueError("Missing Android measurement: " + pattern.split("(")[0])
        return match.group(1)

    process = int(pid.strip())
    memory_process = field(r"MEMINFO in pid (\d+) \[" + re.escape(PACKAGE) + r"\]", memory)
    if process != int(memory_process):
        raise ValueError("Process changed during Android measurement")
    pss = int(field(r"TOTAL PSS:\s*(\d+)", memory))
    rss = int(field(r"TOTAL RSS:\s*(\d+)", memory))
    if min(pss, rss) <= 0:
        raise ValueError("Invalid Android memory reading")

    return {
        "uptime": float(uptime.split()[0]),
        "display": field(r"mWakefulness=(\w+)", power),
        "keyguard": bool(re.search(r"\bshowing=true\b", power)),
        **({"foreground": "omni-foreground=yes" in power}
           if "omni-foreground=" in power else {}),
        "pid": process,
        "state": field(r"state=PlaybackState\s*\{state=(\w+)", session),
        "item": int(field(r"active item id=(-?\d+)", session)),
        "updated": int(field(r"updated=(\d+)", session)),
        "pss_kib": pss,
        "rss_kib": rss,
    }


def read_device(serial, foreground=False):
    # Single read-only request. No data from unrelated sessions goes to disk.
    commands = [
        "cat /proc/uptime",
        "dumpsys power | grep mWakefulness=; dumpsys window policy | grep 'showing='",
        "pidof " + PACKAGE, "dumpsys media_session",
        # Read system accounting directly. Asking the app to dump its own
        # heap can trigger GC on every sample and time out under load.
        "dumpsys -t 20 meminfo --local -s " + PACKAGE,
    ]
    if foreground:
        commands[1] += (
            "; if dumpsys window | grep -F 'mCurrentFocus=' | grep -Fq '" + PACKAGE + "/'; "
            "then echo omni-foreground=yes; else echo omni-foreground=no; fi"
        )
    result = subprocess.run(
        ["adb", "-s", serial, "shell", "; echo --omni--; ".join(commands)],
        text=True, capture_output=True, timeout=30, check=True,
    )
    return parse_sample(result.stdout.replace("\r\n", "\n"))


def summarize(samples):
    report = {
        "samples": len(samples),
        "device_seconds": round(samples[-1]["uptime"] - samples[0]["uptime"], 1),
        "host_seconds": round(samples[-1]["elapsed"], 1),
        "item_changes": sum(a["item"] != b["item"] for a, b in zip(samples, samples[1:])),
        "playback_anomalies": sum(bool(s["issues"]) for s in samples),
    }
    for metric in ("pss_kib", "rss_kib"):
        values = [s[metric] for s in samples]
        report[metric] = {
            "min": min(values), "median": statistics.median(values), "max": max(values)
        }
    return report


def check_state(sample, args):
    issues = list(sample.get("issues", []))
    allowed = ("Awake",) if args.require_foreground else ("Asleep", "Dozing")
    if sample["display"] not in allowed:
        issues.append("display")
    if args.require_lock and not sample["keyguard"]:
        issues.append("keyguard")
    if args.require_foreground and (sample["keyguard"] or not sample.get("foreground")):
        issues.append("foreground")
    if sample["state"] not in ("PLAYING", "3"):
        issues.append("state")
    return issues


def read_csv(stream, args):
    """Recheck the public evidence without an emulator or access to adb.

    The source logs already flag stale media timestamps. The privacy-reduced
    CSV stores that flag but intentionally excludes the raw clocks and PIDs.
    """
    def boolean(value):
        if value not in ("true", "false"):
            raise ValueError("Invalid boolean in sample")
        return value == "true"

    samples = []
    for row in csv.DictReader(stream, strict=True):
        if row["run"] != args.run:
            continue
        if None in row or any(value is None for value in row.values()):
            raise ValueError("Incomplete sample")
        sample = {
            "elapsed": float(row["elapsed_s"]),
            "uptime": float(row["guest_elapsed_s"]),
            "pss_kib": int(row["pss_kib"]),
            "rss_kib": int(row["rss_kib"]),
            "item": int(row["queue_index"]),
            "state": row["state"],
            "display": row["display"],
            "keyguard": boolean(row["keyguard"]),
            "foreground": boolean(row.get("foreground", "false")),
            "issues": list(filter(None, row["issues"].split("|"))),
        }
        for key in ("elapsed", "uptime"):
            value = sample[key]
            if not math.isfinite(value) or value < 0 or (samples and value <= samples[-1][key]):
                raise ValueError("Invalid or unordered clocks in recording")
        if not samples and sample["uptime"] != 0:
            raise ValueError("First device sample must start at zero")
        if min(sample["pss_kib"], sample["rss_kib"]) <= 0:
            raise ValueError("Invalid memory reading")
        sample["issues"] = check_state(sample, args)
        if not boolean(row["same_process"]):
            sample["issues"].append("restarted")
        samples.append(sample)
    if not samples:
        raise ValueError("Run not found in recording")
    return samples


def report_result(samples, args):
    report = summarize(samples)
    report["playback_passed"] = (
        samples[-1]["elapsed"] >= args.seconds
        and samples[-1]["uptime"] - samples[0]["uptime"] >= args.seconds
        and report["playback_anomalies"] == 0
        and report["item_changes"] >= args.min_changes
    )
    report["max_sample_gap_s"] = round(max(
        (b["elapsed"] - a["elapsed"] for a, b in zip(samples, samples[1:])),
        default=0,
    ), 2)
    passed = report["playback_passed"]
    if args.max_pss_mb is not None:
        # Android reports KiB, while the product target is in decimal MB.
        limit = args.max_pss_mb * 1_000_000
        above = sum(s["pss_kib"] * 1024 > limit for s in samples)
        report["pss_limit_mb"] = args.max_pss_mb
        report["pss_over_limit"] = above
        report["memory_passed"] = above == 0
        passed = passed and report["memory_passed"]
    print(json.dumps(report), flush=True)
    return int(not passed)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--serial", help="Exact device ID from adb devices")
    source.add_argument("--csv", help="Recheck one series from a saved measurement CSV")
    parser.add_argument("--run", help="Run label in --csv, such as delivery or delivery-home")
    parser.add_argument("--max-pss-mb", type=int, help="Fail if any PSS sample exceeds this decimal MB limit")
    parser.add_argument("--seconds", type=int, default=1800)
    parser.add_argument("--interval", type=int, default=12)
    parser.add_argument("--min-changes", type=int, default=40)
    screen = parser.add_mutually_exclusive_group()
    screen.add_argument("--require-lock", action="store_true",
                        help="Require a visible keyguard and the display off")
    screen.add_argument("--require-foreground", action="store_true",
                        help="Require the display on, unlocked and OmniMusic in focus")
    parser.add_argument("--max-unrefreshed", type=int, default=65)
    args = parser.parse_args()
    if min(args.seconds, args.interval, args.max_unrefreshed) < 1 or args.min_changes < 0:
        parser.error("Use positive durations and a non-negative change count")
    if args.max_pss_mb is not None and args.max_pss_mb <= 0:
        parser.error("Use a positive PSS limit")
    if bool(args.csv) != bool(args.run):
        parser.error("Specify --csv and --run together")
    if args.csv:
        with open(args.csv, encoding="utf-8", newline="") as stream:
            return report_result(read_csv(stream, args), args)
    samples = []
    started = time.monotonic()
    updated_at = 0
    while True:
        sample = read_device(args.serial, args.require_foreground)
        sample["elapsed"] = round(time.monotonic() - started, 2)
        if not samples or sample["updated"] != samples[-1]["updated"]:
            updated_at = sample["uptime"]
        issues = check_state(sample, args)
        if samples and sample["pid"] != samples[0]["pid"]:
            issues.append("restarted")
        if sample["uptime"] - updated_at > args.max_unrefreshed:
            issues.append("stale")
        sample["issues"] = issues
        samples.append(sample)
        print(json.dumps(sample), flush=True)
        if samples[-1]["uptime"] - samples[0]["uptime"] >= args.seconds and sample["elapsed"] >= args.seconds:
            break
        if len(samples) >= 3 and all(s["issues"] for s in samples[-3:]):
            break
        time.sleep(args.interval)
    return report_result(samples, args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, KeyError, csv.Error, OSError, subprocess.SubprocessError) as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(2)
