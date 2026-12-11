# SigLIP image/text matching

This service uses the original Google checkpoint, not the third-party CoreML demo.

- Model: [`google/siglip-base-patch16-224`](https://huggingface.co/google/siglip-base-patch16-224).
- Fixed Hugging Face revision: `7fd15f0689c79d79e38b1c2e2e2370a7bf2761ed`.
- Weight file: `model.safetensors`, 812,672,320 bytes (about 775 MiB).
- Weight SHA256: `2c63cb7d1f2e95ba501893cbb8faeb4ea9a3af295498d35097126228659c2af8`.
- Required auxiliary files: `config.json`, `preprocessor_config.json`, `tokenizer_config.json`,
  `special_tokens_map.json`, `spiece.model`, and `tokenizer.json`. These total about 3.2 MB.
- License: Apache-2.0, as declared in the model repository metadata. Google Big Vision's
  [license statement](https://github.com/google-research/big_vision#license) explicitly includes models.
  The original [Apache-2.0 license](https://github.com/google-research/big_vision/blob/main/LICENSE)
  and applicable attribution/NOTICE obligations must accompany redistribution. This file is provenance,
  not a substitute for the full license. The HF model card notes that it was written by the HF team.
- Architecture/paper: Zhai et al., [Sigmoid Loss for Language Image Pre-Training](https://arxiv.org/abs/2303.15343).
- Runtime implementation: Hugging Face Transformers, Apache-2.0; PyTorch, BSD-style license;
  SentencePiece, Apache-2.0. Keep the corresponding runtime dependency licenses with deployments.

## Prepare and run locally

Model files and environments belong in the ignored repository-root `.runtime` directory, not Git.
The preparation tool uses Python's standard library and only downloads a fixed file allowlist from
the official HF revision. It verifies official LFS SHA256 or Git blob hashes, then writes a local
manifest. `.bin`, Flax and duplicate checkpoints are not fetched. Interrupted large files may be
resumed when the server supports byte ranges; checksums are verified before activation.

```powershell
# Run from the repository root, using the service's isolated Python environment.
.runtime/venv/Scripts/python.exe Services/style_service/tools/prepare_siglip.py
.runtime/venv/Scripts/python.exe Services/style_service/tools/prepare_siglip.py --verify-only
.runtime/venv/Scripts/python.exe -m unittest discover -s Services/style_service/tests -p test_siglip.py
# Optional: use the already-prepared real model, generated synthetic inputs only, no network.
$env:STYLE_SIGLIP_REAL_TEST='1'
.runtime/venv/Scripts/python.exe -m unittest discover -s Services/style_service/tests -p test_siglip.py
Remove-Item Env:STYLE_SIGLIP_REAL_TEST
```

`SIGLIP_MODEL_ROOT` overrides the default `.runtime/models/siglip`. The engine requires the prepared
manifest and checks every file on cold start. It loads only local files with `local_files_only=True`,
`use_safetensors=True`, and `trust_remote_code=False`. Neither module import, status nor analysis
downloads a model or sends an image anywhere. After preparing or repairing a previously unavailable
model, restart the service; cold-start failures are cached rather than repeatedly loading/downloading.

On Windows with a non-ASCII model directory, Transformers 4.57.3's AutoProcessor diagnostic
repr/deepcopy may invoke SentencePiece's filename-based C++ pickle restoration, which cannot reopen
that path. The narrowly scoped fallback constructs the same `SiglipProcessor` from the official
`AutoTokenizer(use_fast=False)` and `AutoImageProcessor(use_fast=False)` without that diagnostic
deepcopy. It still uses the original Unigram tokenizer, serialized SentencePiece bytes and PIL image
processor; it does not approximate tokenization or copy weights to another directory. The selected
load path is reported in result metadata as `processor_loading`.

`STYLE_DEVICE=cpu` is the default. `cuda` or `cuda:<index>` must be explicit. An unavailable requested
device fails instead of silently switching. The process loads one float32 model and reuses it in
`torch.inference_mode()`. The server owns the single inference lock and request size/concurrency limits.
CPU/GPU latency and peak memory must be measured on the intended server; weight size is not peak RAM.

Reproducible runtime baseline: Python 3.11/3.12; `torch==2.9.1`, `transformers==4.57.3`,
`huggingface-hub==0.36.0`, `tokenizers==0.22.1`, `sentencepiece==0.2.1`, `protobuf==6.33.1`,
`Pillow==12.0.0`, `safetensors==0.7.0`, `numpy==2.3.5`. A CPU deployment can use the
[official PyTorch CPU wheel index](https://download.pytorch.org/whl/cpu). The local development
environment may explicitly install CUDA 12.8 PyTorch and matching torchvision; that does not make
CUDA a deployment requirement. Keep a full platform-specific lock file when deploying.

## Inputs, scores and limitations

The checkpoint was trained on English WebLI image/text pairs. Its SentencePiece Unigram vocabulary
has 32,000 entries and unknown token ID 2; the published vocabulary contains no basic Han ideograph
pieces. Chinese situation text is not accepted as a model prompt. The calling application must make
any limited Chinese-to-English style mapping explicit, preserve unrecognized text, and must not
claim general translation or Chinese language understanding. Latin-script language identification
is not performed here; callers must supply English candidates. Unknown tokens are rejected.

The engine applies EXIF orientation, converts embedded ICC profiles to sRGB (rejecting invalid
profiles), then uses the checkpoint's actual processor: RGB, bicubic resize to 224×224, rescale 1/255,
mean/std `[0.5, 0.5, 0.5]`. This is not a full-resolution color or skin analysis. The original image
object is not edited. Text uses the actual SentencePiece tokenizer, including EOS and padding to
64 tokens. More than 64 tokens is an explicit error; no successful result hides truncation.

`score_kind` is **raw_logit**:

```text
logit = cosine(normalized_image_embedding, normalized_text_embedding)
        * exp(checkpoint.logit_scale) + checkpoint.logit_bias
```

The model's pairwise sigmoid is monotonic with this logit, so sorting gives the same order.
No softmax is applied across candidates and no score is described as style accuracy, a calibrated
probability, photographic quality or an instruction to change camera settings. Content, subject,
background, framing and prompt wording can dominate color/style. A top candidate is only the closer
description among the supplied candidates; the true description need not be in that list. Synthetic
warm/cool/desaturated images verify real execution, not style classification accuracy.

## Local verification record (2026-12-06)

The prepared snapshot passed checksum verification (815,871,927 bytes including auxiliaries).
The opt-in test above passed all 12 tests, including one real inference test and 11 isolated
contract/boundary tests. Runtime: Windows, Python 3.11.9, torch 2.9.1+cu128, Transformers 4.57.3,
explicit `device=cpu`, 4 CPU threads. The real test disables HF networking and blocks socket
connections. Cold loading plus validation took 4.697 seconds; three synthetic inputs took
0.535, 0.395 and 0.403 seconds respectively on this development machine. These are not server
or iPhone performance guarantees.

| Synthetic input | Top candidate / raw logit | Meaning |
| --- | --- | --- |
| Warm color overlay | low_saturation / -4.500707 | Did **not** identify the intended warm label as top |
| Cool color overlay | cool / -4.969090 | Successful real ranking output, not a validated accuracy sample |
| Desaturated | low_saturation / -6.280265 | Successful real ranking output, not a validated accuracy sample |

The warm sample's `warm` logit was -9.509865. This deliberately retained counterexample shows why
the interface must describe candidate matching rather than claim accurate photographic style
classification. Real tokenizer checks also rejected Han prompts and a 101-token prompt without
inference or truncation. No personal photographs were used.

The model does not edit/restore images, transfer a style, generate a LUT, select safe camera tokens,
or interpret arbitrary photographic requests. The existing physical measurements and permitted
camera-value validation remain separate. Original photos are not needed for synthetic verification.

The [john-rocky CoreML example](https://github.com/john-rocky/CoreML-Models/tree/master/sample_apps/SigLIPDemo)
is an integration reference only. Its demo uses greedy vocabulary matching (not the original Unigram
algorithm), skips unknown characters, and softmaxes labels. Those parts are not reused. The current
FP16 `siglip-v2` release is two large models (357 MiB zipped); README/old comments still mention INT8.
Its published iOS17 conversion and CPU-only demo do not establish ANE performance or numeric parity
for this application.
