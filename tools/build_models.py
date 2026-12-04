"""
Builds the downloadable models listed in tools/models.json that aren't published yet at the
same revision, and writes dist/manifest.json (merged with what's already published).
CI-only (macOS: needs xcrun coremlcompiler and ditto).
Usage: python3 tools/build_models.py <python with torch/coremltools>
"""
import hashlib, json, os, subprocess, sys, urllib.request

PY = sys.argv[1]
BASE = "https://github.com/talvinder-m/talvinder-photoforge/releases/download/models-v1/"
table = json.load(open("tools/models.json"))
try:
    with urllib.request.urlopen(BASE + "manifest.json") as r:
        published = json.load(r)
except Exception as e:
    print("no published manifest yet:", e)
    published = {"version": 1, "models": {}}

os.makedirs("build/models", exist_ok=True); os.makedirs("dist", exist_ok=True)
manifest = {"version": 1, "models": {}}
failed = []
for name, spec in table.items():
    old = published["models"].get(name)
    if old and old.get("revision") == spec["revision"]:
        manifest["models"][name] = old
        print(f"{name}: revision {spec['revision']} already published, kept")
        continue
    print(f"=== {name}: converting (revision {spec['revision']})", flush=True)
    r = subprocess.run([PY, f"tools/{spec['script']}", "build/models", spec["arg"]])
    pkg = f"build/models/{name}.mlpackage"
    if r.returncode != 0 or not os.path.exists(pkg):
        print(f"{name}: conversion FAILED")
        failed.append(name)
        if old: manifest["models"][name] = old
        continue
    subprocess.run(["xcrun", "coremlcompiler", "compile", pkg, "build/compiled"], check=True, capture_output=True)
    zipname = f"{name}.mlmodelc.zip"
    subprocess.run(["ditto", "-c", "-k", "--keepParent", f"build/compiled/{name}.mlmodelc", f"dist/{zipname}"], check=True)
    data = open(f"dist/{zipname}", "rb").read()
    entry = {k: v for k, v in spec.items() if k not in ("script", "arg")}
    entry.update({"file": zipname, "sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)})
    manifest["models"][name] = entry
    print(f"{name}: packaged {len(data) // 1048576} MB")

json.dump(manifest, open("dist/manifest.json", "w"), indent=2)
print(json.dumps(manifest, indent=2))
if failed:
    print("FAILED:", ", ".join(failed))
