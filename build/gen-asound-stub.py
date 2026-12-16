# gen-asound-stub.py <real libasound.so.2> <symbols.txt> <out.c> <out.map>
# Emits a stub whose exported symbols carry the default (@@) version the real
# alsa-lib gives them, so binaries linked against it bind to the current ABI.
import subprocess, sys, re
lib, symfile, out_c, out_map = sys.argv[1:5]
dump = subprocess.run(['objdump', '-T', lib], capture_output=True, text=True, check=True).stdout
default = {}
nodes = []
for line in dump.splitlines():
    m = re.search(r'\s(\(?)(ALSA_[\w.]+)\)?\s+(\S+)$', line)
    if not m or ' DF ' not in line and ' DO ' not in line: continue
    hidden, ver, name = m.group(1) == '(', m.group(2), m.group(3)
    if ver not in nodes: nodes.append(ver)
    if not hidden: default[name] = ver
want = [s.strip() for s in open(symfile) if s.strip()]
missing = [s for s in want if s not in default]
if missing: sys.exit('not in reference libasound: ' + ' '.join(missing))
with open(out_c, 'w') as c:
    for i, s in enumerate(want):
        c.write(f'void stub_{i}(void) {{}}\n__asm__(".symver stub_{i},{s}@@{default[s]}");\n')
with open(out_map, 'w') as m:
    m.write('ALSA_STUB_LOCAL { local: stub_*; };\n')
    for v in sorted(set(nodes)):
        m.write(f'{v} {{ }};\n')
print(f'stub: {len(want)} symbols, versions: ' + ', '.join(sorted(set(default[s] for s in want))))
