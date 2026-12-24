"""Check P01 controls in an exported, offline XCTest run on a 402 × 874 pt display."""
from pathlib import Path
import sys,json,re
if not __debug__ or len(sys.argv)!=2:
    raise SystemExit("Usage: python3 -B verify-geometry.py path/to/gestures.NAME")
g=(Path(sys.argv[1])/"attachments").resolve(strict=True)
m=json.loads((g/'manifest.json').read_text())
files={a["suggestedHumanReadableName"].split("_")[0] :g/a["exportedFileName"] for t in m for a in t["attachments"]}
f=next(path for name,path in files.items() if name.startswith('P01-home-tree'))
assert f.parent==g and not f.is_symlink()
text=f.read_text()
def rect(key):
    s=next(row for row in text.splitlines() if "identifier: '"+key+"'" in row)
    return [float(v) for v in re.findall(r'[-\d.]+',s.split('{{')[1].split('}}')[0])]
lookup = {"push-saved-toggle":[288,45,92,44],"push-today-item-0":[20,199,294,280],"nuri-tab-bar":[28,798,346,56]}
for i,name in enumerate('all articles podcasts videos events'.split()):lookup['push-filter-'+name]=[20+i*81,95,44,40]
for i in range(3):lookup['push-topic-'+str(i)]=[18,550+i*80,366,73]
output=['identifier\tx\ty\twidth\theight\tresult']
for k,expected in lookup.items():
    got=rect(k)
    print(k,got,expected if got!=expected else "PASS")
    assert got==expected,(k,got)
    output.append('\t'.join([k,*[str(n) for n in got],'PASS']))
print("\n".join(output))
