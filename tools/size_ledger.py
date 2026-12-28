"""Record CI firmware sizes in the shared Markdown ledger."""

import argparse
import html
import json
import os
from pathlib import Path
import re
import sys


TARGET_RENAMES = {
    "waveshare-s3-coredump": "waveshare-s3-din",
    "stm32h7": "devebox-h7xx-m",
}
REPOSITORY = "https://github.com/open-watt/openwatt"
REVISION_LINK = re.compile(
    rf"\[[0-9a-f]{{8}}(?::\d+)?\]\({re.escape(REPOSITORY)}/"
    r"(?:commit/([0-9a-f]{40})|blob/([0-9a-f]{40})/docs/BINARY_SIZE\.md#L(\d+))\)"
)
HOST_TARGETS = {
    "windows-x64": "`OS=windows ARCH=x86_64 COMPILER=ldc`, loaded PE sections and static RAM.",
    "linux-x64": "`OS=linux ARCH=x86_64 COMPILER=ldc`, loaded ELF sections and static RAM.",
    "pi": "`OS=linux ARCH=arm64 COMPILER=ldc`, loaded ELF sections and static RAM.",
}
ESP_TARGETS = {
    "smart-v30": "`esp-idf-build BOARD=smartevse-v30`.",
    "waveshare-s3-din": "`esp-idf-build BOARD=waveshare-esp32-s3-rs485-can COREDUMP=1`.",
    "esp32-c5": "`esp-idf-build PLATFORM=esp32-c5`.",
    "esp32-c6": "`esp-idf-build PLATFORM=esp32-c6`.",
    "wt99p4c5-s1": "`esp-idf-build BOARD=wt99p4c5-s1`.",
}
RETIRED_TARGETS = {"esp32-h2-switch", "esp32-p4", "esp32-p4x"}
TARGETS = {
    "bl618": "`PLATFORM=bl618`, M0P base firmware image and static RAM.",
    "bl808": "`PLATFORM=bl808`, combined M0+D0 flash image and M0 static RAM.",
    "rtl8720": "`PLATFORM=rtl8720 FEATURES=switch-ip`, KM4 `km4_image2.bin` and static RAM.",
    "nicemcu-8720-v1": "`BOARD=nicemcu-8720-v1`, KM4 `km4_image2.bin` with Wi-Fi and Bluetooth LE.",
    "rp2040": "`BOARD=rp2-02`, raw `fw.bin`.",
    "bk7258": "`PLATFORM=bk7258`, packed `app.bin` and static RAM.",
    "bk7239n": "`PLATFORM=bk7239n`, packed `app.bin` and static RAM.",
    "nicemcu-wb5e": "`BOARD=nicemcu-wb5e`, packed `app.bin` and static RAM.",
    "nicemcu-bw05s": "`BOARD=nicemcu-bw05s`, packed `app.bin` and static RAM.",
    "rp2350": "`PLATFORM=rp2350`, raw `fw.bin`.",
    "hap-ax2": "`BOARD=hap-ax2`, stripped RouterBOOT `kernel` ELF.",
    "hap-ac2": "`BOARD=hap-ac2`, stripped RouterBOOT `kernel` ELF.",
    "rb760igs": "`BOARD=rb760igs`, stripped RouterBOOT `kernel` ELF.",
    "devebox-h7xx-m": "`BOARD=devebox-h7xx-m`, raw `fw.bin`.",
    "bk7231n": "`PLATFORM=bk7231n`, deflate-packed flash image.",
    "bk7238": "`BOARD=nicemcu-wb3s-v1` with Wi-Fi and Bluetooth LE, deflate-packed flash image.",
    "ebyte-nb183": "`BOARD=ebyte-nb183`, deflate-packed flash image.",
    **HOST_TARGETS,
    **ESP_TARGETS,
}
INTRO = [
    "# Binary size ledger",
    "",
    "`CONFIG=release`. Cells show flash/static RAM (remaining flash), in bytes.",
    "",
    *(f"- `{key}` uses {build}" for key, build in TARGETS.items()),
    "",
]
TARGET_SPEC = re.compile(
    r"^- `(?P<key>[\w-]+)` (?P<definition>.*?)"
    r"(?: Flash limit `(?P<limit>[\d,]+)` bytes\.)?"
    r"(?: Toolchain `(?P<tools>[^`]+)`\.)?$"
)


def table_row(cells):
    return "| " + " | ".join(cells) + " |"


