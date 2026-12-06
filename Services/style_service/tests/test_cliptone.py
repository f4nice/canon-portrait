from __future__ import annotations

import bisect
import math
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import numpy as np
from PIL import Image
import torch

from Services.style_service.engines.cliptone import CLIPtoneEngine, REVISION, adaptive_lut_transform


def scalar_reference(image: np.ndarray, lut: np.ndarray, vertices: np.ndarray) -> np.ndarray:
    """Independent scalar transcription of upstream CPU forward, not a torch wrapper."""
    output = np.empty_like(image)
    dimension = lut.shape[-1]
    for batch in range(image.shape[0]):
        for y in range(image.shape[2]):
            for x in range(image.shape[3]):
                indices, fractions = [], []
                for channel in range(3):
                    value = float(image[batch, channel, y, x])
                    anchors = vertices[batch, channel].tolist()
                    index = min(dimension - 2, max(0, bisect.bisect_left(anchors, value) - 1))
                    indices.append(index)
                    fractions.append((value - anchors[index]) / (anchors[index + 1] - anchors[index] + 1e-10))
                for channel in range(3):
                    total = 0.0
                    for b in (0, 1):
                        for g in (0, 1):
                            for r in (0, 1):
                                weight = math.prod(fractions[c] if offset else 1 - fractions[c]
                                                   for c, offset in enumerate((r, g, b)))
                                total += weight * float(lut[batch, channel, indices[2] + b, indices[1] + g, indices[0] + r])
                    output[batch, channel, y, x] = total
    return output


class AdaptiveLUTTests(unittest.TestCase):
    def test_identity_including_exact_vertices_and_borders(self):
        coordinates = torch.tensor([0.0, 0.1, 0.4, 0.8, 1.0], dtype=torch.float32)
        blue, green, red = torch.meshgrid(coordinates, coordinates, coordinates, indexing="ij")
        lut = torch.stack((red, green, blue)).unsqueeze(0)
        vertices = coordinates.repeat(1, 3, 1)
        image = torch.tensor([[[[0, 0.1, 0.8, 1]], [[1, 0.4, 0.1, 0]], [[0.2, 0.5, 0.6, 1]]]], dtype=torch.float32)
        torch.testing.assert_close(adaptive_lut_transform(image, lut, vertices, chunk_pixels=2), image, atol=2e-7, rtol=0)

    def test_nonuniform_random_luts_match_independent_cpu_reference(self):
        rng = np.random.default_rng(8417)
        image = rng.random((2, 3, 3, 4), dtype=np.float32)
        image[0, :, 0, 0] = 0
        image[1, :, 0, 0] = 1
        lut = rng.random((2, 3, 5, 5, 5), dtype=np.float32)
        widths = rng.uniform(0.02, 1, size=(2, 3, 4)).astype(np.float32)
        widths /= widths.sum(axis=-1, keepdims=True)
        vertices = np.concatenate((np.zeros((2, 3, 1), dtype=np.float32), widths.cumsum(axis=-1)), axis=-1)
        expected = scalar_reference(image, lut, vertices)
        actual = adaptive_lut_transform(torch.from_numpy(image), torch.from_numpy(lut), torch.from_numpy(vertices), chunk_pixels=5)
        np.testing.assert_allclose(actual.numpy(), expected, atol=3e-7, rtol=2e-6)

    def test_channel_axis_order_is_rgb(self):
        image = torch.tensor([[[[0.2]], [[0.4]], [[0.8]]]], dtype=torch.float32)
        coordinates = torch.linspace(0, 1, 3)
        blue, green, red = torch.meshgrid(coordinates, coordinates, coordinates, indexing="ij")
        lut = torch.stack((blue, red, green)).unsqueeze(0)
        result = adaptive_lut_transform(image, lut, coordinates.repeat(1, 3, 1))
        torch.testing.assert_close(result, image[:, [2, 0, 1]], atol=2e-7, rtol=0)

    def test_invalid_shapes_nonfinite_and_dtype_are_rejected(self):
        image = torch.zeros((1, 3, 2, 2))
        lut = torch.zeros((1, 3, 3, 3, 3))
        vertices = torch.linspace(0, 1, 3).repeat(1, 3, 1)
        for broken in (image.double(), image + float("nan"), image - 0.1):
            with self.assertRaises(ValueError):
                adaptive_lut_transform(broken, lut, vertices)
        with self.assertRaises(ValueError):
            adaptive_lut_transform(image, lut, vertices.flip(-1))
        with self.assertRaises(ValueError):
            adaptive_lut_transform(image[:, :2], lut, vertices)


