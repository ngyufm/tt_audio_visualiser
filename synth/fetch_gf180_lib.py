"""Download the GF180 7-track 5 V standard cells (typical corner, x1 drive
strengths) from the public PDK repo and merge them into one liberty file,
for quick area estimates with synth/area.sh.

    python synth/fetch_gf180_lib.py synth/gf180_x1.lib
"""
import json, urllib.request, sys, concurrent.futures as cf
repo = "google/globalfoundries-pdk-libs-gf180mcu_fd_sc_mcu7t5v0"
raw = f"https://raw.githubusercontent.com/{repo}/main/"
tree = json.load(urllib.request.urlopen(f"https://api.github.com/repos/{repo}/git/trees/main?recursive=1"))
cells = [e['path'] for e in tree['tree'] if e['path'].startswith('cells/') and e['path'].endswith('_1__tt_025C_5v00.lib')]
get = lambda p: urllib.request.urlopen(raw + p).read().decode()
hdr = get("liberty/gf180mcu_fd_sc_mcu7t5v0__tt_025C_5v00.lib").rstrip()
assert hdr.endswith('}'); hdr = hdr[:-1]
with cf.ThreadPoolExecutor(16) as ex: bodies = list(ex.map(get, cells))
open(sys.argv[1], 'w').write(hdr + "\n".join(bodies) + "\n}\n")
print(len(cells), "cells")
