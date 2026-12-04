"""CI only: downloads the Stable Diffusion files listed in the published manifest into
<dir>/StableDiffusion15.mlmodelc (in parallel, resumable), so the self-test can run the generator."""
import concurrent.futures, json, os, subprocess, sys, urllib.request
root = sys.argv[1]
m = json.load(urllib.request.urlopen("https://github.com/talvinder-m/talvinder-photoforge/releases/download/models-v1/manifest.json"))
e = m["models"].get("StableDiffusion15")
if not e:
    sys.exit("not in the manifest yet")
dest = os.path.join(root, "StableDiffusion15.mlmodelc")
if os.path.exists(os.path.join(dest, ".complete")):
    print("already complete"); sys.exit(0)
def get(p):
    t = os.path.join(dest, p["path"])
    if os.path.exists(t) and os.path.getsize(t) == p["bytes"]:
        return 0
    os.makedirs(os.path.dirname(t), exist_ok=True)
    r = subprocess.run(["curl", "-sSfL", "--retry", "4", "-o", t, p["url"]])
    ok = r.returncode == 0 and os.path.getsize(t) == p["bytes"]
    print(("ok " if ok else "FAILED ") + p["path"], flush=True)
    return 0 if ok else 1
with concurrent.futures.ThreadPoolExecutor(8) as ex:
    bad = sum(ex.map(get, e["files"]))
if bad:
    sys.exit(f"{bad} files failed")
open(os.path.join(dest, ".complete"), "w").close()
print("complete", sum(p["bytes"] for p in e["files"]) // 1048576, "MB")