class EngineContractTests(unittest.TestCase):
    def test_chinese_and_invalid_strength_fail_before_weight_loading(self):
        engine = CLIPtoneEngine()
        image = Image.new("RGB", (8, 8), (70, 80, 90))
        with patch.object(engine, "_load", side_effect=AssertionError("weights must not load")):
            for prompt in ("保留暗调", "warm 暖色"):
                with self.assertRaisesRegex(ValueError, "English translation"):
                    engine.render(image, prompt=prompt, preset="moody")
            for strength in (float("nan"), -0.1, 1.1, True):
                with self.assertRaises(ValueError):
                    engine.render(image, prompt="warm", preset="warm", strength=strength)

    def test_unprepared_engine_reports_unavailable_without_downloads(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {"CLIPTONE_ROOT": temporary, "CLIPTONE_MODEL_ROOT": temporary, "STYLE_DEVICE": "cpu"}):
            engine = CLIPtoneEngine()
            self.assertFalse(engine.status()["available"])
            self.assertEqual(engine.status()["revision"], REVISION)
        with patch.dict(os.environ, {"STYLE_DEVICE": "mps"}):
            self.assertFalse(CLIPtoneEngine().status()["available"])

    def test_malformed_manifest_cannot_claim_availability(self):
        import json
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {"CLIPTONE_ROOT": temporary, "CLIPTONE_MODEL_ROOT": temporary, "STYLE_DEVICE": "cpu"}):
            folder = Path(temporary)
            for filename in ("ailutmodel.py", "adaptation.py", "AiLUT-FiveK-sRGB.pth", "RN50.pt", "pretrained.pth"):
                (folder / filename).write_bytes(b"not-a-model")
            for manifest in (None, [], {"source_revision": REVISION, "weights": None},
                             {"source_revision": REVISION, "weights": {"RN50.pt": None}, "source_sha256": {}}):
                (folder / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
                self.assertFalse(CLIPtoneEngine().status()["available"])


@unittest.skipUnless(os.environ.get("CLIPTONE_RUN_MODEL_TEST") == "1", "set CLIPTONE_RUN_MODEL_TEST=1 after explicit artifact preparation")
class RealModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.engine = CLIPtoneEngine()
        if not cls.engine.status()["available"]:
            raise AssertionError(cls.engine.status()["reason"])

    def test_real_checkpoints_change_synthetic_pixels_by_text(self):
        x, y = np.meshgrid(np.linspace(0, 1, 96), np.linspace(0, 1, 64))
        values = np.stack((0.15 + 0.7 * x, 0.2 + 0.55 * y, 0.15 + 0.5 * (1 - x)), axis=-1)
        image = Image.fromarray((values * 255).round().astype(np.uint8), mode="RGB")
        before = np.asarray(image).copy()
        warm = self.engine.render(image, prompt="warm golden", preset="warm", reference=image, strength=0.7)
        cool = self.engine.render(image, prompt="cool blue", preset="clean", strength=0.7)
        np.testing.assert_array_equal(np.asarray(image), before)
        self.assertEqual(warm["image"].size, image.size)
        self.assertTrue(warm["metadata"]["model_inference"])
        self.assertFalse(warm["metadata"]["reference_used"])
        self.assertGreater(np.abs(np.asarray(warm["image"], dtype=float) - before).mean(), 0.25)
        self.assertGreater(np.abs(np.asarray(warm["image"], dtype=float) - np.asarray(cool["image"], dtype=float)).mean(), 0.25)
        self.assertTrue(any("参考" in note for note in warm["notes"]))
        self.assertEqual(len(warm["metadata"]["weight_sha256"]), 3)
        unchanged = self.engine.render(image, prompt="warm golden", preset="warm", strength=0)
        np.testing.assert_array_equal(np.asarray(unchanged["image"]), before)
        with self.assertRaisesRegex(ValueError, "zero text direction"):
            self.engine.render(image, prompt="Normal", preset="natural")
        destination = os.environ.get("CLIPTONE_TEST_OUTPUT_DIR")
        if destination:
            folder = Path(destination)
            folder.mkdir(parents=True, exist_ok=True)
            image.save(folder / "synthetic-input.jpg", quality=95)
            warm["image"].save(folder / "synthetic-warm.jpg", quality=95)
            cool["image"].save(folder / "synthetic-cool.jpg", quality=95)
            import json
            (folder / "validation.json").write_text(json.dumps({"warm": warm["metadata"], "cool": cool["metadata"],
                "input_unchanged": True, "mean_absolute_text_difference": float(np.abs(np.asarray(warm["image"], dtype=float) - np.asarray(cool["image"], dtype=float)).mean())}, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    unittest.main()
