"""CLIPtone inference using official learned weights and a CPU/CUDA AiLUT operator.

Artifacts are prepared separately. Neither status() nor render() downloads anything.
The nonuniform LUT interpolation below follows the upstream CPU forward operator.
"""
from __future__ import annotations

import hashlib
import ast
import importlib.util
import io
import json
import math
import os
from pathlib import Path
import re
import threading
import types
from typing import Any

REVISION = "128a4ef5032df9b7ad81eb4411f7ca874caba76a"
IMPLEMENTATION = "cliptone-rn50-ailut-pytorch-trilinear-v1"
_REPO = Path(__file__).resolve().parents[3]
_FILES = ("AiLUT-FiveK-sRGB.pth", "RN50.pt", "pretrained.pth")
_SOURCE_FILES = ("ailutmodel.py", "adaptation.py")
_SOURCE_SHA256 = {
    "ailutmodel.py": "7275cf930025b3eb37fbe314222f26ef007fac1d20fa964c08bb8a5d50d28ce5",
    "adaptation.py": "20c68920e272158a104b410baee6cac4e922932ea5928c3ca2d54f8a1a588feb",
}
_WEIGHT_SHA256 = {
    "AiLUT-FiveK-sRGB.pth": "bca51f280f148b1edaa71a863e6f57a78668162e2cc35fcd93b5a8c1ed81eacf",
    "RN50.pt": "afeb0e10f9e5a86da6080e35cf09123aca3b358a0c3e3b6c78a7b63bc04b6762",
    "pretrained.pth": "371cac331196434613f5c2472bd0583a4b97fe92ddf0ae5afeaca9eb731ef1d1",
}
_HAN = re.compile("[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\U00020000-\U0002fa1f]")


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def adaptive_lut_transform(image: Any, lut: Any, vertices: Any, *, chunk_pixels: int = 262144) -> Any:
    """Faithful nonuniform trilinear interpolation; float32 CPU/CUDA, inference only.

    LUT storage is [batch, output_channel, blue, green, red]. The upstream
    lower_bound uses the first vertex >= the value, minus one, clamped to D-2.
    Its 1e-10 denominator offset is preserved, including at boundary pixels.
    """
    import torch

    if chunk_pixels < 1:
        raise ValueError("chunk_pixels must be positive")
    if image.ndim != 4 or image.shape[1] != 3 or lut.ndim != 5 or vertices.ndim != 3:
        raise ValueError("AiLUT expects BCHW RGB, BCDDD LUT and B3D vertices")
    batch, _, height, width = image.shape
    dimension = lut.shape[-1]
    if dimension < 2 or tuple(lut.shape) != (batch, 3, dimension, dimension, dimension):
        raise ValueError("AiLUT LUT shape mismatch")
    if tuple(vertices.shape) != (batch, 3, dimension):
        raise ValueError("AiLUT vertex shape mismatch")
    if image.device.type not in {"cpu", "cuda"}:
        raise ValueError("CLIPtone AiLUT currently supports CPU or CUDA, not MPS")
    for tensor in (image, lut, vertices):
        if tensor.device != image.device or tensor.dtype != torch.float32:
            raise ValueError("AiLUT inputs must be float32 on the same device")
        if not bool(torch.isfinite(tensor).all()):
            raise ValueError("AiLUT received non-finite input")
    if bool((vertices[..., 1:] < vertices[..., :-1]).any()):
        raise ValueError("AiLUT vertices must be nondecreasing")
    if bool((image < 0).any()) or bool((image > 1).any()):
        raise ValueError("AiLUT input must be in 0...1")

    image = image.contiguous()
    lut = lut.contiguous()
    vertices = vertices.contiguous()
    output = torch.empty_like(image)
    pixels = height * width
    for item in range(batch):
        colors = image[item].reshape(3, pixels)
        table = lut[item].reshape(3, -1)
        destination = output[item].reshape(3, pixels)
        for start in range(0, pixels, chunk_pixels):
            stop = min(start + chunk_pixels, pixels)
            indices, fractions = [], []
            for channel in range(3):
                anchors = vertices[item, channel]
                values = colors[channel, start:stop].contiguous()
                index = (torch.searchsorted(anchors, values, right=False) - 1).clamp(0, dimension - 2)
                lower = anchors[index]
                fraction = (values - lower) / (anchors[index + 1] - lower + 1e-10)
                indices.append(index)
                fractions.append(fraction)
            red, green, blue = indices
            rd, gd, bd = fractions
            result = torch.zeros((3, stop - start), dtype=torch.float32, device=image.device)
            for bz in (0, 1):
                for gy in (0, 1):
                    for rx in (0, 1):
                        index = red + rx + dimension * (green + gy) + dimension ** 2 * (blue + bz)
                        weight = (rd if rx else 1 - rd) * (gd if gy else 1 - gd) * (bd if bz else 1 - bd)
                        result.add_(table.index_select(1, index) * weight.unsqueeze(0))
            destination[:, start:stop] = result
    return output


