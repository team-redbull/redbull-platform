#!/usr/bin/env python3
"""Fail when two KV clusters would get overlapping KubeMacPool MAC ranges.

Each cluster's range is what THIS chart renders for it (values.yaml, networkAddons):
the script runs `helm template` once per cluster and reads rangeStart/rangeEnd from
the NetworkAddonsConfig, so it checks the chart's real output and never re-implements
the hash. Two names whose sha256 starts with the same six hex digits collide (about
0.03% for 100 clusters); set `networkAddons.macPrefix` on one of them to resolve it.

The clusters, from any mix of:
  NAME ...                 cluster names (day1 file names), rendered with no values file
  --day1 DIR               every KV cluster in a day1 checkout: each file of
                           sites/<site>/mces/<seed folder>/hostedClusters/, where the folder
                           is a seed's (ocp4-<lifecycle>-seed-<site>-<zone>-<id>)
  --values NAME=FILE       a values file for that cluster, as day2 layers it (repeatable,
                           applied in order). Implies NAME. Where a cluster's override
                           (macPrefix) lives.

Exit 0 when every range is distinct, 1 on an overlap, 2 when a render fails (the
render's own error is printed: a missing or malformed name, a bad macPrefix).
"""
from __future__ import annotations

import argparse
import concurrent.futures
import pathlib
import re
import subprocess
import sys

import yaml

CHART = pathlib.Path(__file__).resolve().parent
# The workflows' seed folder shape (the platform naming convention).
SEED_FOLDER = re.compile(r"^ocp4-[a-z0-9]+-seed-[a-z0-9-]+-az[0-9]+-[a-z]+$")


def day1_kv_clusters(root: pathlib.Path) -> list[str]:
    names = []
    for path in sorted(root.glob("sites/*/mces/*/hostedClusters/*.yaml")):
        if SEED_FOLDER.match(path.parent.parent.name):
            names.append(path.stem)
    return names


def render_range(name: str, values: list[str]) -> tuple[int, int]:
    cmd = ["helm", "template", "kubevirt-stack", str(CHART), "-n", "openshift-cnv",
           "--show-only", "templates/settings.yaml"]
    for f in values:
        cmd += ["-f", f]
    # Last, so a values file cannot rename the cluster it was given for. The console plugin is
    # off: it does not touch the MAC range, and its images follow the cluster's OpenShift minor,
    # which a render without the cluster (no --kube-version) cannot know.
    cmd += ["--set-string", f"global.cluster.name={name}", "--set", "consolePlugin.enabled=false"]
    out = subprocess.run(cmd, capture_output=True, text=True)
    if out.returncode != 0:
        raise RuntimeError(out.stderr.strip())
    for doc in yaml.safe_load_all(out.stdout):
        if doc and doc.get("kind") == "NetworkAddonsConfig":
            kmp = doc["spec"]["kubeMacPool"]
            return mac(kmp["rangeStart"]), mac(kmp["rangeEnd"])
    raise RuntimeError("no NetworkAddonsConfig rendered (components.networkAddons.enabled is false?)")


def mac(text: str) -> int:
    return int(text.replace(":", ""), 16)


def fmt(value: int) -> str:
    raw = f"{value:012x}"
    return ":".join(raw[i:i + 2] for i in range(0, 12, 2))


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("names", nargs="*")
    ap.add_argument("--day1", type=pathlib.Path)
    ap.add_argument("--values", action="append", default=[], metavar="NAME=FILE")
    args = ap.parse_args()

    values: dict[str, list[str]] = {}
    for item in args.values:
        name, sep, path = item.partition("=")
        if not sep or not name or not path:
            ap.error(f"--values {item!r}: expected NAME=FILE")
        values.setdefault(name, []).append(path)
    from_day1 = []
    if args.day1:
        if not (args.day1 / "sites").is_dir():
            ap.error(f"--day1 {args.day1}: no sites/ folder there")
        from_day1 = day1_kv_clusters(args.day1)
        if not from_day1:
            print(f"--day1 {args.day1}: no KV cluster (no file under a seed folder)", file=sys.stderr)
    names = list(dict.fromkeys(from_day1 + args.names + list(values)))
    if not names:
        ap.error("no clusters: give names, --day1 or --values")

    ranges: dict[str, tuple[int, int]] = {}
    failed = False
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        jobs = {n: pool.submit(render_range, n, values.get(n, [])) for n in names}
        for name, job in jobs.items():
            try:
                ranges[name] = job.result()
            except RuntimeError as err:
                print(f"RENDER FAILED  {name}: {err}", file=sys.stderr)
                failed = True
    if failed:
        return 2

    ordered = sorted(ranges.items(), key=lambda kv: kv[1])
    clashes = []
    for i, (a, (a_start, a_end)) in enumerate(ordered):
        for b, (b_start, b_end) in ordered[i + 1:]:
            if b_start > a_end:
                break
            clashes.append((a, b))
    for name, (start, end) in ordered:
        print(f"{fmt(start)} .. {fmt(end)}  {name}")
    for a, b in clashes:
        print(f"OVERLAP  {a} and {b}: set networkAddons.macPrefix on one of them "
              f"to a prefix no other cluster uses", file=sys.stderr)
    print(f"{len(ranges)} clusters, {len(clashes)} overlaps", file=sys.stderr)
    return 1 if clashes else 0


if __name__ == "__main__":
    sys.exit(main())
