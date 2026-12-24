#!/usr/bin/env python3
"""Writes doc/benchmarks.md, and the README's comparison table, from bench/results/*.json.

Usage: bench/report.py [--check]     --check writes nothing and fails if a file is out of date

The numbers come from the newest session that measured reboots, and the "cold" ones from the newest session without
reboots before it. The detail tables are those of `tests/ec2-bench.sh --report`. See bench/README.md. Needs jq.
"""
import json
import re
import subprocess
import sys
from math import floor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESULTS = ROOT / "bench/results"
DOC = ROOT / "doc/benchmarks.md"
README = ROOT / "README.md"
ARCHES = ["x86_64", "arm64"]
OFFICIAL = {"24.04": ["canonical-minimal-24.04", "canonical-server-24.04"],
            "26.04": ["canonical-minimal-26.04", "canonical-server-26.04"],
            "12": ["debian-official-12"],
            "13": ["debian-official-13"]}


def tenths(x):
    """Rounded like the tables of ec2-bench.sh, so that differences match the numbers the reader sees."""
    return floor(x * 10 + 0.5)


def sec(t):
    return f"{t / 10:.1f}"


def version(label):
    return next(v for v in OFFICIAL if re.search(rf"-{re.escape(v)}(-|$)", label))


def pretty(label):
    label = re.sub(r"-(\d+)gib$", r" on a \1 GiB volume", label)
    for old, new in [("sal-ami-debian-", "sal-ami Debian "), ("sal-ami-nano-", "sal-ami nano "),
                     ("sal-ami-", "sal-ami Ubuntu "), ("debian-official-", "Debian official "),
                     ("canonical-", "Canonical ")]:
        if label.startswith(old):
            return new + re.sub(r"-(?=\d)", " ", label[len(old):])
    return label


def compare(session, ours, official, stat):
    """(tenths of a second that ours is faster, whether that is clear)"""
    a, b = stat(ours), stat(official)
    diff = tenths(b["median"]) - tenths(a["median"])
    apart = a["max"] < b["min"] or b["max"] < a["min"]
    return diff, apart and abs(diff) > session["banner_wait_s"] * 10


def pairs(session, arch):
    images = {s["label"]: s for s in session["summary"] if s["arch"] == arch}
    for label, s in images.items():
        if label.startswith("sal-ami-"):
            for o in OFFICIAL[version(label)]:
                if o in images:
                    yield s, images[o]


def table(head, rows):
    return "\n".join("| " + " | ".join(r) + " |" for r in [head, ["---"] * len(head), *rows]) + "\n"


def comparison(session, arch):
    stats = {"Launch to SSH": lambda s: s["ssh_ready_s"], "Launch to boot finished": lambda s: s["boot_finished_s"]}
    if session["reboot"]:
        stats["Reboot to SSH"] = lambda s: s["reboot"]["ssh_ready_s"]
    rows = []
    for ours, official in pairs(session, arch):
        row = [ours["label"], official["label"]]
        for stat in stats.values():
            diff, clear = compare(session, ours, official, stat)
            text = f"{sec(abs(diff))} s {'faster' if diff > 0 else 'slower'}, unclear" if diff else "equal"
            row.append(f"**{text.removesuffix(', unclear')}**" if clear else text)
        rows.append(row)
    return table(["sal-ami image", "Official image", *stats], rows)


def report(path):
    """The tables of ec2-bench.sh as {arch: {first words of the caption: table}}."""
    out = subprocess.run([ROOT / "tests/ec2-bench.sh", "--report", path], check=True, capture_output=True, text=True).stdout
    result = {}
    for part in re.split(r"^### ", out, flags=re.M)[1:]:
        blocks = part.strip().split("\n\n")
        # heading, then caption and table in turns; the failures at the end come from the JSON instead
        result[part.split(",")[0]] = {c: t for c, t in zip(blocks[1:], blocks[2:]) if t.startswith("|")}
    return result


def caption(tables, start):
    return next((c, t) for c, t in tables.items() if c.startswith(start))


def failures(session):
    if not session["failures"]:
        return "Every launch got an SSH login and finished booting.\n"
    order = {(r["label"], r["run"]): [] for r in session["raw"]}
    for r in session["raw"]:
        if r["error"] or r["memory_error"] or (r["reboot"] or {}).get("error"):
            order[r["label"], r["run"]].append(next(i["arch"] for i in session["images"] if i["index"] == r["image_index"]))
    return "".join(f"- `{f['label']}` ({', '.join(order.get((f['label'], f['run'])) or ['?'])}) launch {f['run']}, "
                   f"{f['what']}: {f['error']}\n" for f in session["failures"])


