"""Fetches an already-converted Core ML package from Hugging Face (no conversion needed).
Usage: python3 tools/convert_hf.py <outdir> "<repo>|<path of .mlpackage in repo>|<Name>"
Writes <outdir>/<Name>.mlpackage. CI-only."""
import json, os, sys, urllib.request, urllib.parse

out, spec = sys.argv[1], sys.argv[2]
repo, path, name = spec.split("|")
api = f"https://huggingface.co/api/models/{repo}/tree/main/{urllib.parse.quote(path)}?recursive=true"
with urllib.request.urlopen(api) as r:
    items = json.load(r)
files = [it["path"] for it in items if it.get("type") == "file"]
if not files:
    sys.exit(f"nothing found at {repo}/{path}")
dest = os.path.join(out, f"{name}.mlpackage")
for f in files:
    rel = f[len(path):].lstrip("/")
    target = os.path.join(dest, rel)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    url = f"https://huggingface.co/{repo}/resolve/main/{urllib.parse.quote(f)}"
    print("fetch", f, flush=True)
    urllib.request.urlretrieve(url, target)
# Show the model's inputs and outputs for the log.
try:
    import coremltools as ct
    m = ct.models.MLModel(dest, skip_model_load=True)
    print(m.get_spec().description)
except Exception as e:
    print("describe:", e)
print("ok", dest)
