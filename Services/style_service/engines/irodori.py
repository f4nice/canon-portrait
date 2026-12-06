"""Pinned Irodori parametric renderer; no learned weights or remote API calls.

The reference-matching method is adapted from Irodori's studio.svelte.js
(Copyright (c) 2026 Kyle Wong, MIT; see ../THIRD_PARTY/IRODORI.md).
Chinese intent rules and conservative presets below are this adapter's policy,
not a pretrained language model or Irodori's learned style packs.
"""

from __future__ import annotations

import hashlib
import importlib.util
import math
import os
from pathlib import Path
import re
import threading
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from PIL import Image

REVISION = "cd35ad2bb4d79df0c9cff05f0aeabe6a9b127c39"
PIPELINE_SHA256 = "3cd5a27fcc3e74d388e82a07219fe7aad6c89a077d49fb45b345ad78563a58bf"
IMPLEMENTATION = "upstream-parametric-pipeline-with-limited-intent-rules"
PRESETS = {
    "optimized": {"contrast": 6.0, "highlights": -10.0, "shadows": 8.0, "vibrance": 6.0},
    "natural": {"contrast": 2.0, "highlights": -5.0, "saturation": -2.0},
    "warm": {"temp": 16.0, "tint": 3.0, "highlights": -8.0, "vibrance": 4.0},
    "clean": {"temp": -5.0, "exposure": 0.12, "contrast": -4.0, "shadows": 12.0, "saturation": -8.0},
    "moody": {"exposure": -0.35, "contrast": 16.0, "highlights": -18.0, "shadows": -12.0, "saturation": -12.0},
}
LIMITS = {
    "exposure": (-1.0, 1.0), "contrast": (-45.0, 45.0), "temp": (-40.0, 40.0),
    "tint": (-25.0, 25.0), "saturation": (-40.0, 40.0), "vibrance": (-30.0, 30.0),
    "highlights": (-40.0, 40.0), "shadows": (-35.0, 35.0), "blacks": (-25.0, 25.0),
    "whites": (-25.0, 25.0), "vig_amount": (-20.0, 0.0),
}
LABELS = {
    "exposure": ("曝光", "EV"), "contrast": ("对比度", "点"), "temp": ("色温", "相对偏移"),
    "tint": ("色调", "相对偏移"), "saturation": ("饱和度", "点"), "vibrance": ("自然饱和度", "点"),
    "highlights": ("高光", "点"), "shadows": ("阴影", "点"), "blacks": ("黑色", "点"),
    "whites": ("白色", "点"), "vig_amount": ("暗角", "点"),
}
INTENTS = {
    "natural": (r"自然|natural", {}),
    "warm": (r"暖(?:色|调)?|温暖|warm|golden", {"temp": 20.0}),
    "cool": (r"冷(?:色|调)?|清冷|cool(?:er)?", {"temp": -18.0}),
    "bright": (r"提亮|明亮|亮一点|bright(?:er|en)?", {"exposure": 0.25, "shadows": 10.0}),
    "dark": (r"暗调|压暗|暗一点|low[ -]?key|moody|dark(?:er|en)?", {"exposure": -0.4, "shadows": -10.0}),
    "muted": (r"低饱和|去饱和|降低饱和|muted|desaturat\w*|less\s+saturat\w*", {"saturation": -20.0}),
    "vivid": (r"高饱和|增加饱和|鲜艳|艳丽|vivid|more\s+saturat\w*", {"saturation": 18.0}),
    "soft": (r"柔和|柔软|低对比|soft|low[ -]?contrast", {"contrast": -14.0, "highlights": -12.0}),
    "contrast": (r"高对比|增强对比|high[ -]?contrast|contrasty", {"contrast": 20.0}),
    "film": (r"胶片|film|analog", {"saturation": -8.0, "shadows": 6.0, "vig_amount": -5.0}),
    "preserve_face": (r"不改脸|不换脸|保持五官|保留五官|preserve\s+(?:the\s+)?face", {}),
}
OPPOSITES = (("warm", "cool"), ("bright", "dark"), ("muted", "vivid"), ("soft", "contrast"))