def date(session):
    d = session["run_id"]
    return f"{d[:4]}-{d[4:6]}-{d[6:8]}"


def link(session):
    return f"[{session['run_id']}](../bench/results/{session['run_id']}.json)"


def notes(session):
    f = RESULTS / f"{session['run_id']}.notes.md"
    return f.read_text() if f.exists() else ""


def benchmarks(sessions, main, cold):
    m = report(RESULTS / f"{main['run_id']}.json")
    steal = max(g["cpu_steal_s"] for r in main["raw"] for g in (r["guest"], (r["reboot"] or {}).get("guest")) if g)
    types = {s["arch"]: s["instance_type"] for s in main["summary"]}
    out = [f"""<!-- Generated by bench/report.py from bench/results/. Don't edit: change that script or the data. -->
# Benchmarks: sal-ami against the official Ubuntu and Debian AMIs

Measured on {date(main)} in {main['region']} with [tests/ec2-bench.sh](../tests/ec2-bench.sh): {main['runs_per_image']} launches of every image,
`{main['cpu_credits']}` CPU credits, session {link(main)}. "Launch to" times count from the `run-instances` call, so
they include the time EC2 needs to start the instance. `sal-ami-nano` is [ubuntu-nano](nano.md).

## Results
"""]
    for a in ARCHES:
        c, t = caption(m[a], "Medians")
        out.append(f"{a}, {types[a]}. {c}\n\n{t}\n")
    out.append(f"""## Against the official images

Difference between the medians. **Bold** is a clear difference: the slowest launch of one image was faster than the
fastest of the other, and the medians are more than {main['banner_wait_s']} s apart, which is how late an SSH attempt can be. The rest is
**unclear**: with {main['runs_per_image']} launches it may be chance, in either direction.
""")
    for a in ARCHES:
        out.append(f"{a}:\n\n{comparison(main, a)}")
    out.append(f"## Launches that failed\n\n{failures(main)}")
    if notes(main):
        out.append(f"## Notes on this session\n\n{notes(main)}")
    if cold:
        c = report(RESULTS / f"{cold['run_id']}.json")
        out.append(f"""## First launches of an AMI

A new volume loads its blocks from the snapshot on first use, and that gets faster after an AMI's first launches. The
session above ran right after another one, {link(cold)}, which launched every image
{cold['runs_per_image']} times. Its numbers are closer to what you get when you launch an AMI for the first time in a while.
How often others launched the official AMIs before is unknown, and so is how long a snapshot stays fast.
""")
        for a in ARCHES:
            every = caption(c[a], "Every run")
            out.append(f"{a}:\n\n{comparison(cold, a)}\n{every[0]}\n\n{every[1]}\n")
        out.append(f"Launches that failed:\n\n{failures(cold)}" if cold["failures"] else failures(cold))
        if notes(cold):
            out.append(notes(cold))
    out.append(f"""## Method

- Every run is the first boot of a new On-Demand instance, all in the same subnet. Images take turns, {main['parallel']} runs at a
  time. The gp3 root volume has the AMI's own size, unless the image's name says otherwise.
- SSH is tried with one attempt at a time, the same for every image. An attempt that gets no SSH banner within
  {main['banner_wait_s']} s is dropped and the next one starts, so a time to SSH can be that much too late. That mostly affects images
  whose port 22 is open before sshd answers (compare "SSH listening" with "SSH ready").
- Each attempt includes 0.5 to 1 s for the AWS CLI and the EC2 Instance Connect Endpoint tunnel.
- The login key comes from user-data: cloud-config, or on nano a shell script. nano starts sshd before it runs
  that script, so with an EC2 key pair, which it installs earlier, a login can work sooner than measured here.
- "Boot finished" means systemd has no startup jobs left. It can be before "SSH ready", which includes the login.
- CPU time is summed over all vCPUs, until the boot has finished.
- Memory is read {main['memory_after_s']} s after the boot has finished. Used is `MemTotal - MemAvailable`.
- Then the guest reboots, and the times count from its `systemctl reboot`.
- A launch without a login is in no median. The header of [the script](../tests/ec2-bench.sh) defines every number.

### CPU credits

With `{main['cpu_credits']}` credits no boot had more than {sec(tenths(steal))} s of CPU steal. AWS gives T3 and T4g instances `unlimited` credits by
default. With `standard` credits they
[start without any](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/burstable-performance-instances-standard-mode-concepts.html):
some boots are then throttled and take much longer, which says nothing about the image. That is why the EC2
smoke test avoids burstable types.

### What the numbers don't show

- Anything after boot: performance, `apt`, or what the packages sal-ami leaves out are worth to you.
- Memory use under load.
- Other regions, zones, instance types and times of day.

## Detail

Labels are those in the JSON. Snaps are not in the package counts. "Full snapshot" is what EC2 reports for official
AMIs; EBS doesn't let others list the blocks of a public snapshot, so that is not verified.
""")
    for a in ARCHES:
        out.append(f"### {a}, {types[a]}\n")
        for c, t in m[a].items():
            if not c.startswith("Medians"):
                out.append(f"{c}\n\n{t}\n")
    out.append("### Images\n\n" + "".join(f"- {i['arch']} {i['label']}: `{i['name']}`\n" for a in ARCHES
                                           for i in main["images"] if i["arch"] == a))
    out.append("## All sessions\n\n" + table(
        ["Session", "Images", "Launches per image", "Reboot and memory"],
        [[link(s), str(len(s["images"])), str(s["runs_per_image"]), "yes" if s["reboot"] else "no"] for s in sessions]))
    out.append("How to add one: [bench/README.md](../bench/README.md).\n")
    return "\n".join(out)


