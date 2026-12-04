"""
Photo restoration models → Core ML, for PhotoForge's "Restore" tool.

  gfpgan   GFPGAN v1.4 (Tencent ARC, Apache-2.0): sharpens and repairs faces (512×512 aligned crop).
  colorize Colorful Image Colorization, SIGGRAPH'17 (Zhang et al., BSD-2-Clause): black-and-white → colour.

GFPGAN's StyleGAN2 decoder scales the *weights* of each convolution by a per-image style, which
Core ML can't express. Here every ModulatedConv2d is replaced by the mathematically identical form
that scales the *input* channels instead (and rescales outputs for demodulation), with fixed noise
so results are repeatable. The conversion is checked against the original PyTorch model.

Usage: python tools/convert_restore.py <out_dir> <gfpgan|colorize> [...]   (needs git, network)
"""
import os, subprocess, sys, types, urllib.request
import numpy as np
import torch, torch.nn as nn, torch.nn.functional as F
import coremltools as ct

GFPGAN_REPO = "https://github.com/TencentARC/GFPGAN.git"
GFPGAN_WEIGHTS = "https://github.com/TencentARC/GFPGAN/releases/download/v1.3.0/GFPGANv1.4.pth"
COLOR_REPO = "https://github.com/richzhang/colorization.git"
COLOR_WEIGHTS = "https://colorizers.s3.us-east-2.amazonaws.com/siggraph17-df00044c.pth"


def clone(url, dest):
    if not os.path.exists(dest):
        subprocess.run(["git", "clone", "-q", "--depth", "1", url, dest], check=True)


def fetch(url, out):
    p = os.path.join(out, os.path.basename(url))
    if not os.path.exists(p):
        print("downloading", url)
        urllib.request.urlretrieve(url, p)
    return p


def check(name, a, b, tol):
    d = float(np.abs(a - b).max()); m = float(np.abs(a - b).mean())
    print(f"{name}: max |Δ| = {d:.4f}, mean |Δ| = {m:.5f}")
    if m > tol:
        sys.exit(f"FAIL: {name}")


# ------------------------------------------------------------------ GFPGAN

def bare_package(name, path):
    """Registers a package without running its __init__.py, so single modules can be imported."""
    m = types.ModuleType(name); m.__path__ = [path]
    sys.modules[name] = m


def stub_basicsr():
    """GFPGAN's arch files import two helpers from basicsr; provide them without installing it."""
    reg = types.SimpleNamespace(register=lambda *a, **k: (lambda c: c))
    def default_init_weights(module_list, scale=1, bias_fill=0, **kwargs):
        pass
    for name in ["basicsr", "basicsr.utils", "basicsr.utils.registry", "basicsr.archs", "basicsr.archs.arch_util"]:
        sys.modules[name] = types.ModuleType(name)
    sys.modules["basicsr.utils.registry"].ARCH_REGISTRY = reg
    sys.modules["basicsr.archs.arch_util"].default_init_weights = default_init_weights


def modulated_forward(self, x, style):
    """Same result as StyleGAN2's ModulatedConv2d for batch 1, without per-image weights."""
    b, c, h, w = x.shape
    s = self.modulation(style).view(1, c, 1, 1)
    w0 = self.weight[0]                                    # (c_out, c_in, k, k)
    x = x * s
    if self.sample_mode == "upsample":
        x = F.interpolate(x, scale_factor=2, mode="bilinear", align_corners=False)
    elif self.sample_mode == "downsample":
        x = F.interpolate(x, scale_factor=0.5, mode="bilinear", align_corners=False)
    out = F.conv2d(x, w0, padding=self.padding)
    if self.demodulate:
        wsq = w0.pow(2).sum([2, 3])                        # (c_out, c_in)
        demod = torch.rsqrt(torch.matmul(wsq, s.view(c, 1) ** 2) + self.eps)   # (c_out, 1)
        out = out * demod.view(1, self.out_channels, 1, 1)
    return out


class GFPGANWrap(nn.Module):
    """RGB 0…255 in, RGB 0…255 out (512×512)."""
    def __init__(self, net):
        super().__init__(); self.net = net

    def forward(self, image):
        x = image / 127.5 - 1.0
        out = self.net(x, return_rgb=False, randomize_noise=False)[0]
        return ((out.clamp(-1, 1) + 1) * 127.5)


