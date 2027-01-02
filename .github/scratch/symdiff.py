import collections, subprocess, sys

def load(path):
    seen, out = set(), collections.Counter()
    for line in open(path):
        parts = line.split(None, 3)
        if len(parts) == 4 and parts[2] in "tTwWvVrRdDbB" and (parts[0], parts[1]) not in seen:
            seen.add((parts[0], parts[1]))
            out[parts[3].strip()] += int(parts[1], 16)
    return out

base, new = load(sys.argv[1]), load(sys.argv[2])
delta = {n: new[n] - base[n] for n in base.keys() | new.keys() if new[n] != base[n]}
names = list(delta)
text = subprocess.run(["ddemangle"], input="\n".join(names), text=True, capture_output=True).stdout.splitlines()
pretty = dict(zip(names, text)) if len(text) == len(names) else {}
print("total", sum(delta.values()))
for n in sorted(delta, key=lambda n: -abs(delta[n]))[:45]:
    print("%7d %7d  %s" % (delta[n], new[n], pretty.get(n, n)[:190]))
