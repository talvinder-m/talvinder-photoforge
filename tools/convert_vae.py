"""
Stable Diffusion 1.5 VAE (encoder + decoder) -> Core ML, full 32-bit precision.

Apple's pre-compiled 16-bit decoder returns an almost constant grey picture on some machines
(it was checked here on a CI Mac), so PhotoForge converts the original VAE itself and checks both halves against
the PyTorch original before publishing.

Usage: python tools/convert_vae.py <out_dir>        (needs network: downloads the VAE weights)
Writes <out_dir>/VAEEncoder.mlpackage and <out_dir>/VAEDecoder.mlpackage
"""
import os, sys
import numpy as np
import torch, torch.nn as nn
import coremltools as ct
import safetensors.torch  # diffusers expects it to be loaded
from diffusers import AutoencoderKL
from diffusers.models.attention_processor import AttnProcessor

out = sys.argv[1]; os.makedirs(out, exist_ok=True)
vae = AutoencoderKL.from_pretrained("stable-diffusion-v1-5/stable-diffusion-v1-5", subfolder="vae").eval()
vae.set_attn_processor(AttnProcessor())


class Enc(nn.Module):
    def __init__(self):
        super().__init__(); self.vae = vae
    def forward(self, x):                      # x: 1x3x512x512 in -1…1 -> 1x8x64x64 (mean, log-variance)
        return self.vae.quant_conv(self.vae.encoder(x))


class Dec(nn.Module):
    def __init__(self):
        super().__init__(); self.vae = vae
    def forward(self, z):                      # z: 1x4x64x64 (not yet divided by 0.18215) -> 1x3x512x512
        return self.vae.decoder(self.vae.post_quant_conv(z))


# A picture with smooth areas, edges and colour, to compare on.
yy, xx = np.mgrid[0:512, 0:512].astype(np.float32) / 511
img = np.stack([xx, yy, 0.5 + 0.5 * np.sin(6 * xx) * np.cos(5 * yy)])
img[:, 200:320, 150:350] = np.array([0.9, 0.3, 0.1])[:, None, None]
x = torch.from_numpy(img * 2 - 1).unsqueeze(0).float()

enc, dec = Enc().eval(), Dec().eval()
with torch.no_grad():
    ref_mom = enc(x); ref_img = dec(ref_mom[:, :4])
print("PyTorch: latent mean", float(ref_mom[:, :4].mean()), "sd", float(ref_mom[:, :4].std()),
      "| round trip mean |Δ|", float((ref_img - x).abs().mean()))

def convert(module, example, in_name, out_name, path):
    traced = torch.jit.trace(module, example)
    ml = ct.convert(traced, inputs=[ct.TensorType(name=in_name, shape=tuple(example.shape))],
                    outputs=[ct.TensorType(name=out_name)], minimum_deployment_target=ct.target.macOS14,
                    compute_precision=ct.precision.FLOAT32, convert_to="mlprogram")
    ml.save(path)
    return ml

ml_enc = convert(enc, x, "sample", "moments", os.path.join(out, "VAEEncoder.mlpackage"))
ml_dec = convert(dec, ref_mom[:, :4].detach(), "z", "image", os.path.join(out, "VAEDecoder.mlpackage"))

got_mom = ml_enc.predict({"sample": x.numpy()})["moments"]
d = np.abs(got_mom - ref_mom.numpy())
print(f"VAE encoder Core ML vs PyTorch: max |Δ| {d.max():.4f}, mean |Δ| {d.mean():.5f}")
got_img = ml_dec.predict({"z": ref_mom[:, :4].numpy()})["image"]
d2 = np.abs(got_img - ref_img.numpy())
print(f"VAE decoder Core ML vs PyTorch: max |Δ| {d2.max():.4f}, mean |Δ| {d2.mean():.5f}")
# And the picture the decoder returns must look like the one that went in.
rt = float(np.abs(got_img - x.numpy()).mean())
print(f"Core ML decoder(latent of the picture) vs the picture: mean |Δ| {rt:.4f}")
if d.mean() > 0.02 or d2.mean() > 0.02 or rt > 0.15:
    sys.exit("FAIL: VAE parity")
print("saved VAEEncoder, VAEDecoder")