def clear_leads(session):
    """How many comparisons with an official image sal-ami clearly wins on time to SSH, as "n of m"."""
    results = [compare(session, o, f, lambda s: s["ssh_ready_s"]) for a in ARCHES for o, f in pairs(session, a)
               if not o["label"].endswith("gib")]
    return f"{sum(clear and diff > 0 for diff, clear in results)} of {len(results)}"


def readme_block(main, cold):
    images = {(s["arch"], s["label"]): s for s in main["summary"]}
    rows, unclear = [], []
    for (arch, label), s in images.items():
        if arch != ARCHES[0] or re.search(r"gib$", label):
            continue
        cells = [f"{s['min_volume_gib']} GiB", f"{floor(s['disk_used_bytes']['median'] / 2**20 + 0.5)} MiB",
                 str(s["packages"]["median"])]
        for a in ARCHES:
            i = images[a, label]
            cells.append(sec(tenths(i["ssh_ready_s"]["median"])) + " s"
                         + (f" ({i['runs'] - i['no_ssh']} of {i['runs']})" if i["no_ssh"] else ""))
        cells = [pretty(label), *cells]
        rows.append([f"**{c}**" for c in cells] if label.startswith("sal-ami-") else cells)
    for arch in ARCHES:
        for ours, official in pairs(main, arch):
            diff, clear = compare(main, ours, official, lambda s: s["ssh_ready_s"])
            if (diff <= 0 or not clear) and not ours["label"].endswith("gib"):
                unclear.append(f"{arch}, {pretty(ours['label'])}: {sec(abs(diff))} s {'faster' if diff > 0 else 'slower'} "
                               f"than {pretty(official['label'])}" + ("" if clear else ", within the noise"))
    text = table(["Image", "Minimum volume", "Disk used", "Packages", "Launch to SSH, x86_64", "Launch to SSH, arm64"], rows)
    text += (f"\nMedians of {main['runs_per_image']} launches on {date(main)}, t3.micro and t4g.micro. Disk used and packages are for x86_64.\n"
             "[All results, method and limits](doc/benchmarks.md).\n")
    if any(s["no_ssh"] for s in images.values()):
        text += "Where a number of launches is given, the others got no SSH login.\n"
    if unclear:
        text += "\n**Where sal-ami has no clear lead** on time to SSH:\n" + "".join(f"- {u}\n" for u in unclear)
    text += f"\nSo sal-ami is clearly faster in {clear_leads(main)} comparisons with an official image"
    text += (f", and in {clear_leads(cold)} during the [first launches\nof an AMI](doc/benchmarks.md#first-launches-of-an-ami), "
             "which are usually slower.\n" if cold else ".\n")
    return text


def main():
    sessions = [json.loads(f.read_text()) for f in sorted(RESULTS.glob("*.json"))]
    newest = [s for s in sessions if s["reboot"]][-1]
    cold = [s for s in sessions if not s["reboot"] and s["run_id"] < newest["run_id"]]
    begin, end = "<!-- bench/report.py writes this part -->\n", "<!-- end of that part -->\n"
    readme = README.read_text()
    before, rest = readme.split(begin)
    after = rest.split(end)[1]
    cold = cold[-1] if cold else None
    files = {DOC: benchmarks(sessions, newest, cold), README: before + begin + readme_block(newest, cold) + end + after}
    if sys.argv[1:] == ["--check"]:
        stale = [str(f.relative_to(ROOT)) for f, text in files.items() if f.read_text() != text]
        if stale:
            sys.exit(f"out of date, run bench/report.py: {', '.join(stale)}")
    elif sys.argv[1:]:
        sys.exit(__doc__)
    else:
        for f, text in files.items():
            f.write_text(text)


if __name__ == "__main__":
    main()
