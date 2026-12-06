"""Offline contract tests. No model downloads, private images or live services."""

from __future__ import annotations

from contextlib import nullcontext
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from engines import siglip

try:
    from PIL import Image
except ImportError:
    Image = None


class Tensor:
    def __init__(self, values=None):
        self.values = values
        self.devices = []

    def to(self, device):
        self.devices.append(device)
        return self

    def detach(self):
        return self

    def cpu(self):
        return self

    def tolist(self):
        return self.values


class Tokenizer:
    unk_token_id = 2

    def __init__(self):
        self.calls = []

    def __call__(self, prompt, **kwargs):
        self.calls.append((prompt, kwargs))
        if prompt == "over limit":
            return {"input_ids": [3] * 64 + [1]}
        if prompt == "exact limit":
            return {"input_ids": [3] * 63 + [1]}
        if prompt == "unknown character":
            return {"input_ids": [3, 2, 1]}
        return {"input_ids": [3, 4, 1]}


class Processor:
    def __init__(self):
        self.tokenizer = Tokenizer()
        self.calls = []

    def __call__(self, **kwargs):
        self.calls.append(kwargs)
        return {"pixel_values": Tensor(), "input_ids": Tensor()}


class Model:
    def __init__(self):
        self.devices = []
        self.calls = []
        self.scores = [-3.5, 1.25]
        self.evaluated = False

    def to(self, device):
        self.devices.append(device)
        return self

    def eval(self):
        self.evaluated = True
        return self

    def __call__(self, **inputs):
        self.calls.append(inputs)
        return types.SimpleNamespace(logits_per_image=[Tensor(self.scores)])


class SigLIPTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        records = {}
        for name in siglip.REQUIRED_FILES:
            data = ("offline fixture " + name).encode()
            (self.root / name).write_bytes(data)
            records[name] = {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
        self.manifest = {"model_id": siglip.MODEL_ID, "revision": siglip.MODEL_REVISION, "files": records}
        (self.root / siglip.MANIFEST_NAME).write_text(json.dumps(self.manifest), encoding="utf-8")
        self.processor = Processor()
        self.model = Model()
        self.torch = types.SimpleNamespace(
            __version__="fixture-torch", float32="float32",
            cuda=types.SimpleNamespace(is_available=lambda: False), inference_mode=Mock(side_effect=nullcontext),
        )
        self.transformers = types.SimpleNamespace(
            __version__="fixture-transformers",
            AutoProcessor=types.SimpleNamespace(from_pretrained=Mock(return_value=self.processor)),
            AutoModel=types.SimpleNamespace(from_pretrained=Mock(return_value=self.model)),
        )
        patches = [
            patch.dict("os.environ", {"SIGLIP_MODEL_ROOT": str(self.root), "STYLE_DEVICE": "cpu"}),
            patch.object(siglip, "MODEL_SHA256", records["model.safetensors"]["sha256"]),
            patch.dict(sys.modules, {"torch": self.torch, "transformers": self.transformers}),
            patch("urllib.request.urlopen", side_effect=AssertionError("Tests prohibit all network requests")),
        ]
        for item in patches:
            item.start()
            self.addCleanup(item.stop)

    @staticmethod
    def candidates():
        return [{"id": "warm", "label": "暖调", "prompt": "a warm portrait photo"},
                {"id": "cool", "label": "冷调", "prompt": "a cool portrait photo"}]

    def test_status_loads_once_and_every_loader_is_strictly_offline(self):
        engine = siglip.SigLIPEngine()
        self.assertTrue(engine.status()["available"])
        self.assertEqual(engine.status()["revision"], siglip.MODEL_REVISION)
        self.assertEqual(self.transformers.AutoModel.from_pretrained.call_count, 1)
        self.assertEqual(self.transformers.AutoProcessor.from_pretrained.call_count, 1)
        for loader in (self.transformers.AutoModel.from_pretrained, self.transformers.AutoProcessor.from_pretrained):
            args, kwargs = loader.call_args
            self.assertEqual(args, (str(self.root),))
            self.assertTrue(kwargs["local_files_only"])
            self.assertFalse(kwargs["trust_remote_code"])
            self.assertEqual(kwargs["revision"], siglip.MODEL_REVISION)
        self.assertTrue(self.transformers.AutoModel.from_pretrained.call_args.kwargs["use_safetensors"])
        self.assertFalse(self.transformers.AutoProcessor.from_pretrained.call_args.kwargs["use_fast"])
        self.assertEqual(self.model.devices, ["cpu"])
        self.assertTrue(self.model.evaluated)

    def test_missing_or_changed_file_cannot_be_reported_ready(self):
        (self.root / "model.safetensors").write_bytes(b"changed")
        status = siglip.SigLIPEngine().status()
        self.assertFalse(status["available"])
        self.assertIn("校验失败", status["reason"])
        self.transformers.AutoModel.from_pretrained.assert_not_called()

    def test_windows_unicode_fallback_uses_the_same_official_tokenizer_and_image_processor(self):
        engine = siglip.SigLIPEngine()
        engine.model_root = self.root / "相机"
        self.transformers.AutoProcessor.from_pretrained.side_effect = OSError("SentencePiece filename failure")
        self.transformers.AutoTokenizer = types.SimpleNamespace(from_pretrained=Mock(return_value=self.processor.tokenizer))
        self.transformers.AutoImageProcessor = types.SimpleNamespace(from_pretrained=Mock(return_value="official-image-processor"))
        self.transformers.SiglipProcessor = Mock(return_value=self.processor)
        with patch.object(siglip, "verify_local_model", return_value=self.manifest), patch.object(siglip.os, "name", "nt"):
            self.assertTrue(engine.status()["available"])
        self.transformers.SiglipProcessor.assert_called_once_with(
            image_processor="official-image-processor", tokenizer=self.processor.tokenizer)
        for loader in (self.transformers.AutoTokenizer.from_pretrained, self.transformers.AutoImageProcessor.from_pretrained):
            self.assertTrue(loader.call_args.kwargs["local_files_only"])
            self.assertFalse(loader.call_args.kwargs["trust_remote_code"])
            self.assertFalse(loader.call_args.kwargs["use_fast"])
        self.assertEqual(engine._processor_loading, "official-components-windows-unicode-workaround")

    def test_manifest_revision_and_checkpoint_hash_are_enforced(self):
        self.manifest["revision"] = "other-revision"
        (self.root / siglip.MANIFEST_NAME).write_text(json.dumps(self.manifest), encoding="utf-8")
        self.assertFalse(siglip.SigLIPEngine().status()["available"])
        self.manifest["revision"] = siglip.MODEL_REVISION
        self.manifest["files"]["model.safetensors"]["sha256"] = "0" * 64
        (self.root / siglip.MANIFEST_NAME).write_text(json.dumps(self.manifest), encoding="utf-8")
        self.assertFalse(siglip.SigLIPEngine().status()["available"])

    def test_unavailable_cuda_is_not_implicitly_replaced_by_cpu(self):
        with patch.dict("os.environ", {"STYLE_DEVICE": "cuda"}):
            engine = siglip.SigLIPEngine()
        status = engine.status()
        self.assertFalse(status["available"])
        self.assertIn("未回退", status["reason"])
        self.transformers.AutoModel.from_pretrained.assert_not_called()

    def test_invalid_device_is_rejected(self):
        with patch.dict("os.environ", {"STYLE_DEVICE": "auto"}):
            engine = siglip.SigLIPEngine()
        self.assertFalse(engine.status()["available"])

    def test_han_and_unknown_tokens_and_overlong_text_are_not_silently_accepted(self):
        engine = siglip.SigLIPEngine()
        for prompt, diagnostic in [("暖调人像", "英文"), ("𠀀 portrait", "英文"),
                                   ("unknown character", "无法表示"), ("over limit", "未截断")]:
            with self.subTest(prompt=prompt):
                with self.assertRaisesRegex(ValueError, diagnostic):
                    engine.analyze(None, [{"id": "sample", "label": "测试", "prompt": prompt}])
        self.assertEqual(self.model.calls, [])

    def test_duplicate_or_empty_candidates_are_rejected(self):
        engine = siglip.SigLIPEngine()
        cases = [[], [{"id": "x", "label": "x", "prompt": ""}], self.candidates() * 2,
                 [{"id": "x", "label": "x", "prompt": "portrait"}] * 33]
        for candidates in cases:
            with self.subTest(candidates=candidates):
                with self.assertRaises(ValueError):
                    engine.analyze(None, candidates)

    @unittest.skipIf(Image is None, "Pillow is not installed")
    def test_raw_logits_are_ranked_and_source_image_is_not_mutated(self):
        image = Image.new("RGBA", (640, 480), (210, 120, 80, 255))
        engine = siglip.SigLIPEngine()
        result = engine.analyze(image, self.candidates())
        self.assertEqual(result["score_kind"], "raw_logit")
        self.assertEqual([(item["id"], item["score"]) for item in result["rankings"]],
                         [("cool", 1.25), ("warm", -3.5)])
        self.assertEqual(image.mode, "RGBA")
        self.assertEqual(self.processor.calls[-1]["images"].mode, "RGB")
        self.assertEqual(self.processor.calls[-1]["padding"], "max_length")
        self.assertEqual(self.processor.calls[-1]["max_length"], 64)
        self.assertFalse(self.processor.calls[-1]["truncation"])
        self.assertFalse(result["metadata"]["truncation"]["applied"])
        self.assertEqual(result["metadata"]["truncation"]["token_counts"], {"warm": 3, "cool": 3})
        self.assertEqual(result["metadata"]["source_size"], [640, 480])
        self.assertEqual(result["metadata"]["model"], siglip.MODEL_ID)
        self.assertEqual(result["metadata"]["device"], "cpu")
        self.assertEqual(self.torch.inference_mode.call_count, 1)
        engine.analyze(image, self.candidates())
        self.assertEqual(self.transformers.AutoModel.from_pretrained.call_count, 1)

    @unittest.skipIf(Image is None, "Pillow is not installed")
    def test_exact_64_token_prompt_is_accepted_but_never_truncated(self):
        self.model.scores = [0.1]
        result = siglip.SigLIPEngine().analyze(Image.new("RGB", (32, 32)),
                    [{"id": "x", "label": "x", "prompt": "exact limit"}])
        self.assertEqual(result["metadata"]["truncation"]["token_counts"]["x"], 64)

    @unittest.skipIf(Image is None, "Pillow is not installed")
    def test_nonfinite_logits_and_invalid_color_profile_fail(self):
        engine = siglip.SigLIPEngine()
        image = Image.new("RGB", (32, 32))
        self.model.scores = [float("nan"), 1.0]
        with self.assertRaisesRegex(RuntimeError, "无效"):
            engine.analyze(image, self.candidates())
        image.info["icc_profile"] = b"invalid profile"
        with self.assertRaisesRegex(ValueError, "ICC"):
            engine.analyze(image, self.candidates())


@unittest.skipUnless(os.environ.get("STYLE_SIGLIP_REAL_TEST") == "1", "Opt-in real local model test")
class RealSigLIPTests(unittest.TestCase):
    def test_synthetic_images_with_actual_offline_checkpoint(self):
        """Exercises real inference; does not assert that synthetic labels are correct."""
        import socket
        import time
        import torch
        from PIL import Image, ImageDraw, ImageEnhance
        old_threads = torch.get_num_threads()
        self.addCleanup(torch.set_num_threads, old_threads)
        torch.set_num_threads(4)
        with patch.dict(os.environ, {"STYLE_DEVICE": "cpu", "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1"}), \
             patch.object(socket.socket, "connect", side_effect=AssertionError("Real inference may not use network")):
            engine = siglip.SigLIPEngine()
            started = time.perf_counter()
            self.assertTrue(engine.status()["available"], engine.status()["reason"])
            print(json.dumps({"real_siglip_status": engine.status(),
                              "cold_seconds": round(time.perf_counter() - started, 3)}), flush=True)
            base = Image.new("RGB", (384, 512), (130, 150, 160))
            draw = ImageDraw.Draw(base)
            draw.ellipse((68, 265, 316, 620), fill=(60, 75, 90))
            draw.ellipse((108, 78, 276, 330), fill=(185, 135, 110))
            draw.pieslice((98, 66, 286, 245), 180, 360, fill=(45, 35, 30))
            draw.ellipse((150, 178, 160, 185), fill=(35, 30, 28))
            draw.ellipse((224, 178, 234, 185), fill=(35, 30, 28))
            draw.line((169, 253, 213, 253), fill=(125, 65, 60), width=4)
            images = {
                "warm": Image.blend(base, Image.new("RGB", base.size, (255, 160, 60)), 0.20),
                "cool": Image.blend(base, Image.new("RGB", base.size, (45, 115, 255)), 0.20),
                "low_saturation": ImageEnhance.Color(base).enhance(0.08),
            }
            candidates = [
                {"id": "natural", "label": "natural", "prompt": "a portrait photo with natural skin tones and neutral color grading"},
                {"id": "warm", "label": "warm", "prompt": "a portrait photo with warm golden colors"},
                {"id": "cool", "label": "cool", "prompt": "a portrait photo with cool blue colors"},
                {"id": "low_saturation", "label": "low saturation", "prompt": "a portrait photo with muted desaturated colors"},
                {"id": "moody", "label": "moody", "prompt": "a portrait photo with dark moody lighting"},
            ]
            vectors = []
            for name, image in images.items():
                started = time.perf_counter()
                result = engine.analyze(image, candidates)
                self.assertEqual(result["score_kind"], "raw_logit")
                self.assertEqual(result["metadata"]["device"], "cpu")
                self.assertFalse(result["metadata"]["truncation"]["applied"])
                self.assertEqual(set(item["id"] for item in result["rankings"]),
                                 set(item["id"] for item in candidates))
                vectors.append({item["id"]: item["score"] for item in result["rankings"]})
                print(json.dumps({"synthetic_input": name,
                                  "pixel_sha256": hashlib.sha256(image.tobytes()).hexdigest(),
                                  "inference_seconds": round(time.perf_counter() - started, 3),
                                  "rankings": result["rankings"], "metadata": result["metadata"]}), flush=True)
            self.assertNotEqual(vectors[0], vectors[1])
            self.assertNotEqual(vectors[1], vectors[2])
            for invalid_prompt in ("warm portrait 暖调", "portrait " * 100):
                with self.assertRaises(ValueError):
                    engine.analyze(base, [{"id": "rejected", "label": "rejected", "prompt": invalid_prompt}])


if __name__ == "__main__":
    unittest.main()
