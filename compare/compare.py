"""Run one harness in the old and new wall charger code and compare every frame and charger field."""
import collections, hashlib, pathlib, re, subprocess, sys

DIFFERENT = ["lost-vin-1", "lost-vin-2", "quick-replug", "blank-serial"]
NAMES = {"fce1": "link-ready-1", "fbe2": "link-ready-2", "fbe0": "heartbeat", "fbeb": "charge-info",
         "fbed": "serial", "fbee": "vin-1", "fbef": "vin-2", "fbf1": "vin-3"}
HERE = pathlib.Path(__file__).parent
TICK = "        g_app.schedule(scheduled + tick_interval, &tick);"


def build(side):
    master = pathlib.Path(side, "src/protocol/tesla/master.d")
    text = master.read_text().replace("\r\n", "\n")
    assert text.count(TICK) == 1
    # there is no application in a unit test, so the harness calls tick itself
    text = text.replace(TICK, "        if (g_app)\n    " + TICK)
    master.write_text(text + (HERE / "harness.d").read_text())
    make = ["make", "ARCH=x86_64", "CONFIG=unittest", "OS=linux", "COMPILER=dmd"]
    with open(f"{side}-build.log", "w") as log:
        if subprocess.run(make, cwd=side, stdout=log, stderr=subprocess.STDOUT).returncode:
            print(pathlib.Path(f"{side}-build.log").read_text()[-6000:])
            sys.exit(f"{side}: build failed")
    run = subprocess.run(["./bin/x86_64_linux_unittest/openwatt_test"], cwd=side, capture_output=True, timeout=300)
    output = (run.stdout + run.stderr).decode("utf-8", "replace")
    pathlib.Path(f"{side}-output.txt").write_text(output)
    lines = [l[l.index("TRACE "):] for l in output.splitlines() if "TRACE " in l]
    print(f"{side}: exit {run.returncode}, {len(lines)} trace lines")
    if run.returncode or not lines or lines[-1] != "TRACE end 0":
        print(output[-3000:])
        sys.exit(f"{side}: run failed")
    pathlib.Path(f"{side}-trace.txt").write_text("\n".join(lines) + "\n")
    scenarios = collections.OrderedDict()
    for line in lines[:-1]:
        scenarios.setdefault(line.split()[1], []).append(line)
    return scenarios


def unescape(frame):
    return bytes.fromhex(frame)[1:-2].replace(b"\xdb\xdc", b"\xc0").replace(b"\xdb\xdd", b"\xdb")


def sent(line):
    frame = re.search(r"tx=(\S*)", line)[1]
    return NAMES[unescape(frame)[:2].hex()] if frame else "nothing"


def vin_order(before, a, b):
    """Is this the intended change: a turn where the new code asks for the first missing VIN part and the old skips it?"""
    receiver = lambda line: unescape(re.search(r"tx=(\S*)", line)[1])[4:6].hex()
    if not (sent(a).startswith("vin-") and sent(b).startswith("vin-") and receiver(a) == receiver(b)):
        return False
    flags = int(re.search(rf"id={receiver(a)} .*?flags=(\d+)", before)[1])
    missing = next(i for i in (1, 2, 3) if not flags & 0x10 << i)
    return sent(b) == f"vin-{missing}" and int(sent(a)[-1]) > missing


def field(line, name):
    return bytes.fromhex(re.search(name + r"=(\S*)", line)[1]).decode("latin1").replace("\0", ".")


old, new = build("old"), build("new")
report, failed = [], []
if list(old) != list(new):
    failed.append("scenario lists differ")
for name in old:
    a, b = old[name], new.get(name, [])
    first = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), None)
    same = len(a) == len(b) and first is None
    frames = collections.Counter(map(sent, a))
    report.append(f"{name}: {len(a)} turns, {'IDENTICAL' if same else 'DIFFERENT'}; old sent "
                  + ", ".join(f"{k} {v}" for k, v in sorted(frames.items())))
    explained = name.startswith("random") and first and vin_order(a[first - 1], a[first], b[first])
    if explained:
        report.append(f"  identical for {first} turns, then the old code skips a missing VIN part, as in quick-replug")
    if same == (name in DIFFERENT) and not explained:
        failed.append(f"{name}: unexpected result")
    if not same and first is not None:
        report.append(f"  first difference at turn {first}:\n    old {a[first]}\n    new {b[first]}")
        for side, lines in (("old", a), ("new", b)):
            requests = [sent(l) for l in lines if sent(l) != "heartbeat"]
            report.append(f"  {side} requests: {' '.join(requests[:14])}")
            report.append(f"  {side} at the end: serial '{field(lines[-1], 'serial')}' vin '{field(lines[-1], 'vin')}' "
                          + re.search(r"flags=\d+", lines[-1])[0])
for side in ("old", "new"):
    report.append(f"{side}-trace.txt sha256 {hashlib.sha256(pathlib.Path(side + '-trace.txt').read_bytes()).hexdigest()}")
report.append("RESULT: " + ("FAILED: " + "; ".join(failed) if failed else "as expected"))
pathlib.Path("results.txt").write_text("\n".join(report) + "\n")
print("\n".join(report))
sys.exit(bool(failed))
