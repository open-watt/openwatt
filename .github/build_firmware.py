"""Build a CI matrix group with independent make invocations and release measurements."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys


def unpadded_rtl8720(image):
    end = 0
    for _ in range(3):  # flash, RAM and an empty segment, each after a 32-byte header with its length
        end += 32 + int.from_bytes(image[end + 8:end + 12], "little")
    if end > len(image) or image[end:].strip(b"\xff"):
        raise ValueError("unexpected RTL8720 image layout")
    return image[:end]


def symbols(elf):
    table = {}
    for line in subprocess.check_output([os.environ["GCC"][:-3] + "nm", "-S", elf], text=True).splitlines():
        part = line.split(maxsplit=3)
        if len(part) == 4:
            table[part[3]] = (int(part[1], 16), part[2])
    return table


def compare(target, args, env, out, directory):
    plain = directory / "plain"
    shutil.copytree(".", plain, symlinks=True, ignore=lambda path, names: {"bin", "obj"} if path == "." else ())
    bridge = plain / "src/router/iface/bridge.d"
    text = bridge.read_text()
    bridge.write_text(text.replace("            size_probe();", "            {}"))
    assert bridge.read_text() != text
    with (directory / "build.log").open("ab") as output:
        subprocess.run(args, env=env, cwd=plain, stdout=output, stderr=subprocess.STDOUT, check=True)
    lines = []
    for image in [out] + [path for path in Path("bin").glob(target["platform"] + "_d0_release") if path != out]:
        elf = image / "openwatt"
        after, before = symbols(elf), symbols(plain / elf)
        rows, outlined = [], 0
        for name in after.keys() | before.keys():
            new, old = after.get(name, (0, "-")), before.get(name, (0, "-"))
            if name.startswith("OUTLINED_"):
                outlined += new[0] - old[0]
            elif new[0] != old[0]:
                rows.append((new[0] - old[0], new[1] if new[0] else old[1], name))
        lines.append(f"SYM {image.name} {outlined:+} t (outlined)")
        lines += [f"SYM {image.name} {size:+} {kind} {name}" for size, kind, name in sorted(rows, reverse=True)]
        lines += [line for line in subprocess.check_output([os.environ["GCC"][:-3] + "size", "-A", elf, plain / elf],
                                                           text=True).splitlines() if not line.startswith(".debug")]
    (directory / "symbols").write_text("\n".join(lines))


def build(target, jobs, directory):
    platform = target["platform"]
    board = target.get("board")
    key = target.get("key", board or platform)
    name = platform + ("_" + board if board else "")
    suffix = "_coredump" if target.get("coredump") else ""
    out = Path("bin") / (name + "_release" + suffix)
    image = out / target.get("image", "fw.bin")
    log = directory / "build.log"
    env = dict(os.environ, TMPDIR=str(directory), GITHUB_OUTPUT=str(directory / "sizes"))
    args = ["make", f"-j{jobs}", "CONFIG=release", "BOARD=" + board if board else "PLATFORM=" + platform]
    if platform == "rtl8720":
        args.extend(["FEATURES=switch-ip", "BOARD_KM4_BYTES=1912832"])
    if platform in ("bk7258", "bk7239n"):
        args.append("BOARD_APP_BYTES=1880064")
    if platform == "bk7231n":
        args.extend(["BK_TUYA_UF_LIB=.beken-sdk/libtuya_iot.a", "WITH=ble"])
    if platform == "bk7238":
        args.extend(["WITH=dhcp_server",
                     "MODULES=serial shell gpio ble ip_stack inet udp wifi_sta wifi_ap dhcp_client"])
    if platform in ("bk7231n", "bk7238"):
        env["BK_PACK_PYTHON"] = ".beken-sdk/pack-venv/bin/python"

    esp = platform.startswith("esp32")
    if esp:
        args.extend(["esp-idf-build", "COREDUMP=" + ("1" if suffix else "0")])
        if env.get("ESP_IDF_LLC"):
            args.append("ESPRESSIF_LLC=" + env["ESP_IDF_LLC"])
    else:
        args = ["timeout", "180", *args, "build", "BINSTATS=true"]

    with log.open("wb") as output:
        if platform == "rtl8720":
            subprocess.run(["sh", "third_party/urt/tools/fetch_ameba_sdk.sh", "third_party/urt/.ameba-sdk"],
                           stdout=output, stderr=subprocess.STDOUT, check=True)
        elif platform in ("bk7258", "bk7239n"):
            subprocess.run(["sh", "third_party/urt/tools/fetch_beken_idk.sh", "third_party/urt/.bk-idk/" + platform, platform],
                           stdout=output, stderr=subprocess.STDOUT, check=True)
        status = subprocess.call(args, env=env, stdout=output, stderr=subprocess.STDOUT)
    # Only the BK7231N packer can report a measurable overflow. The ledger
    # rejects any other failure, including a different make error with status 2.
    if status and (platform != "bk7231n" or status != 2):
        raise RuntimeError(f"make exited with {status}")

    if esp:
        args[args.index("esp-idf-build")] = "esp-check-isr"
        with log.open("ab") as output:
            subprocess.run(args, env=env, stdout=output, stderr=subprocess.STDOUT, check=True)
        stats = log.read_bytes()
        files = ["openwatt.bin", "bootloader.bin", "partition-table.bin"]
        if (out / "ota_data_initial.bin").exists():
            files.append("ota_data_initial.bin")
        name = (board or platform + "_devkit") + suffix
    else:
        if platform == "rtl8720":
            subprocess.run(["python3", "third_party/urt/tools/tests/rtl8720_wlan_symbols.py", out / "openwatt"], check=True)
        if platform == "rp2040":
            subprocess.run(["python3", "third_party/urt/platforms/rp2/boot2_crc.py", "--check", image], check=True)
        if platform == "ch32v307" and image.stat().st_size > 487424:
            raise ValueError("NB183 firmware overlaps the loader")
        ldc = Path(shutil.which("ldc2")).parent
        measure = ["rdmd", f"--compiler={ldc}/ldmd2", "-defaultlib=phobos2-ldc,druntime-ldc",
                   f"-L-L{ldc}/../lib", "tools/binstats.d", out / "openwatt"]
        if not status:
            if platform == "rtl8720":
                # The packer pads to whole flash sectors, which would hide small changes.
                image = directory / image.name
                image.write_bytes(unpadded_rtl8720((out / image.name).read_bytes()))
            measure.extend(["--image", image])
        stats = subprocess.check_output(measure, env=env)
        compare(target, args, env, out, directory)
        files = [target.get("upload", image.name)]
        if (out / "fw.uf2").exists():
            files.append("fw.uf2")

    subprocess.run(["python3", "tools/size_ledger.py", "measure", key, "true" if status else "false", log],
                   input=stats, env=env, check=True)
    if status:
        return None
    paths = [out / filename for filename in files]
    ota = out / target["ota"] if "ota" in target else None
    for path in paths + ([ota] if ota else []):
        if not path.stat().st_size:
            raise ValueError(f"empty image {path}")
    return {"name": "firmware_" + target.get("artifact", name),
            "path": "\n".join(map(str, paths)), "ota": str(ota or "")}


def main():
    targets = [t for t in json.loads(os.environ["TARGETS"]) if t["platform"] in ("bl808", "rp2350")]
    if not targets:
        return 0
    # Most of an ESP build is one single-threaded D compile that needs over 4 GB, so a 16 GB runner fits three.
    workers = min(len(targets), 3 if "IDF_REF" in os.environ else 2)
    jobs = max(1, len(os.sched_getaffinity(0)) // workers)
    version = subprocess.check_output(["ldc2", "--version"], text=True).splitlines()[0]
    ldc = re.search(r"\(([^)]+)\):", version).group(1)
    if "IDF_REF" in os.environ:
        os.environ["TOOLCHAIN"] = f"LDC {ldc} / ESP-IDF {os.environ['IDF_REF'].lstrip('v')}"
    else:
        gcc = subprocess.check_output([os.environ["GCC"], "-dumpfullversion"], text=True).strip()
        os.environ["TOOLCHAIN"] = f"{ldc}/{gcc}"

    failed = False
    with ThreadPoolExecutor(max_workers=workers) as pool:
        builds = []
        for target in targets:
            key = target.get("key", target.get("board", target["platform"]))
            directory = Path(os.environ["RUNNER_TEMP"]) / key
            directory.mkdir()
            builds.append((key, directory, pool.submit(build, target, jobs, directory)))

        for i, (key, directory, future) in enumerate(builds):
            try:
                artifact = future.result()
                with open(os.environ["GITHUB_OUTPUT"], "a") as output:
                    output.write((directory / "sizes").read_text())
                    if artifact:
                        print(f"artifact{i}={json.dumps(artifact)}", file=output)
            except Exception as error:
                failed = True
                print(f"::error::{key} failed: {error}")
            print(f"::group::{key}")
            if (directory / "build.log").exists():
                print((directory / "build.log").read_text(errors="replace"))
            print("::endgroup::")
            if (directory / "symbols").exists():
                print((directory / "symbols").read_text())
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
