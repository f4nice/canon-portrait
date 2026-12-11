# CLIPtone private prototype integration

The engine runs the released CLIPtone text adaptor and AiLUT network. It does not
substitute preset filters when weights, dependencies or inference fail.

## Sources and license evidence

Reviewed on 2026-12-06:

- CLIPtone official repository, pinned at
  [`128a4ef5032df9b7ad81eb4411f7ca874caba76a`](https://github.com/hmin970922/CLIPtone/tree/128a4ef5032df9b7ad81eb4411f7ca874caba76a).
  The current tree has no LICENSE file. Root `setup.py` and the AiLUT extension's
  setup metadata say Apache License 2.0. However, root setup.py still identifies
  the package as `mmedit` and links OpenMMLab, so that template is not treated as
  conclusive authorization for CLIPtone's new adaptor or released weights.
- The official [text adaptor download](https://drive.google.com/file/d/171NTXGgme8AmSJJyy1F4hEE3OnRBQuql/view)
  is linked from CLIPtone's README as `pretrained.pth`. No separate weight license
  or author-provided digest was found. Downloadability is not a commercial grant.
- [AdaInt](https://github.com/ImCharlesY/AdaInt) has an actual Apache-2.0 LICENSE.
  The backbone is `pretrained/AiLUT-FiveK-sRGB.pth`, pinned to AdaInt revision
  `5678851339dff90becb09c3dec41e7214207ccbc` (2,486,206 bytes at inspection).
- [OpenAI CLIP](https://github.com/openai/CLIP) uses the MIT license. Use the RN50
  model, not SigLIP or another embedding model: the released adaptor is trained
  against RN50's text feature space. The official RN50 file is 255,827,503 bytes
  and has SHA256 `afeb0e10f9e5a86da6080e35cf09123aca3b358a0c3e3b6c78a7b63bc04b6762`.
- CLIP's [model card](https://github.com/openai/CLIP/blob/main/model-card.md)
  documents English-only language evaluation and recommends task-specific
  validation. The CLIPtone project's website has a CC-BY-SA declaration for the
  website; this is not used as a model-weight license.

This integration is for private prototype evaluation. Do not bundle unknown
weights in the iPhone app, publish the adaptor weights, or claim commercial
authorization. Clarify CLIPtone source/weight permissions with the authors before
distribution. No author contact was sent by this implementation task.

## Preparation and runtime

Source and weights remain outside Git under `.runtime/vendor/cliptone` and
`.runtime/models/cliptone`. Overrides: `CLIPTONE_ROOT`, `CLIPTONE_MODEL_ROOT`.
The preparation tool downloads only publicly shared official artifacts and uses
no browser session or saved gdown cookies. Runtime requests never download.

From the repository root, using its dedicated environment:

```powershell
.runtime/venv/Scripts/python.exe Services/style_service/tools/prepare_cliptone.py --download
$env:STYLE_DEVICE = 'cpu'
$env:CLIPTONE_RUN_MODEL_TEST = '1'
.runtime/venv/Scripts/python.exe -m unittest Services.style_service.tests.test_cliptone -v
```

Preparation emits a manifest containing revision, file sizes and SHA256 values.
RN50's digest is verified against OpenAI's published model URL. Other weight
digests are locally recorded after the official download; they are not presented
as independent author signatures. The observed file fingerprints are pinned in
the engine and preparation tool for reproducibility across machines. Existing manifest hash mismatches fail rather
than silently replacing a file. The engine checks hashes before model loading
and loads state dictionaries with `map_location="cpu"`, `weights_only=True`, and
strict key matching. It then moves all inference tensors to the requested device.
Neural-network source hashes are also pinned in the adapter itself, normalized
only for CRLF/LF line endings. Runtime inference does not require Git; the
preparation tool verifies the actual checkout revision before recording artifacts.
The pinned source is loaded with only its native-operator import replaced in the
parsed module, so this adapter neither edits vendor source nor changes the
process-wide `ailut` module registration.

Minimal inference dependencies are torch, torchvision, Pillow, NumPy and OpenAI
CLIP (ftfy, regex, tqdm and packaging). gdown is needed only for explicit public
Drive preparation. There is no need to install the upstream training suite
`mmcv-full`, lmdb, tensorboard, scikit-image or the obsolete Linux CUDA wheel.
The tested dependency versions and real-weight results must be recorded with the
validation artifacts; a source-only review is not a successful inference test.

## CPU/CUDA operator and semantics

Upstream setup.py unconditionally builds a CUDA extension and its prebuilt wheel
targets CPython 3.7/Linux. Although native source includes a CPU forward kernel,
that installation path does not provide a CPU-only Windows/Mac build. Its
non-CUDA branch is also not a valid MPS backend.

This engine preserves both trained networks and replaces only AiLUT's native
interpolator with float32 PyTorch operations. The implementation follows upstream
`ailut_transform_cpu.cpp`: lower_bound minus one; per-channel nonuniform vertices;
R-fastest LUT indexing; eight trilinear weights; denominator offset 1e-10. Tests
compare it to an independent scalar transcription with nonuniform random LUTs,
exact vertices, boundary pixels and channel permutations. CPU is the default.
`STYLE_DEVICE=cuda` or `cuda:N` is explicit; unavailable devices fail. MPS is not
claimed to work and is rejected.

The public API `strength` is an image-space blend with the input: 0 preserves its
pixels, 1 uses the complete learned result. Internal text-adaptor intensity stays
at 1.0. In the original model, adaptor intensity 0 still applies baseline AiLUT
enhancement and must not be labelled as the original. The app/service retains
the real original separately.

`prompt` must be the actual English target. Chinese/Han text is rejected rather
than silently passed as English. A parent mapping or translation layer must
retain the original Chinese, the effective English and translation provenance.
The source text is `Normal photo.`; a zero text direction is explicitly rejected.
Reference images are unsupported by this engine and are explicitly reported as
unused. Output preserves oriented dimensions and is sRGB. The caller encodes
the returned RGB PIL image as JPEG and keeps the returned operations/metadata.

## Validation scope

Unit checks cover the mathematical operator and the no-download/invalid-input
contract. Real-model validation is opt-in via `CLIPTONE_RUN_MODEL_TEST=1` and must
use the three actual checkpoints. It checks opposite text targets on a synthetic
color image, finite output, preserved input pixels, strength-zero behavior,
explicit reference non-use, and zero-direction rejection. Optional
`CLIPTONE_TEST_OUTPUT_DIR` saves only generated synthetic fixtures/results.
These checks do not establish portrait quality, arbitrary Chinese understanding,
iPhone performance, MPS compatibility, commercial rights or hardware acceptance.

### Recorded local result — 2026-12-06

All 8 tests passed, including the opt-in real-checkpoint test. The operator tests
use an independent scalar reference; the real test uses the actual downloaded
RN50, text-adaptor and AiLUT files and opposite English tone targets. The
synthetic source image remained unchanged, strength 0 preserved input pixels,
and Chinese/zero-direction inputs were explicitly rejected. No private image
was used. Generated images and JSON evidence are in the ignored
`.runtime/models/cliptone/validation` directory.

Dependencies: Python 3.11; torch 2.9.1+cu128, torchvision 0.24.1+cu128, Pillow
12.0.0, NumPy 2.3.5, official OpenAI CLIP 1.0 (source revision
`d05afc436d78f1c48dc0dbf8e5980a9d471f35f6`), gdown 5.2.0. Inference actually used
CPU with 4 torch threads, not CUDA.

| Synthetic input | Observed wall time |
| --- | --- |
| 1024 × 683, first request including weights/hash validation/load | 3.8081 s |
| 1024 × 683, loaded model and a second target | 0.1560 s |
| 2000 × 1333, loaded model | 0.3247 s |

Peak Windows working set was 1638.84 MiB. These are measurements on the Windows
research host, with concurrent development work, not a benchmark or memory
guarantee for the planned Linux VM. Portrait quality, other image types and
server capacity still need separate acceptance.

Observed official-download fingerprints (reproducibility pins):

| Artifact | Bytes | SHA256 |
| --- | ---: | --- |
| AiLUT-FiveK-sRGB.pth | 2486206 | `bca51f280f148b1edaa71a863e6f57a78668162e2cc35fcd93b5a8c1ed81eacf` |
| RN50.pt | 255827503 | `afeb0e10f9e5a86da6080e35cf09123aca3b358a0c3e3b6c78a7b63bc04b6762` |
| pretrained.pth | 212021709 | `371cac331196434613f5c2472bd0583a4b97fe92ddf0ae5afeaca9eb731ef1d1` |
