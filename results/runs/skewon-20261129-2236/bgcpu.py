import os, sys
out = []                                     # pid:ticks for every stress-ng process (utime + stime)
for p in os.listdir(sys.argv[1]):
    if not p.isdigit(): continue
    try:
        s = open(os.path.join(sys.argv[1], p, "stat")).read()
    except OSError:
        continue
    comm = s[s.index("(") + 1:s.rindex(")")]
    if comm.startswith("stress-ng"):
        f = s[s.rindex(")") + 2:].split()
        out.append("%s:%d" % (p, int(f[11]) + int(f[12])))
print(";".join(out) or "-")
