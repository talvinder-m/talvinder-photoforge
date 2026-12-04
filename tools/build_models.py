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
    if spec.get("type") == "hf-files":
        # Downloaded by the app file by file straight from Hugging Face (pinned to a commit).
        try:
            api = f"https://huggingface.co/api/models/{spec['repo']}"
            with urllib.request.urlopen(api) as r:
                commit = json.load(r)["sha"]
            with urllib.request.urlopen(f"{api}/tree/{commit}/{spec['path']}?recursive=true") as r:
                items = json.load(r)
            parts = []
            for it in items:
                if it.get("type") != "file": continue
                rel = it["path"][len(spec["path"]):].lstrip("/")
                if not any(rel == inc or rel.startswith(inc + "/") for inc in spec["include"]): continue
                lfs = it.get("lfs") or {}
                parts.append({"path": rel, "url": f"https://huggingface.co/{spec['repo']}/resolve/{commit}/{it['path']}",
                              "sha256": lfs.get("oid"), "bytes": lfs.get("size", it.get("size", 0))})
            if spec.get("overlay"):
                # Pieces we convert ourselves, published as release assets next to the Hugging Face files.
                ov = spec["overlay"]
                r = subprocess.run([PY, f"tools/{ov['script']}", "build/models"])
                if r.returncode != 0: raise RuntimeError("overlay conversion failed")
                for mname in ov["models"]:
                    subprocess.run(["xcrun", "coremlcompiler", "compile", f"build/models/{mname}.mlpackage", "build/compiled"], check=True, capture_output=True)
                    root = f"build/compiled/{mname}.mlmodelc"
                    for dp, _, fns in os.walk(root):
                        for fn in fns:
                            full = os.path.join(dp, fn)
                            rel = f"{mname}.mlmodelc/" + os.path.relpath(full, root)
                            asset = f"{name}--" + rel.replace("/", "--")
                            data = open(full, "rb").read()
                            open(os.path.join("dist", asset), "wb").write(data)
                            parts.append({"path": rel, "url": BASE + asset, "sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)})
            got = {p["path"].split("/")[0] for p in parts}
            missing = [i for i in spec["include"] + [m + ".mlmodelc" for m in spec.get("overlay", {}).get("models", [])] if i not in got]
            if missing: raise RuntimeError(f"missing {missing}")
            entry = {k: v for k, v in spec.items() if k not in ("type", "repo", "path", "include", "overlay")}
            entry.update({"file": "", "files": parts, "sha256": commit, "bytes": sum(p["bytes"] for p in parts)})
            manifest["models"][name] = entry
            print(f"{name}: {len(parts)} files from {spec['repo']}@{commit[:8]}, {entry['bytes'] // 1048576} MB")
        except Exception as e:
            print(f"{name}: listing FAILED: {e}")
            failed.append(name)
            if old: manifest["models"][name] = old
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
