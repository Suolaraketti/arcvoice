"""Downloads the parts of the Core ML LFM3-Audio that speaking needs.

About 2.4 GB, into the ignored .cache folder. Leaves out speech recognition.
Files already complete are kept, so it can be run again after a failure.
"""
import json, os, sys, urllib.request
from concurrent.futures import ThreadPoolExecutor

REPO = "FluidInference/lfm3-audio-2b-coreml"
REVISION = "e5259314f4efec09e4fc1011ac92795c26bceb1f"
WANTED = ("ane/LFM3-L", "ane/config", "coreml/DepthDecoder", "coreml/CodecDecoder", "assets/", "LICENSE")
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".cache", "model")

def listing():
    url = f"https://huggingface.co/api/models/{REPO}/tree/{REVISION}?recursive=true"
    return [f for f in json.load(urllib.request.urlopen(url)) if f["type"] == "file" and f["path"].startswith(WANTED)]

def fetch(f):
    target = os.path.join(OUT, f["path"])
    if os.path.exists(target) and os.path.getsize(target) == f["size"]:
        return
    os.makedirs(os.path.dirname(target), exist_ok=True)
    with urllib.request.urlopen(f"https://huggingface.co/{REPO}/resolve/{REVISION}/{f['path']}") as r, open(target + ".part", "wb") as out:
        while chunk := r.read(1 << 20):
            out.write(chunk)
    assert os.path.getsize(target + ".part") == f["size"], f["path"]
    os.replace(target + ".part", target)
    print("done", f["path"], flush=True)

files = listing()
print(len(files), "files,", sum(f["size"] for f in files) // 1_000_000, "MB", flush=True)
if "--list" not in sys.argv:
    with ThreadPoolExecutor(6) as pool:
        list(pool.map(fetch, files))
    print("all complete")
