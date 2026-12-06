"""Synthetic-only checks against the real pinned upstream pipeline; no downloads."""

from __future__ import annotations

import importlib.util
import os
from pathlib import Path
import socket
import tempfile
import unittest
from unittest.mock import patch

from Services.style_service.engines.irodori import IrodoriEngine, PIPELINE_SHA256, REVISION


class IrodoriAvailabilityTests(unittest.TestCase):
    def test_missing_source_is_unavailable_and_render_fails(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"IRODORI_ROOT": directory}):
            engine = IrodoriEngine()
            status = engine.status()
            self.assertEqual(status["id"], "irodori")
            self.assertEqual(status["revision"], REVISION)
            self.assertFalse(status["available"])
            self.assertIn("missing", status["reason"])
            with self.assertRaisesRegex(RuntimeError, "missing"):
                engine.render(None, prompt="暖色", preset="warm")

    def test_modified_source_is_rejected_before_execution(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {"IRODORI_ROOT": directory}):
            folder = Path(directory) / "photostyle"
            folder.mkdir()
            (folder / "pipeline.py").write_text("raise AssertionError('must not execute')", encoding="utf-8")
            status = IrodoriEngine().status()
            self.assertFalse(status["available"])
            self.assertIn("pinned revision", status["reason"])


@unittest.skipUnless(all(importlib.util.find_spec(name) is not None for name in ("torch", "numpy", "PIL")),
                     "real renderer dependencies are not installed")
class IrodoriRenderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Any implicit model/network download makes even the availability probe fail.
        with patch.object(socket.socket, "connect", side_effect=AssertionError("network forbidden in Irodori checks")):
            cls.engine = IrodoriEngine()
            status = cls.engine.status()
            if not status["available"]:
                raise AssertionError(status["reason"])
        import numpy as np
        from PIL import Image
        cls.np, cls.Image = np, Image
        xs = np.linspace(0, 255, 96, dtype=np.uint8)
        rgb = np.empty((64, 96, 3), dtype=np.uint8)
        rgb[:, :, 0] = xs
        rgb[:, :, 1] = np.linspace(25, 220, 64, dtype=np.uint8)[:, None]
        rgb[:, :, 2] = 255 - xs
        cls.original = Image.fromarray(rgb)

    def render(self, **kwargs):
        with patch.object(socket.socket, "connect", side_effect=AssertionError("network forbidden in Irodori checks")):
            return self.engine.render(self.original, prompt=kwargs.pop("prompt", ""), preset=kwargs.pop("preset", "natural"), **kwargs)

    def test_real_pipeline_preset_changes_pixels_without_mutating_input(self):
        before = self.np.array(self.original)
        result = self.render(preset="warm", strength=0.7)
        after = self.np.array(result["image"])
        self.assertEqual(result["image"].size, self.original.size)
        self.assertEqual(result["image"].mode, "RGB")
        self.assertTrue(self.np.array_equal(before, self.np.array(self.original)))
        self.assertGreater(float(self.np.abs(after.astype(float) - before).mean()), 0.5)
        self.assertEqual(result["metadata"]["pipeline_sha256"], PIPELINE_SHA256)
        self.assertFalse(result["metadata"]["model_used"])
        self.assertFalse(result["metadata"]["geometry_changed"])
        self.assertTrue(result["operations"])

    def test_zero_strength_is_pipeline_identity(self):
        result = self.render(preset="moody", strength=0.0)
        error = self.np.abs(self.np.array(result["image"], dtype=float) - self.np.array(self.original, dtype=float))
        self.assertLessEqual(float(error.max()), 1.0)
        self.assertEqual(result["operations"], [])

    def test_supported_chinese_intents_and_unknown_instruction_are_explicit(self):
        result = self.render(prompt="暖色，低饱和，不改脸，去掉背景路人", preset="optimized")
        metadata = result["metadata"]
        self.assertIn("warm", metadata["recognized_intents"])
        self.assertIn("muted", metadata["recognized_intents"])
        self.assertIn("preserve_face", metadata["recognized_intents"])
        self.assertIn("去掉背景路人", metadata["unrecognized_clauses"])
        self.assertGreater(metadata["parameters"]["temp"], 0)
        self.assertLess(metadata["parameters"]["saturation"], 0)
        self.assertTrue(any("未使用已训练" in note for note in result["notes"]))

    def test_negation_and_opposed_intents_do_not_silently_apply(self):
        result = self.render(prompt="不要暖色，明亮又暗调", preset="natural")
        self.assertNotIn("warm", result["metadata"]["recognized_intents"])
        self.assertNotIn("bright", result["metadata"]["recognized_intents"])
        self.assertNotIn("dark", result["metadata"]["recognized_intents"])
        self.assertIn("不要暖色", result["metadata"]["unrecognized_clauses"])

    def test_natural_instruction_replaces_moody_base_and_unknown_is_reported(self):
        result = self.render(prompt="自然", preset="moody")
        self.assertEqual(result["metadata"]["intent_base_override"], "natural")
        self.assertNotIn("exposure", result["metadata"]["parameters"])
        unknown = self.render(prompt="去掉背景路人")
        self.assertTrue(any("未命中可执行" in note for note in unknown["notes"]))

    def test_reference_matches_statistics_with_real_pipeline(self):
        # A reference made with the same renderer provides a known attainable target.
        reference = self.engine.render(self.original, prompt="明亮，暖色", preset="natural", strength=0.65)["image"]
        result = self.render(reference=reference, strength=1.0)
        fit = result["metadata"]["reference_match"]
        self.assertTrue(fit["accepted"])
        self.assertLess(fit["fitted_rmse"], fit["before_rmse"])
        self.assertEqual(result["image"].size, self.original.size)
        self.assertTrue(all(self.np.isfinite(value) for value in result["metadata"]["parameters"].values()))

    def test_invalid_arguments_fail_without_alternative_output(self):
        for strength in (float("nan"), float("inf"), -0.1, 1.1, True):
            with self.subTest(strength=strength), self.assertRaises(ValueError):
                self.render(strength=strength)
        with self.assertRaises(ValueError):
            self.render(preset="not-an-irodori-preset")


if __name__ == "__main__":
    unittest.main()
