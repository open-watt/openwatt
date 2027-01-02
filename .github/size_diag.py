"""Build the SmartEVSE image at each commit and record symbol sizes and the RDP code."""

import os
from pathlib import Path
import re
import subprocess
import sys

out = Path("size-diag")
out.mkdir(exist_ok=True)
make = ["make", f"-j{os.cpu_count()}", "CONFIG=release", "BOARD=smartevse-v30", "esp-idf-build", "COREDUMP=0",
        "ESPRESSIF_LLC=" + os.environ["ESP_IDF_LLC"]]
tools = next(Path.home().glob(".espressif/**/bin/xtensa-esp-elf-nm")).parent


def run(tool, *args):
    return subprocess.check_output([str(tools / ("xtensa-esp-elf-" + tool)), *args], text=True, errors="replace")


for index, commit in enumerate(os.environ["COMMITS"].split()):
    subprocess.run(["git", "checkout", commit, "--", "src"], check=True)
    with (out / f"{index}-build.log").open("wb") as log:
        status = subprocess.call(make, stdout=log, stderr=subprocess.STDOUT)
    if status:
        print((out / f"{index}-build.log").read_text(errors="replace")[-4000:])
        sys.exit(status)
    elf = max(Path(".").glob("**/openwatt.elf"), key=lambda p: p.stat().st_mtime)
    image = next(elf.parent.parent.glob("**/openwatt.bin"), None)
    print(index, commit, elf, image and image.stat().st_size, flush=True)
    (out / f"{index}-sections.txt").write_text(run("objdump", "-h", str(elf)))
    (out / f"{index}-nm.txt").write_text(run("nm", "-S", "--size-sort", str(elf)))
    text, keep = [], False
    for line in run("objdump", "-dl", "--inlines", str(elf)).splitlines():
        if re.match(r"[0-9a-f]+ <", line):
            keep = "3rdp" in line
        if keep:
            text.append(line)
    (out / f"{index}-rdp.S").write_text("\n".join(text))