class CLIPtoneEngine:
    def __init__(self) -> None:
        self.root = Path(os.environ.get("CLIPTONE_ROOT", _REPO / ".runtime/vendor/cliptone")).resolve()
        self.model_root = Path(os.environ.get("CLIPTONE_MODEL_ROOT", _REPO / ".runtime/models/cliptone")).resolve()
        self.device_name = os.environ.get("STYLE_DEVICE", "cpu").strip().lower()
        self._bundle: Any = None
        self._load_error: str | None = None
        self._manifest: dict[str, Any] | None = None
        self._lock = threading.RLock()

    def _preflight(self) -> str | None:
        if self.device_name != "cpu" and not re.fullmatch(r"cuda(?::[0-9]+)?", self.device_name):
            return "CLIPtone supports STYLE_DEVICE=cpu or cuda[:index]; MPS is not supported"
        for package in ("torch", "torchvision", "PIL", "numpy", "clip"):
            if importlib.util.find_spec(package) is None:
                return f"missing dependency: {package}"
        for filename in _SOURCE_FILES:
            if not (self.root / filename).is_file():
                return f"missing pinned CLIPtone source: {filename}"
        for filename in _FILES:
            if not (self.model_root / filename).is_file():
                return f"missing local CLIPtone weight: {filename}; run prepare_cliptone.py --download"
        try:
            manifest = json.loads((self.model_root / "manifest.json").read_text(encoding="utf-8"))
            if not isinstance(manifest, dict):
                return "invalid CLIPtone artifact manifest object"
            if manifest.get("source_revision") != REVISION:
                return "CLIPtone artifact manifest has the wrong source revision"
            weights = manifest.get("weights")
            source_hashes = manifest.get("source_sha256")
            if not isinstance(weights, dict) or not isinstance(source_hashes, dict):
                return "CLIPtone artifact manifest is incomplete"
            if any(not isinstance(weights.get(name), dict) or weights[name].get("sha256") != _WEIGHT_SHA256[name] for name in _FILES):
                return "CLIPtone artifact manifest does not match the pinned official download fingerprints"
            if any(source_hashes.get(name) != _SOURCE_SHA256[name] for name in _SOURCE_FILES):
                return "CLIPtone source manifest does not match the pinned upstream modules"
            self._manifest = manifest
        except (OSError, ValueError, TypeError):
            return "missing or invalid CLIPtone manifest; run prepare_cliptone.py --download"
        return None

    def status(self) -> dict[str, Any]:
        with self._lock:
            reason = self._load_error or self._preflight()
            return {"id": "cliptone", "available": reason is None, "reason": reason or "local artifacts ready; private prototype",
                    "revision": REVISION, "implementation": IMPLEMENTATION}

    def _load(self) -> Any:
        if self._bundle is not None:
            return self._bundle
        reason = self._preflight()
        if reason:
            raise RuntimeError(reason)
        import torch
        import clip

        assert self._manifest is not None
        # Verify local bytes before importing third-party modules or loading checkpoints.
        for filename in _SOURCE_FILES:
            source_digest = hashlib.sha256((self.root / filename).read_bytes().replace(b"\r\n", b"\n")).hexdigest()
            if source_digest != _SOURCE_SHA256[filename]:
                raise RuntimeError(f"CLIPtone source hash mismatch: {filename}")
        for filename in _FILES:
            if _sha256(self.model_root / filename) != _WEIGHT_SHA256[filename]:
                raise RuntimeError(f"CLIPtone weight hash mismatch: {filename}")
        device = torch.device(self.device_name)
        if device.type == "cuda":
            if not torch.cuda.is_available() or (device.index is not None and device.index >= torch.cuda.device_count()):
                raise RuntimeError("requested CUDA device is unavailable; select STYLE_DEVICE=cpu explicitly")

        # The only replaced operation is the upstream native LUT interpolation.
        # Execute the pinned neural-network modules without importing their CUDA extension.
        modules = []
        for filename in _SOURCE_FILES:
            path = self.root / filename
            tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
            if filename == "ailutmodel.py":
                imports = [node for node in tree.body if isinstance(node, ast.ImportFrom) and node.module == "ailut"]
                if len(imports) != 1 or [(alias.name, alias.asname) for alias in imports[0].names] != [("ailut_transform", None)]:
                    raise RuntimeError("unexpected pinned AiLUT operator import")
                tree.body.remove(imports[0])
            module = types.ModuleType("_yip_cliptone_" + filename[:-3])
            module.__file__ = str(path)
            module.__dict__["ailut_transform"] = adaptive_lut_transform
            # Execute only the hash-checked source, injecting the equivalent
            # operator without changing sys.modules or any upstream file.
            exec(compile(tree, str(path), "exec"), module.__dict__)
            modules.append(module)
        network_module, adaptor_module = modules
        args = types.SimpleNamespace(backbone="tpami", n_ranks=3, n_vertices=33, n_colors=3,
                                     en_adaint=True, en_adaint_share=False, pretrained=False)
        network = network_module.AiLUT(args)
        checkpoint = torch.load(self.model_root / _FILES[0], map_location="cpu", weights_only=True)
        if not isinstance(checkpoint, dict) or "state_dict" not in checkpoint:
            raise RuntimeError("unexpected official AiLUT checkpoint structure")
        network.load_state_dict(checkpoint["state_dict"], strict=True)
        clip_model, _ = clip.load(str(self.model_root / "RN50.pt"), device=device, jit=False)
        clip_model = clip_model.float().eval().requires_grad_(False)
        adaptor = adaptor_module.AdaptationModule(args, clip_model.text_projection.shape[1], network.backbone.out_channels)
        adaptor.load_state_dict(torch.load(self.model_root / "pretrained.pth", map_location="cpu", weights_only=True), strict=True)
        network = network.to(device).float().eval().requires_grad_(False)
        adaptor = adaptor.to(device).float().eval().requires_grad_(False)
        self._bundle = (torch, clip, device, network, adaptor, clip_model)
        return self._bundle

    def render(self, image: Any, *, prompt: str, preset: str, reference: Any = None,
               strength: float = 0.7, full_image: Any = None) -> dict[str, Any]:
        from PIL import Image, ImageCms, ImageOps
        import numpy as np

        if not isinstance(prompt, str) or not prompt.strip():
            raise ValueError("CLIPtone requires a nonempty English target description")
        if _HAN.search(prompt):
            raise ValueError("CLIPtone RN50 requires an explicit English translation; Chinese was not silently translated")
        if len(prompt.encode("utf-8")) > 1024:
            raise ValueError("CLIPtone English target is too long")
        if isinstance(strength, bool) or not isinstance(strength, (int, float)) or not math.isfinite(strength) or not 0 <= strength <= 1:
            raise ValueError("CLIPtone strength must be finite and in 0...1")
        if not isinstance(image, Image.Image) or image.width < 1 or image.height < 1:
            raise ValueError("CLIPtone input must be a nonempty PIL image")
        oriented = ImageOps.exif_transpose(image)
        original = oriented.convert("RGB")
        color_profile = "assumed_srgb"
        if image.info.get("icc_profile"):
            profile = ImageCms.ImageCmsProfile(io.BytesIO(image.info["icc_profile"]))
            original = ImageCms.profileToProfile(original, profile, ImageCms.createProfile("sRGB"), outputMode="RGB")
            color_profile = "converted_to_srgb"
        effective_prompt = prompt.strip().rstrip(" .")
        target_text = effective_prompt + ("." if effective_prompt.lower().endswith(" photo") else " photo.")

        with self._lock:
            try:
                torch, clip, device, network, adaptor, clip_model = self._load()
            except Exception as exc:
                self._load_error = f"CLIPtone load failed: {type(exc).__name__}: {str(exc)[:240]}"
                raise RuntimeError(self._load_error) from exc
            with torch.inference_mode():
                tokens = clip.tokenize(["Normal photo.", target_text], truncate=False).to(device)
                features = clip_model.encode_text(tokens).float()
                norms = features.norm(dim=-1, keepdim=True)
                if not bool(torch.isfinite(features).all()) or bool((norms <= 1e-8).any()):
                    raise ValueError("CLIPtone produced an invalid text feature")
                features = features / norms
                direction = features[1:2] - features[0:1]
                direction_norm = direction.norm(dim=-1, keepdim=True)
                if not bool(torch.isfinite(direction).all()) or bool((direction_norm <= 1e-6).any()):
                    raise ValueError("CLIPtone target has zero text direction relative to Normal photo.; choose a distinct tone")
                direction = direction / direction_norm
                pixels = np.asarray(original, dtype=np.float32).copy() / 255.0
                tensor = torch.from_numpy(pixels).permute(2, 0, 1).unsqueeze(0).contiguous().to(device)
                # Keep the released model's text intensity at 1.0. Public strength
                # controls a conservative image-space blend with the true original.
                deltas = adaptor(direction, 1.0)
                if full_image is None:
                    edited, _, _ = network(tensor, weights_deltas=deltas)
                    result = self._blend_image(tensor, edited, strength)
                else:
                    # Infer the nonuniform LUT from the exact original preview used in browse.
                    # Reusing it for every strip preserves the look and prevents tile seams.
                    codes = network.backbone(tensor)
                    _, table = network.lut_generator(codes, deltas[0])
                    vertices = network.adaint(codes, deltas[1]) if network.en_adaint else network.uniform_vertices.unsqueeze(0).to(device)
                    result = Image.new("RGB", full_image.size)
                    rows = max(1, 524288 // full_image.width)
                    for y in range(0, full_image.height, rows):
                        box = (0, y, full_image.width, min(y + rows, full_image.height))
                        rgb = np.array(full_image.crop(box), dtype=np.float32) / 255
                        tile = torch.from_numpy(rgb).permute(2, 0, 1).unsqueeze(0).contiguous().to(device)
                        edited = adaptive_lut_transform(tile, table, vertices).clamp(0, 1)
                        result.paste(self._blend_image(tile, edited, strength), (0, y))

        result.info["icc_profile"] = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
        notes = ["使用 CLIPtone 真实 RN50 文本适配器与 AiLUT 权重；未使用预设滤镜替代模型。",
                 "强度表示与原图的像素混合比例；模型内部文本强度固定为 1。CLIPtone 内部强度 0 仍含基础增强，不等于原图。"]
        if reference is not None:
            notes.append("CLIPtone 本引擎只接受文字调色，未使用参考图片；参考图匹配需由其他引擎单独处理。")
        assert self._manifest is not None
        return {"image": result,
                "operations": [{"name": "cliptone_model_blend", "value": float(strength), "detail": "真实 CLIPtone 模型结果与原图混合；0 保留输入像素，1 使用完整模型结果。"},
                               {"name": "cliptone_text_intensity", "value": 1.0, "detail": "官方文本适配器内部强度，区别于原图混合比例。"}],
                "notes": notes,
                "metadata": {"engine": "cliptone", "model_inference": True, "revision": REVISION,
                             "implementation": IMPLEMENTATION, "device": str(device), "preset": str(preset),
                             "effective_prompt_en": prompt.strip(), "source_text": "Normal photo.", "target_text": target_text,
                             "reference_used": False, "strength_semantics": "original_image_blend", "strength": float(strength),
                             "model_text_intensity": 1.0, "input_color_profile": color_profile,
                             "output_color_profile": "srgb", "output_size": list(result.size),
                             "weight_sha256": {name: self._manifest["weights"][name]["sha256"] for name in _FILES},
                             "license_review": "private_prototype; text-adaptor authorization not established"}}

    @staticmethod
    def _blend_image(tensor, edited, strength):
        import torch
        import numpy as np
        from PIL import Image
        if not bool(torch.isfinite(edited).all()):
            raise RuntimeError("CLIPtone model output is non-finite")
        blended = tensor.mul(1 - float(strength)).add(edited * float(strength)).clamp(0, 1)
        pixels = (blended[0].permute(1, 2, 0).cpu().numpy() * 255).round().astype(np.uint8)
        return Image.fromarray(pixels)
