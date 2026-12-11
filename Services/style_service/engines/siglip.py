"""Offline SigLIP image/text ranking; downloading is a separate, explicit tool."""

from __future__ import annotations

import hashlib
import importlib
import io
import json
import math
import os
from pathlib import Path
import re
import threading
import unicodedata
from typing import Any

MODEL_ID = "google/siglip-base-patch16-224"
MODEL_REVISION = "7fd15f0689c79d79e38b1c2e2e2370a7bf2761ed"
MODEL_SHA256 = "2c63cb7d1f2e95ba501893cbb8faeb4ea9a3af295498d35097126228659c2af8"
IMPLEMENTATION = "huggingface-transformers-pytorch"
MANIFEST_NAME = "siglip-manifest.json"
REQUIRED_FILES = (
    "config.json", "preprocessor_config.json", "tokenizer_config.json",
    "special_tokens_map.json", "spiece.model", "tokenizer.json", "model.safetensors",
)
MAX_TOKENS = 64
MAX_CANDIDATES = 32


def default_model_root() -> Path:
    return Path(__file__).resolve().parents[3] / ".runtime" / "models" / "siglip"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def verify_local_model(root: Path) -> dict[str, Any]:
    """Verify the prepared snapshot without contacting Hugging Face."""
    try:
        manifest = json.loads((root / MANIFEST_NAME).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise ValueError("模型尚未准备，请先运行 tools/prepare_siglip.py。") from error
    if manifest.get("model_id") != MODEL_ID or manifest.get("revision") != MODEL_REVISION:
        raise ValueError("模型清单不是约定的 SigLIP 固定版本。")
    files = manifest.get("files")
    if not isinstance(files, dict) or set(files) != set(REQUIRED_FILES):
        raise ValueError("模型清单缺少必需文件或包含未约定文件。")
    if not isinstance(files["model.safetensors"], dict) or files["model.safetensors"].get("sha256") != MODEL_SHA256:
        raise ValueError("SigLIP 权重校验值不是约定的官方 checkpoint。")
    for name in REQUIRED_FILES:
        record = files[name]
        path = root / name
        if not isinstance(record, dict) or not path.is_file():
            raise ValueError("本地 SigLIP 文件不完整，请重新运行准备工具。")
        if path.stat().st_size != record.get("size") or sha256_file(path) != record.get("sha256"):
            raise ValueError("本地 SigLIP 文件校验失败，请重新运行准备工具。")
    return manifest


def _contains_han(text: str) -> bool:
    return any("CJK UNIFIED IDEOGRAPH" in unicodedata.name(char, "")
               or "CJK COMPATIBILITY IDEOGRAPH" in unicodedata.name(char, "")
               for char in text)


class SigLIPEngine:
    """One reusable local model. A failed cold start requires an explicit restart."""

    def __init__(self) -> None:
        configured = os.environ.get("SIGLIP_MODEL_ROOT")
        self.model_root = Path(configured).expanduser().resolve() if configured else default_model_root()
        self.device = os.environ.get("STYLE_DEVICE", "cpu").strip().lower()
        self._load_lock = threading.Lock()
        self._attempted = False
        self._reason = ""
        self._model: Any = None
        self._processor: Any = None
        self._torch: Any = None
        self._transformers_version = ""
        self._processor_loading = "autoprocessor"

    def _ensure_loaded(self) -> None:
        with self._load_lock:
            if self._attempted:
                return
            self._attempted = True
            try:
                if self.device != "cpu" and not re.fullmatch(r"cuda(?::\d+)?", self.device):
                    raise ValueError("STYLE_DEVICE 只支持 cpu、cuda 或 cuda:<编号>，不会自动更换设备。")
                verify_local_model(self.model_root)
                torch = importlib.import_module("torch")
                transformers = importlib.import_module("transformers")
                if self.device.startswith("cuda") and not torch.cuda.is_available():
                    raise ValueError("已指定 CUDA，但当前运行环境不可用；未回退到其他设备。")
                local_options = {"revision": MODEL_REVISION, "local_files_only": True,
                                 "trust_remote_code": False, "use_fast": False}
                try:
                    processor = transformers.AutoProcessor.from_pretrained(str(self.model_root), **local_options)
                except OSError:
                    if os.name != "nt" or str(self.model_root).isascii():
                        raise
                    # Transformers 4.57.3 formats the processor using deepcopy. SentencePiece's
                    # pickle restoration then reopens its filename through C++, which fails for
                    # some Windows Unicode paths. Construct the *same* official components without
                    # that repr/deepcopy; SiglipTokenizer itself loads serialized bytes correctly.
                    tokenizer = transformers.AutoTokenizer.from_pretrained(str(self.model_root), **local_options)
                    image_processor = transformers.AutoImageProcessor.from_pretrained(str(self.model_root), **local_options)
                    processor = transformers.SiglipProcessor(image_processor=image_processor, tokenizer=tokenizer)
                    self._processor_loading = "official-components-windows-unicode-workaround"
                model = transformers.AutoModel.from_pretrained(
                    str(self.model_root), revision=MODEL_REVISION, local_files_only=True,
                    trust_remote_code=False, use_safetensors=True,
                    dtype=torch.float32, attn_implementation="eager",
                ).to(self.device).eval()
                self._torch = torch
                self._processor = processor
                self._model = model
                self._transformers_version = str(transformers.__version__)
            except ValueError as error:
                self._reason = str(error)
            except (ImportError, OSError) as error:
                self._reason = f"SigLIP 离线依赖或文件不可用（{type(error).__name__}）；请核对准备步骤后重启服务。"
            except Exception as error:
                self._reason = f"SigLIP 离线加载失败（{type(error).__name__}）；请核对模型与设备后重启服务。"

    def status(self) -> dict[str, Any]:
        self._ensure_loaded()
        return {
            "id": "siglip", "available": self._model is not None, "reason": self._reason,
            "revision": MODEL_REVISION, "implementation": IMPLEMENTATION,
        }

    def _validate_candidates(self, candidates: list[dict[str, str]]) -> tuple[list[dict[str, str]], dict[str, int]]:
        if not isinstance(candidates, list) or not 1 <= len(candidates) <= MAX_CANDIDATES:
            raise ValueError(f"SigLIP 需要 1 至 {MAX_CANDIDATES} 个候选描述。")
        validated: list[dict[str, str]] = []
        token_counts: dict[str, int] = {}
        for candidate in candidates:
            if not isinstance(candidate, dict):
                raise ValueError("候选描述格式无效。")
            fields = {key: candidate.get(key) for key in ("id", "label", "prompt")}
            if any(not isinstance(value, str) or not value.strip() for value in fields.values()):
                raise ValueError("每个候选都需要非空的 id、label 与英文 prompt。")
            item = {key: str(value).strip() for key, value in fields.items()}
            if item["id"] in token_counts:
                raise ValueError("候选 id 不可重复。")
            if len(item["id"]) > 128 or len(item["label"]) > 256 or len(item["prompt"]) > 2048:
                raise ValueError("候选描述过长。")
            if _contains_han(item["prompt"]):
                raise ValueError("此 SigLIP checkpoint 只接收英文候选；中文说明须先明确映射为英文描述。")
            ids = self._processor.tokenizer(
                item["prompt"], add_special_tokens=True, padding=False, truncation=False,
                return_attention_mask=False, verbose=False,
            )["input_ids"]
            if len(ids) > MAX_TOKENS:
                raise ValueError(f"候选 {item['id']} 为 {len(ids)} tokens，超过 {MAX_TOKENS}；已拒绝，未截断。")
            if self._processor.tokenizer.unk_token_id in ids:
                raise ValueError(f"候选 {item['id']} 包含该英文词表无法表示的字符；已拒绝，未忽略。")
            token_counts[item["id"]] = len(ids)
            validated.append(item)
        return validated, token_counts

    def analyze(self, image: Any, candidates: list[dict[str, str]]) -> dict[str, Any]:
        self._ensure_loaded()
        if self._model is None:
            raise RuntimeError(self._reason or "SigLIP 模型不可用。")
        candidates, token_counts = self._validate_candidates(candidates)
        from PIL import Image, ImageCms, ImageOps
        if not isinstance(image, Image.Image) or image.width < 1 or image.height < 1:
            raise ValueError("SigLIP 需要有效的 PIL 图片。")
        source_size = list(image.size)
        prepared = ImageOps.exif_transpose(image)
        profile = prepared.info.get("icc_profile")
        if profile:
            try:
                prepared = ImageCms.profileToProfile(
                    prepared, ImageCms.ImageCmsProfile(io.BytesIO(profile)),
                    ImageCms.createProfile("sRGB"), outputMode="RGB",
                )
            except (OSError, ValueError, ImageCms.PyCMSError) as error:
                raise ValueError("图片 ICC 色彩配置无法转换为 sRGB，已停止匹配。") from error
        else:
            prepared = prepared.convert("RGB")
        inputs = self._processor(
            images=prepared, text=[item["prompt"] for item in candidates],
            padding="max_length", max_length=MAX_TOKENS, truncation=False,
            return_tensors="pt",
        )
        inputs = {name: tensor.to(self.device) for name, tensor in inputs.items()}
        with self._torch.inference_mode():
            output = self._model(**inputs)
        scores = output.logits_per_image[0].detach().cpu().tolist()
        if len(scores) != len(candidates) or any(not math.isfinite(float(score)) for score in scores):
            raise RuntimeError("SigLIP 返回无效的匹配分数。")
        rankings = [{**item, "score": float(score)} for item, score in zip(candidates, scores)]
        rankings.sort(key=lambda item: item["score"], reverse=True)
        return {
            "rankings": rankings, "score_kind": "raw_logit",
            "notes": [
                "这是图片与英文候选描述的匹配排序，不是摄影风格准确率或校准概率。",
                "画面内容、人物与背景也会影响分数；本结果不直接写入相机设置或生成修图。",
                "候选均使用原模型 tokenizer；没有截断或静默忽略未知字符。",
            ],
            "metadata": {
                "model": MODEL_ID, "revision": MODEL_REVISION,
                "implementation": IMPLEMENTATION, "device": self.device,
                "torch_version": str(self._torch.__version__),
                "transformers_version": self._transformers_version,
                "processor_loading": self._processor_loading,
                "source_size": source_size, "input_size": [224, 224], "color_space": "sRGB",
                "preprocessing": "checkpoint SiglipImageProcessor: RGB bicubic 224x224, (pixel/255-0.5)/0.5",
                "truncation": {"applied": False, "max_tokens": MAX_TOKENS, "token_counts": token_counts},
            },
        }
