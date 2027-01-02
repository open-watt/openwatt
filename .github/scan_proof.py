"""Build each board with and without wifi_scan and record the linked symbols."""
import json, os, subprocess, sys
from pathlib import Path

CASES = {
    "hap-ac2": {"with": [], "without": ["WITHOUT=wifi_scan"], "with_no_sta": ["WITHOUT=wifi_sta"], "without_no_sta": ["WITHOUT=wifi_scan wifi_sta"]},
    "bl808": {"with": [], "without": ["WITHOUT=wifi_scan"]},
    "bk7258": {"with": [], "without": ["WITHOUT=wifi_scan"]},
    "bk7239n": {"with": [], "without": ["WITHOUT=wifi_scan"]},
    "bk7231n": {"default": [], "with": ["WITH=ble shell wifi_scan"], "without": ["WITH=ble shell"]},
    "bk7238": {"with": ["WITH=dhcp_server wifi_scan"], "without": ["WITH=dhcp_server"]},
}
gcc = os.environ["GCC"]
tool = lambda name: gcc[:-3] + name
proof = Path("proof"); proof.mkdir()
bad = False
for t in json.loads(os.environ["TARGETS"]):
    platform, board = t["platform"], t.get("board")
    key = t.get("key", board or platform)
    if platform in ("bk7258", "bk7239n"):
        subprocess.run(["sh", "third_party/urt/tools/fetch_beken_idk.sh", "third_party/urt/.bk-idk/" + platform, platform], check=True)
    for case, extra in CASES[key].items():
        args = ["make", f"-j{os.cpu_count()}", "CONFIG=release", "BOARD=" + board if board else "PLATFORM=" + platform]
        if platform in ("bk7258", "bk7239n"):
            args.append("BOARD_APP_BYTES=1880064")
        if platform == "bk7231n":
            args += ["BK_TUYA_UF_LIB=.beken-sdk/libtuya_iot.a"] + (["WITH=ble"] if not extra else [])
        if platform == "bk7238":
            args.append("MODULES=serial shell gpio ble ip_stack inet udp wifi_sta wifi_ap dhcp_client")
        env = dict(os.environ)
        if platform in ("bk7231n", "bk7238"):
            env["BK_PACK_PYTHON"] = ".beken-sdk/pack-venv/bin/python"
        out = Path("bin") / (platform + ("_" + board if board else "") + "_release")
        elf = out / "openwatt"
        elf.unlink(missing_ok=True)
        name = f"{key}-{case}"
        print("::group::" + name, flush=True)
        with open(proof / (name + ".log"), "wb") as log:
            status = subprocess.call(["timeout", "240", *args, *extra, "build"], env=env, stdout=log, stderr=subprocess.STDOUT)
        print("make exited with", status)
        if not elf.exists():
            print((proof / (name + ".log")).read_text(errors="replace")[-6000:])
            bad = True
        else:
            (proof / (name + ".sym")).write_bytes(subprocess.check_output([tool("nm"), "-S", "--size-sort", elf]))
            (proof / (name + ".size")).write_bytes(subprocess.check_output([tool("size"), "-A", elf]))
            print(subprocess.check_output([tool("size"), elf], text=True))
        print("::endgroup::", flush=True)
sys.exit(bad)