def revision_cell(revision):
    sha, _, line = revision.partition(":")
    if line:
        return f"[{sha[:8]}:{line}]({REPOSITORY}/blob/{sha}/docs/BINARY_SIZE.md#L{line})"
    return f"[{sha[:8]}]({REPOSITORY}/commit/{sha})"


def load_ledger(path):
    if not path.exists():
        return INTRO, ["Master SHA", *TARGETS], {}
    intro = []
    table = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("|"):
            table.append([cell.strip() for cell in line.strip("|").split("|")])
        else:
            intro.append(line)
    source_columns = table[0]
    if source_columns[0] != "Master SHA" or any(not re.fullmatch(r"[\w-]+", key) for key in source_columns[1:]):
        raise ValueError("unexpected size ledger columns")
    columns = [
        TARGET_RENAMES.get(key, key)
        for key in source_columns
        if TARGET_RENAMES.get(key) not in source_columns
    ]
    rows = {}
    for row in table[2:]:
        revision = row[0]
        match = REVISION_LINK.fullmatch(revision)
        if match:
            revision = match[1] or f"{match[2]}:{match[3]}"
        if len(row) != len(source_columns) or revision in rows:
            raise ValueError(f"invalid size ledger row for {revision}")
        values = dict(zip(source_columns[1:], row[1:]))
        # An older publisher can recreate an old column after a rename.
        for old, new in TARGET_RENAMES.items():
            if old in values:
                old_value = values.pop(old)
                if values.get(new, "-") == "-":
                    values[new] = old_value
        rows[revision] = values
    return intro, columns, rows


def measurements():
    outputs = {}
    for variable in ("BAREMETAL_SIZES", "ESP_SIZES", "HOST_SIZES"):
        outputs.update(json.loads(os.environ.get(variable, "{}")) or {})
    result = {}
    for key, value in outputs.items():
        size, tools, limit = value.split("\t")
        if key not in TARGETS or not re.fullmatch(r"\d+/\d+", size):
            raise ValueError(f"invalid size measurement for {key}")
        if not re.fullmatch(r"[\w .+:/()_-]+", tools):
            raise ValueError(f"invalid toolchain for {key}")
        if not limit.isdigit():
            raise ValueError(f"invalid flash limit for {key}")
        result[key] = size, tools, int(limit)
    return result


def target_specs(intro):
    specs = {}
    for line in intro:
        match = TARGET_SPEC.fullmatch(line)
        if match:
            limit = int((match["limit"] or "0").replace(",", ""))
            specs[match["key"]] = match["definition"], limit, match["tools"] or ""
    for old, new in TARGET_RENAMES.items():
        if old in specs:
            specs.setdefault(new, specs.pop(old))
    return specs


def target_line(key, definition, limit, tools):
    text = f"- `{key}` {definition}"
    if limit:
        text += f" Flash limit `{limit:,}` bytes."
    if tools:
        text += f" Toolchain `{tools}`."
    return text


def flash_bytes(size):
    return int(size.split("/", 1)[0])


def size_cell(size, limit):
    size = size.split(" ", 1)[0]
    if size != "-" and limit:
        return f"{size} ({limit - flash_bytes(size):,})"
    return size


def update(path, metrics, sha, keep_target_specs=False, branch=""):
    intro, columns, rows = load_ledger(path)
    targets = [key for key in columns[1:] if key != "Branch" and key not in RETIRED_TARGETS]
    targets.extend(key for key in TARGETS if key not in targets)
    specs = target_specs(intro)
    for key, build in TARGETS.items():
        specs.setdefault(key, (f"uses {build}", 0, ""))
    row = rows.setdefault(sha, {})
    if branch:
        row["Branch"] = html.escape(branch).replace("|", "&#124;").replace("`", "&#96;")
    for key, (size, versions, limit) in metrics.items():
        row[key] = size
        if not keep_target_specs:
            definition, old_limit, _ = specs[key]
            specs[key] = definition, limit or old_limit, versions
    intro = [line for line in intro if not TARGET_SPEC.fullmatch(line)]
    while intro and not intro[-1]:
        intro.pop()
    limits = {key: spec[1] for key, spec in specs.items()}
    columns = ["Master SHA", "Branch", *targets]
    table = [
        table_row(columns),
        table_row(["---"] * len(columns)),
        *(
            table_row([
                revision_cell(commit),
                values.get("Branch", "-"),
                *(size_cell(values.get(key, "-"), limits.get(key, 0)) for key in targets),
            ])
            for commit, values in rows.items()
            if ":" not in commit or any(values.get(key, "-") != "-" for key in targets)
        ),
    ]
    legend = [target_line(key, *specs[key]) for key in targets if key in specs]
    path.write_text("\n".join([*intro, "", *legend, "", *table, ""]), encoding="utf-8", newline="\n")