def _intent_plan(prompt: str) -> tuple[dict, list[str], list[str], list[str]]:
    """Recognise only documented keywords; ambiguous/negated clauses stay explicit."""
    found, unknown, notes = set(), [], []
    for clause in (part.strip() for part in re.split(r"[，,。;；\n]+", prompt)):
        if not clause:
            continue
        # The supported face-preservation phrase is a constraint, not negation of a colour rule.
        remainder = re.sub(INTENTS["preserve_face"][0], "", clause, flags=re.I)
        if re.search(r"不要|不想|避免|不太|别|\b(?:not|without|avoid|no)\b", remainder, flags=re.I):
            unknown.append(clause)
            if re.search(INTENTS["preserve_face"][0], clause, flags=re.I):
                found.add("preserve_face")
            continue
        matches = {key for key, (pattern, _) in INTENTS.items() if re.search(pattern, clause, flags=re.I)}
        found.update(matches)
        if not matches:
            unknown.append(clause)
        if re.search(r"去掉|移除|替换|换背景|换脸|瘦脸|remove|replace|relight", remainder, flags=re.I):
            unknown.append(clause) if clause not in unknown else None
    for left, right in OPPOSITES:
        if left in found and right in found:
            found.difference_update((left, right))
            notes.append(f"说明同时包含相反意图（{left}/{right}），这组规则没有应用。")
    params = {}
    if "natural" in found:
        params.update(PRESETS["natural"])
    for key in INTENTS:
        if key in found:
            params.update(INTENTS[key][1])
    return params, sorted(found), unknown, notes


