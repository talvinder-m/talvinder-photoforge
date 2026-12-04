"""
Inpainting models for PhotoForge's "Remove" tool → Core ML.

  LaMa (big-lama, Apache-2.0)  https://github.com/advimman/lama   — best quality
  MI-GAN (MIT, Picsart)        https://github.com/Picsart-AI-Research/MI-GAN — small and fast

TorchScript files as published for IOPaint (github.com/Sanster/models). Each is wrapped so the
Core ML model takes plain images and returns an image:
    image : 512×512 RGB, 0…255
    mask  : 512×512 grayscale, 255 = remove
    output: 512×512 RGB, 0…255 (whole tile; PhotoForge keeps only the masked pixels)

Checks (the model is not saved unless they pass):
  1. Core ML matches PyTorch on a test image.
  2. A red square painted on a smooth gradient is removed: the filled area is close to the
     gradient and no longer red.

Usage: python tools/convert_inpaint.py <out_dir> <lama|migan> [...]
"""
import hashlib, os, sys, urllib.request
import numpy as np
import torch, torch.nn as nn
import coremltools as ct
from PIL import Image, ImageDraw

URLS = {
    "lama": ("https://github.com/Sanster/models/releases/download/add_big_lama/big-lama.pt", "e3aa4aaa15225a33ec84f9f4bc47e500"),
    "migan": ("https://github.com/Sanster/models/releases/download/migan/migan_traced.pt", "76eb3b1a71c400ee3290524f7a11b89c"),
}
NAMES = {"lama": "LaMaInpaint", "migan": "MIGANInpaint"}
S = 512


def fetch(kind, out):
    url, md5 = URLS[kind]
    path = os.path.join(out, os.path.basename(url))
    if not os.path.exists(path):
        print("downloading", url)
        urllib.request.urlretrieve(url, path)
    got = hashlib.md5(open(path, "rb").read()).hexdigest()
    print(kind, "md5", got, "(expected", md5 + ")", os.path.getsize(path), "bytes")
    return path


class LaMaWrap(nn.Module):
    def __init__(self, m):
        super().__init__(); self.m = m

    def forward(self, image, mask):
        img = image / 255.0
        m = (mask > 127.5).float()
        out = self.m(img, m)
        return (out * 255.0).clamp(0, 255)


class MIGANWrap(nn.Module):
    def __init__(self, m):
        super().__init__(); self.m = m

    def forward(self, image, mask):
        img = image / 127.5 - 1.0
        m = (mask > 127.5).float()
        erased = img * (1 - m)
        out = self.m(torch.cat([0.5 - m, erased], dim=1))
        return (out * 127.5 + 127.5).clamp(0, 255)


def test_case():
    """A smooth colour gradient with a red square on it; the mask covers the square."""
    y, x = np.mgrid[0:S, 0:S].astype(np.float32) / (S - 1)
    rgb = np.stack([60 + 120 * x, 110 + 90 * y, 170 - 60 * x], axis=-1)
    img = Image.fromarray(rgb.clip(0, 255).astype(np.uint8))
    clean = np.asarray(img, dtype=np.float32)
    d = ImageDraw.Draw(img); d.rectangle([200, 220, 300, 320], fill=(230, 20, 20))
    mask = Image.new("L", (S, S), 0); ImageDraw.Draw(mask).rectangle([190, 210, 310, 330], fill=255)
    return img, mask, clean


def to_tensor(img, mask):
    t = torch.from_numpy(np.asarray(img, dtype=np.float32).transpose(2, 0, 1).copy()).unsqueeze(0)
    m = torch.from_numpy(np.asarray(mask, dtype=np.float32)).unsqueeze(0).unsqueeze(0)
    return t, m


def convert(kind, out):
    path = fetch(kind, out)
    jit = torch.jit.load(path, map_location="cpu").eval()
    model = (LaMaWrap if kind == "lama" else MIGANWrap)(jit).eval()
    img, mask, clean = test_case()
    t, m = to_tensor(img, mask)
    with torch.no_grad():
        ref = model(t, m)[0].numpy().transpose(1, 2, 0)
    region = np.asarray(mask) > 127
    err_pt = float(np.abs(ref[region] - clean[region]).mean())
    red_pt = float((ref[region][:, 0] - ref[region][:, 1]).mean())
    print(f"{kind} PyTorch: mean |filled − background| = {err_pt:.1f}/255, red excess {red_pt:.1f}")

    traced = torch.jit.trace(model, (t, m))
    ml = ct.convert(
        traced,
        inputs=[ct.ImageType(name="image", shape=(1, 3, S, S), color_layout=ct.colorlayout.RGB, scale=1.0),
                ct.ImageType(name="mask", shape=(1, 1, S, S), color_layout=ct.colorlayout.GRAYSCALE, scale=1.0)],
        outputs=[ct.ImageType(name="output", color_layout=ct.colorlayout.RGB)],
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT32,
        convert_to="mlprogram",
    )
    ml.short_description = {"lama": "LaMa (big-lama) inpainting — removes objects; Apache-2.0",
                            "migan": "MI-GAN inpainting — removes objects; MIT"}[kind]
    ml.license = {"lama": "Apache-2.0", "migan": "MIT"}[kind]
    ml.author = "Converted for PhotoForge from IOPaint's TorchScript releases"
    pkg = os.path.join(out, NAMES[kind] + ".mlpackage")

    try:
        res = np.asarray(ml.predict({"image": img, "mask": mask})["output"].convert("RGB"), dtype=np.float32)
        d = float(np.abs(res - ref).mean())
        err = float(np.abs(res[region] - clean[region]).mean())
        red = float((res[region][:, 0] - res[region][:, 1]).mean())
        print(f"{kind} Core ML: mean |Core ML − PyTorch| = {d:.2f}/255, filled vs background {err:.1f}/255, red excess {red:.1f}")
        Image.fromarray(res.clip(0, 255).astype(np.uint8)).save(os.path.join(out, kind + "_test_result.png"))
        if d > 4 or err > 25 or red > 40:
            sys.exit(f"FAIL: {kind} conversion check")
    except SystemExit:
        raise
    except Exception as e:
        sys.exit(f"FAIL: {kind} Core ML predict: {e}")
    ml.save(pkg)
    print("saved", pkg)


def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    failed = []
    for kind in sys.argv[2:]:
        try:
            convert(kind, out)
        except SystemExit as e:
            print(e); failed.append(kind)
        except Exception as e:
            print(f"FAIL: {kind}: {type(e).__name__}: {e}"); failed.append(kind)
    if failed:
        sys.exit("failed: " + ", ".join(failed))


if __name__ == "__main__":
    main()