def report(path, metrics, sha):
    intro, _, rows = load_ledger(path)
    specs = target_specs(intro)
    base = rows.get(sha, {})
    print(f"## Firmware sizes against `{sha}`")
    print()
    if not base:
        print("This master revision has no ledger row yet. Rerun after the master build publishes it.")
        print()
    print("| Target | Base flash/RAM | Built flash/RAM | Delta flash/RAM (bytes) |")
    print("| --- | ---: | ---: | ---: |")
    regressions = []
    for key in TARGETS:
        if key in HOST_TARGETS and key not in metrics:
            continue
        before = base.get(key, "-").split(" ", 1)[0]
        after, tools, limit = metrics.get(key, ("-", "", 0))
        _, base_limit, base_tools = specs.get(key, ("", 0, ""))
        limit = limit or base_limit
        delta = "-"
        if before != "-" and after != "-":
            delta = "/".join(
                f"{int(new) - int(old):+,}" if old.isdigit() else "-"
                for old, new in zip(before.split("/"), after.split("/"))
            )
            if base_tools and base_tools != tools:
                delta += " (toolchain changed)"
        print(table_row([key, size_cell(before, base_limit), size_cell(after, limit), delta]))
        if after != "-" and limit and flash_bytes(after) > limit:
            if before != "-" and base_limit and flash_bytes(before) <= base_limit:
                regressions.append(f"{key} exceeds its {limit:,}-byte flash limit. The base image fit.")
    for regression in regressions:
        print(f"\n{regression}")
        print(f"::error::{regression}", file=sys.stderr)
    return int(bool(regressions))


def measure(key, build_failed, build_log):
    stats = sys.stdin.read()
    if key in HOST_TARGETS or key in ESP_TARGETS:
        row = next((line.split("|") for line in stats.splitlines() if line.startswith("  ledger |")), ())
        if len(row) != 9:
            raise ValueError(f"missing release ledger row for {key}")
        flash, ram, limit = (field.strip() for field in row[4:7])
    else:
        flash_match = re.search(r"^  flash +([\d,]+)(?: +of +([\d,]+))?", stats, re.M)
        ram_match = re.search(r"^  ram +([\d,]+)$", stats, re.M)
        if not flash_match or not ram_match:
            raise ValueError(f"missing binary footprint for {key}")
        flash, limit = flash_match.groups()
        ram = ram_match[1]
    flash_bytes = int(flash.replace(",", ""))
    limit = int(limit.replace(",", "")) if limit and limit != "-" else 0
    if build_failed == "true":
        # The packer reports the exact overflow, then leaves fw.bin in its raw form.
        overflow = re.search(
            r"^ValueError: packed image exceeds limit by (\d+) bytes$",
            build_log.read_text(encoding="utf-8"),
            re.M,
        )
        if key != "bk7231n" or not overflow or not limit:
            raise ValueError(f"no packed image size for failed {key} build")
        flash_bytes = limit + int(overflow[1])
        print(f"::warning::{key} packed image exceeds flash by {overflow[1]} bytes")
    size = f"{flash_bytes}/{ram.replace(',', '')}"
    print(f"{key} flash/RAM: {size}")
    with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="utf-8") as output:
        output.write(f"{key}={size}\t{os.environ['TOOLCHAIN']}\t{limit}\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("report", "update"):
        subparser = commands.add_parser(command)
        subparser.add_argument("ledger", type=Path)
        subparser.add_argument("sha")
        if command == "update":
            subparser.add_argument("--keep-target-specs", action="store_true")
            subparser.add_argument("--branch", default="")
    subparser = commands.add_parser("measure")
    subparser.add_argument("target", choices=TARGETS)
    subparser.add_argument("build_failed", choices=("true", "false"))
    subparser.add_argument("build_log", type=Path)
    args = parser.parse_args()
    if args.command == "measure":
        measure(args.target, args.build_failed, args.build_log)
    else:
        if not re.fullmatch(r"[0-9a-f]{40}", args.sha):
            parser.error("expected a full Git commit SHA")
        metrics = measurements()
        if args.command == "update":
            return update(args.ledger, metrics, args.sha, args.keep_target_specs, args.branch)
        return report(args.ledger, metrics, args.sha)


if __name__ == "__main__":
    sys.exit(main())