class IrodoriEngine:
    def __init__(self):
        default = Path(__file__).resolve().parents[3] / ".runtime" / "vendor" / "irodori"
        self.root = Path(os.environ.get("IRODORI_ROOT", str(default))).expanduser()
        self._pipeline = None
        self._torch = None
        self._np = None
        self._image_type = None
        self._load_lock = threading.Lock()
        self._reason = "Not loaded yet."

    def _load(self) -> bool:
        with self._load_lock:
            if self._pipeline is not None:
                return True
            source = self.root / "photostyle" / "pipeline.py"
            try:
                source_bytes = source.read_bytes().replace(b"\r\n", b"\n")
            except OSError:
                self._reason = "Irodori source is missing; install the pinned revision or set IRODORI_ROOT."
                return False
            if hashlib.sha256(source_bytes).hexdigest() != PIPELINE_SHA256:
                self._reason = "Irodori pipeline does not match the pinned revision; refusing to execute it."
                return False
            try:
                import numpy as np
                import torch
                from PIL import Image
                spec = importlib.util.spec_from_file_location("_portrait_irodori_pipeline", source)
                if spec is None or spec.loader is None:
                    raise ImportError("pipeline module loader is unavailable")
                pipeline = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(pipeline)
                # Loading and a real synthetic identity render prove dependencies are usable.
                # This file has no pretrained model imports, network or download calls.
                with torch.inference_mode():
                    probe = pipeline.render(torch.full((3, 2, 2), 0.5), {})
                if tuple(probe.shape) != (3, 2, 2) or not bool(torch.isfinite(probe).all()):
                    raise RuntimeError("pipeline load probe produced invalid output")
            except (ImportError, OSError) as exc:
                self._reason = f"Irodori dependencies could not load ({type(exc).__name__}); install compatible torch, numpy and Pillow."
                return False
            except Exception as exc:
                self._reason = f"Irodori pipeline load probe failed ({type(exc).__name__})."
                return False
            self._pipeline, self._torch, self._np, self._image_type = pipeline, torch, np, Image.Image
            self._reason = "Pinned upstream pipeline loaded and synthetic render succeeded; CPU, no learned weights."
            return True

    def status(self) -> dict:
        available = self._load()
        return {"id": "irodori", "available": available, "reason": self._reason,
                "revision": REVISION, "implementation": IMPLEMENTATION}

    def _tensor(self, image):
        return self._torch.from_numpy(self._np.array(image.convert("RGB"), dtype=self._np.float32) / 255.0).permute(2, 0, 1)

    def _stats(self, rgb):
        pl, torch = self._pipeline, self._torch
        working = torch.einsum("ij,jhw->ihw", torch.as_tensor(pl.SRGB_TO_W, dtype=rgb.dtype), pl.srgb_decode(rgb))
        lab = pl.to_oklab(working.unsqueeze(0))[0]
        light = lab[0]
        return torch.stack((light.mean(), light.std(unbiased=False), lab[1].mean(), lab[2].mean(),
                            (lab[1].square() + lab[2].square()).sqrt().mean()))

    def _reference_params(self, image, reference, initial):
        """MIT adaptation of studio.svelte.js matchTo; fit global colour, never geometry."""
        from PIL import Image
        current, target = image.convert("RGB"), reference.convert("RGB")
        current.thumbnail((96, 96), Image.Resampling.LANCZOS)
        target.thumbnail((96, 96), Image.Resampling.LANCZOS)
        x, y = self._tensor(current), self._tensor(target)
        target_stats = self._stats(y)
        params = dict(initial)
        def error(plan):
            return self._stats(self._pipeline.render(x, plan)) - target_stats
        before = float(error(params).square().mean().sqrt())
        # Upstream's two coordinate passes and 12 bisections. The final adapter then
        # applies narrower safety bounds and the requested strength to every slider.
        for _ in range(2):
            for key, index, low, high in (("exposure", 0, -3.0, 3.0), ("contrast", 1, -100.0, 100.0),
                                          ("temp", 3, -100.0, 100.0), ("tint", 2, -100.0, 100.0),
                                          ("saturation", 4, -100.0, 100.0)):
                for _ in range(12):
                    middle = (low + high) / 2
                    delta = float(error({**params, key: middle})[index])
                    if delta > 0:
                        high = middle
                    else:
                        low = middle
                params[key] = round((low + high) / 2, 2)
        after = float(error(params).square().mean().sqrt())
        # Coupled coordinates can worsen a match on flat/degenerate photographs.
        if not math.isfinite(after) or after > before:
            return dict(initial), {"before_rmse": before, "fitted_rmse": after, "accepted": False}
        return params, {"before_rmse": before, "fitted_rmse": after, "accepted": True}

    def render(self, image: Image.Image, *, prompt: str, preset: str,
               reference: Image.Image | None = None, strength: float = 0.7, full_image: Image.Image | None = None) -> dict:
        if not self._load():
            raise RuntimeError(self._reason)
        if preset not in PRESETS:
            raise ValueError("Unsupported Irodori preset.")
        if not isinstance(prompt, str) or len(prompt) > 2_000:
            raise ValueError("Irodori prompt must be text with at most 2000 characters.")
        if isinstance(strength, bool) or not isinstance(strength, (int, float)) or not math.isfinite(strength) or not 0 <= strength <= 1:
            raise ValueError("Irodori strength must be finite and between zero and one.")
        if not isinstance(image, self._image_type) or image.width < 1 or image.height < 1:
            raise ValueError("Irodori requires a nonempty PIL image.")
        if reference is not None and not isinstance(reference, self._image_type):
            raise ValueError("Irodori reference must be a PIL image.")
        params = dict(PRESETS[preset])
        prompt_params, recognized, unknown, notes = _intent_plan(prompt)
        if "natural" in recognized:
            params = dict(PRESETS["natural"])
            notes.append("说明中的自然意图使用自然预设作为底，再叠加已识别的其他颜色要求。")
        match = None
        with self._torch.inference_mode():
            if reference is not None:
                params, match = self._reference_params(image, reference, params)
                notes.append("参考图仅匹配整体亮度、对比、白平衡和饱和度统计；不识别或替换人物、物体和背景。")
                if not match["accepted"]:
                    notes.append("参考图拟合未改善整体统计误差，保留预设参数。")
            params.update(prompt_params)
            bounded = {key: max(LIMITS[key][0], min(LIMITS[key][1], float(value))) * strength
                       for key, value in params.items() if key in LIMITS}
            from PIL import Image
            if full_image is None:
                result = self._render_strip(image, bounded, 0, image.size)
            else:
                result = Image.new("RGB", full_image.size)
                rows = max(1, 524288 // full_image.width)
                for y in range(0, full_image.height, rows):
                    strip = full_image.crop((0, y, full_image.width, min(y + rows, full_image.height)))
                    result.paste(self._render_strip(strip, bounded, y, full_image.size), (0, y))
            if reference is not None:
                proxy = result.copy()
                proxy.thumbnail((96, 96), Image.Resampling.LANCZOS)
                ref_proxy = reference.convert("RGB")
                ref_proxy.thumbnail((96, 96), Image.Resampling.LANCZOS)
                match["applied_rmse"] = float((self._stats(self._tensor(proxy)) - self._stats(self._tensor(ref_proxy))).square().mean().sqrt())
        notes.insert(0, "使用 Irodori 原始参数渲染管线；五个预设和中文关键词映射由本服务定义，未使用已训练风格模型或自由中文理解模型。")
        if prompt.strip() and not recognized:
            notes.append("说明未命中可执行的关键词，本次仅应用所选预设与可选参考图匹配。")
        if unknown:
            notes.append("部分说明未被有限规则解释，已保留在 unrecognized_clauses；本次不会执行其中的物体、面部或背景修改。")
        if "film" in recognized:
            notes.append("胶片规则仅调整颜色、阴影和暗角，不代表特定胶片品牌模拟。")
        operations = [{"name": LABELS[key][0], "value": round(value, 4),
                       "detail": f"{key}，单位：{LABELS[key][1]}；已应用强度 {strength:.2f}，属于照片后期参数。"}
                      for key, value in sorted(bounded.items()) if abs(value) > 1e-8]
        return {"image": result, "operations": operations, "notes": notes,
                "metadata": {"engine": "irodori", "revision": REVISION, "implementation": IMPLEMENTATION,
                             "pipeline_sha256": PIPELINE_SHA256, "model_used": False, "device": "cpu",
                             "preset": preset, "strength": float(strength), "parameters": bounded,
                             "intent_base_override": "natural" if "natural" in recognized else None,
                             "recognized_intents": recognized, "unrecognized_clauses": unknown,
                             "reference_match": match, "geometry_changed": False,
                             "width": result.width, "height": result.height}}

    def _render_strip(self, strip, params, top, frame_size):
        from PIL import Image
        torch, pl = self._torch, self._pipeline
        x = self._tensor(strip)
        if not params.get("vig_amount") or strip.size == frame_size:
            rendered = pl.render(x, params, output="srgb")
        else:
            # The adapter permits only global colour controls and vignette. Apply the
            # pinned pipeline's stages with vignette coordinates in the whole frame.
            c = pl._mat(pl.SRGB_TO_W, pl.srgb_decode(x.unsqueeze(0).clamp(0, 1)))
            c = c * pl.wb_gains(pl._get(params, "temp", 1), pl._get(params, "tint", 1)).to(c).view(1, 3, 1, 1)
            c = c * (2 ** pl._get(params, "exposure", 1).to(c)).view(1, 1, 1, 1)
            c = pl.apply_colour(pl.apply_tone(c, params), params)
            width, height = frame_size
            xx = ((torch.arange(width) + 0.5) / width * 2 - 1).square()
            yy = ((torch.arange(top, top + strip.height) + 0.5) / height * 2 - 1).square()
            radius = ((xx[None, :] + yy[:, None]) * 0.5).sqrt()
            mid = (pl._get(params, "vig_midpoint", 1) / 100).clamp(0.01, 1)
            feather = (pl._get(params, "vig_feather", 1) / 100).clamp(0.01, 1)
            low, high = mid * (1 - feather), mid + (1 - mid) * feather
            t = ((radius - low) / (high - low)).clamp(0, 1)
            c = c * 2 ** (params["vig_amount"] / 100 * pl.VIG_STOPS * t.square() * (3 - 2 * t))
            rendered = pl.srgb_encode(pl.gamut_clip(pl._mat(pl.W_TO_SRGB, c)))[0]
        if tuple(rendered.shape) != tuple(x.shape) or not bool(torch.isfinite(rendered).all()):
            raise RuntimeError("Irodori returned invalid dimensions or nonfinite pixels.")
        return Image.fromarray((rendered.clamp(0, 1).permute(1, 2, 0).cpu().numpy() * 255).round().astype("uint8"))