def convert_gfpgan(out):
    src = os.path.join(out, "GFPGAN"); clone(GFPGAN_REPO, src)
    stub_basicsr()
    sys.path.insert(0, src)
    # Skip the packages' __init__ files (they pull in training code); load just the network files.
    bare_package("gfpgan", os.path.join(src, "gfpgan"))
    bare_package("gfpgan.archs", os.path.join(src, "gfpgan", "archs"))
    from gfpgan.archs.gfpganv1_clean_arch import GFPGANv1Clean
    from gfpgan.archs import stylegan2_clean_arch as sg
    net = GFPGANv1Clean(out_size=512, num_style_feat=512, channel_multiplier=2, decoder_load_path=None,
                        fix_decoder=False, num_mlp=8, input_is_latent=True, different_w=True, narrow=1, sft_half=True)
    ckpt = torch.load(fetch(GFPGAN_WEIGHTS, out), map_location="cpu")
    net.load_state_dict(ckpt.get("params_ema", ckpt), strict=True)
    net.eval()
    torch.manual_seed(0)
    x = torch.rand(1, 3, 512, 512) * 255
    with torch.no_grad():
        ref = GFPGANWrap(net)(x).numpy()
        sg.ModulatedConv2d.forward = modulated_forward    # the Core ML-friendly form
        model = GFPGANWrap(net).eval()
        alt = model(x).numpy()
    check("GFPGAN rewritten vs original (PyTorch)", alt, ref, 0.05)
    traced = torch.jit.trace(model, x)
    ml = ct.convert(traced,
                    inputs=[ct.ImageType(name="image", shape=(1, 3, 512, 512), color_layout=ct.colorlayout.RGB, scale=1.0)],
                    outputs=[ct.ImageType(name="output", color_layout=ct.colorlayout.RGB)],
                    minimum_deployment_target=ct.target.macOS14, compute_precision=ct.precision.FLOAT16,
                    convert_to="mlprogram")
    ml.short_description = "GFPGAN v1.4 face restoration (aligned 512×512 face) — Apache-2.0"
    ml.license = "Apache-2.0"
    from PIL import Image
    img = Image.fromarray(x[0].permute(1, 2, 0).numpy().astype(np.uint8))
    with torch.no_grad():
        ref8 = model(torch.from_numpy(np.asarray(img, dtype=np.float32).transpose(2, 0, 1).copy()).unsqueeze(0))[0].numpy().transpose(1, 2, 0)
    try:
        res = np.asarray(ml.predict({"image": img})["output"].convert("RGB"), dtype=np.float32)
        check("GFPGAN Core ML vs PyTorch (0–255)", res, ref8, 4.0)
    except SystemExit:
        raise
    except Exception as e:
        sys.exit(f"FAIL: GFPGAN Core ML predict: {e}")
    ml.save(os.path.join(out, "GFPGANFace.mlpackage")); print("saved GFPGANFace")


# ------------------------------------------------------------------ Colorization

class ColorWrap(nn.Module):
    """Input L (0…100), 1×1×256×256. Output a,b (Lab), 1×2×256×256."""
    def __init__(self, net):
        super().__init__(); self.net = net

    def forward(self, L):
        return self.net(L)


def convert_colorize(out):
    src = os.path.join(out, "colorization"); clone(COLOR_REPO, src)
    sys.path.insert(0, src)
    bare_package("colorizers", os.path.join(src, "colorizers"))
    from colorizers.siggraph17 import SIGGRAPHGenerator
    net = SIGGRAPHGenerator()
    net.load_state_dict(torch.load(fetch(COLOR_WEIGHTS, out), map_location="cpu"))
    net.eval()
    model = ColorWrap(net).eval()
    torch.manual_seed(0)
    L = torch.rand(1, 1, 256, 256) * 100
    with torch.no_grad():
        ref = model(L).numpy()
    traced = torch.jit.trace(model, L)
    ml = ct.convert(traced, inputs=[ct.TensorType(name="L", shape=(1, 1, 256, 256))],
                    outputs=[ct.TensorType(name="ab")], minimum_deployment_target=ct.target.macOS14,
                    compute_precision=ct.precision.FLOAT32, convert_to="mlprogram")
    ml.short_description = "Colorful Image Colorization (SIGGRAPH 2017) — BSD-2-Clause"
    ml.license = "BSD-2-Clause"
    try:
        res = ml.predict({"L": L.numpy()})["ab"]
        check("Colorize Core ML vs PyTorch (a,b units)", res, ref, 0.5)
    except SystemExit:
        raise
    except Exception as e:
        sys.exit(f"FAIL: colorize Core ML predict: {e}")
    ml.save(os.path.join(out, "Colorize.mlpackage")); print("saved Colorize")


def main():
    out = sys.argv[1]; os.makedirs(out, exist_ok=True)
    failed = []
    for kind in sys.argv[2:]:
        try:
            {"gfpgan": convert_gfpgan, "colorize": convert_colorize}[kind](out)
        except SystemExit as e:
            print(e); failed.append(kind)
        except Exception as e:
            import traceback; traceback.print_exc(); failed.append(kind)
    if failed:
        sys.exit("failed: " + ", ".join(failed))


if __name__ == "__main__":
    main()
