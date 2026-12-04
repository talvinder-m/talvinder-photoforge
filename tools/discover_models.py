"""Lists files (with sizes and LFS sha256) of candidate Hugging Face model repos. CI-only helper."""
import json, sys, urllib.request
REPOS = sys.argv[1:]
for repo in REPOS:
    try:
        with urllib.request.urlopen(f"https://huggingface.co/api/models/{repo}/tree/main?recursive=true") as r:
            items = json.load(r)
        print(f"== {repo}")
        for it in items:
            if it.get("type") == "file":
                lfs = it.get("lfs") or {}
                print(f"  {it['path']}  {it.get('size', 0)//1048576} MB  {lfs.get('oid', '')[:16]}")
        with urllib.request.urlopen(f"https://huggingface.co/api/models/{repo}") as r:
            info = json.load(r)
        print("  license:", (info.get("cardData") or {}).get("license"), " gated:", info.get("gated"))
    except Exception as e:
        print(f"== {repo}: {e}")
