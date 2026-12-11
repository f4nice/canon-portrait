# Irodori attribution and integration boundary

Upstream: <https://github.com/kyleyhw/image_editing>

Pinned revision: `cd35ad2bb4d79df0c9cff05f0aeabe6a9b127c39` (v0.4.3).

The adapter loads `photostyle/pipeline.py` from an external runtime checkout. Its
SHA-256 after CRLF-to-LF normalization is
`3cd5a27fcc3e74d388e82a07219fe7aad6c89a077d49fb45b345ad78563a58bf`.
Loading refuses any other source. It imports this file directly, not the upstream
`Engine`, `studio.server`, trained style packs or automatic-correction models.
`status()` performs a real synthetic pipeline render before reporting available.

The optional reference matcher adapts `studio/web/src/lib/studio.svelte.js`,
lines 503–545 (`stats` and `matchTo`): global Oklab statistics and two passes of
coordinate bisection on exposure, contrast, temperature, tint and saturation.
The Python adaptation samples at a maximum edge of 96 pixels, rejects a fit that
worsens the initial statistics, then limits the resulting parameters and scales
them by the selected strength. It preserves source geometry. It is not a learned
style classifier, semantic reference-image model or face editor.

The five preset parameter dictionaries and limited Chinese/English keyword
rules belong to this adapter. They are not upstream learned styles. Unsupported
or ambiguous instructions are reported. No language-model API, paid API or
pretrained weight is used. Once torch, NumPy, Pillow and the pinned source are
installed, this path runs locally on CPU without network access on Windows or
Linux. The caller normalizes image orientation/colour and limits image size.

## Runtime setup

The default checkout is `.runtime/vendor/irodori` relative to the repository root;
set `IRODORI_ROOT` to another pinned checkout on deployment. Keep this checkout,
virtual environments and weights outside source control.

```bash
git clone --filter=blob:none --no-checkout https://github.com/kyleyhw/image_editing.git .runtime/vendor/irodori
git -C .runtime/vendor/irodori sparse-checkout set --no-cone /photostyle/pipeline.py /LICENSE
git -C .runtime/vendor/irodori checkout --detach cd35ad2bb4d79df0c9cff05f0aeabe6a9b127c39
```

CPU installations need compatible `torch`, `numpy` and `Pillow` packages. No CUDA
device is required. Do not execute the full upstream dependency/model setup just
to use this adapter. In particular, the upstream server's `Engine()` instantiates
an ImageNet ResNet-18 and can implicitly download its weights.

Upstream datasets and models have separate terms. FiveK/PPR10K-derived models
are described upstream as research/personal use. This integration does not load,
copy or distribute them; their presence in an upstream tree does not make them
MIT-licensed assets. The sparse checkout excludes `photostyle/models/*.pt`.

## MIT license

Copyright (c) 2026 Kyle Wong

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
