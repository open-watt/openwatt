"""Sample build processes twice a second; print one line per process when stopped."""
import os, signal, sys, time
names = {"ldc2", "ldmd2", "rdmd", "cc1", "cc1plus", "ld", "ld.lld", "lld", "collect2", "cmake", "ninja", "python", "python3", "idf.py", "ccache", "dpkg", "dpkg-deb"}
hz = os.sysconf("SC_CLK_TCK"); procs = {}; start = time.time(); stop = []; peak = 0; busy = []
signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
def cpu():
    f = [int(x) for x in open("/proc/stat").readline().split()[1:]]
    return sum(f), f[3] + f[4]
last = cpu(); mark = start
while not stop:
    now = time.time(); rss = 0
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            stat = open(f"/proc/{pid}/stat").read(); comm = stat[stat.index("(") + 1:stat.rindex(")")]; f = stat[stat.rindex(")") + 2:].split()
            mem = int(f[21]) * 4096 >> 20
            if comm not in names: continue
            rss += mem; key = (pid, f[19])
            if key not in procs or procs[key][1] != comm: procs[key] = [now - start, comm, 0, 0, 0, open(f"/proc/{pid}/cmdline").read().replace("\0", " ")]
            p = procs[key]; p[2] = now - start; p[3] = max(p[3], mem); p[4] = (int(f[11]) + int(f[12])) / hz
        except (OSError, ValueError): pass
    peak = max(peak, rss)
    if now - mark >= 5:
        c = cpu(); busy.append(round(100 - 100 * (c[1] - last[1]) / max(1, c[0] - last[0]))); last = c; mark = now
    time.sleep(0.5)
print("peak MB", peak, "cpu% per 5s", busy)
import re
for a, comm, b, mem, t, cmd in sorted(procs.values()):
    if b - a < 1: continue
    tag = re.search(r"(?:obj|bin)/([\w.-]+?)_release", cmd)
    print(f"{a:6.1f} {b:6.1f} {b-a:5.1f}s cpu {t:5.1f} rss {mem:5} {comm:8} {tag and tag.group(1) or '-'} {cmd[:90]}")
