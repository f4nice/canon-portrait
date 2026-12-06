FROM python:3.11-slim

ARG VCS_REF=unknown
LABEL org.opencontainers.image.title="Yi Photography Style Service" \
      org.opencontainers.image.revision="${VCS_REF}"

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    STYLE_DEVICE=cpu \
    STYLE_TORCH_THREADS=4 \
    OMP_NUM_THREADS=4 \
    MKL_NUM_THREADS=4 \
    STYLE_LISTEN_HOST=127.0.0.1 \
    STYLE_PORT=8766 \
    IRODORI_ROOT=/app/.runtime/vendor/irodori \
    CLIPTONE_ROOT=/app/.runtime/vendor/cliptone \
    CLIPTONE_MODEL_ROOT=/app/.runtime/models/cliptone \
    SIGLIP_MODEL_ROOT=/app/.runtime/models/siglip \
    HF_HOME=/tmp/huggingface \
    HF_HUB_OFFLINE=1 \
    TRANSFORMERS_OFFLINE=1 \
    HF_HUB_DISABLE_TELEMETRY=1

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates git libgomp1 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 style \
    && useradd --uid 10001 --gid 10001 --create-home --shell /usr/sbin/nologin style

WORKDIR /app
COPY Services/style_service/requirements.txt /tmp/style-requirements.txt
# Install the official CPU wheels first. Existing +cpu versions satisfy the
# matching public version pins in requirements; the final assertion catches an
# accidental CUDA replacement rather than producing a misleading CPU image.
RUN python -m pip install torch==2.9.1 torchvision==0.24.1 --index-url https://download.pytorch.org/whl/cpu \
    && python -m pip install -r /tmp/style-requirements.txt \
    && python -m pip check \
    && python -c "import torch,torchvision; assert torch.version.cuda is None; assert torch.__version__.split('+')[0]=='2.9.1'; assert torchvision.__version__.split('+')[0]=='0.24.1'" \
    && rm /tmp/style-requirements.txt

# Explicit source allowlist. Never COPY the repository root, .runtime, a venv,
# .env files, images, credentials, or a prepared model into the image.
COPY Services/style_service/__init__.py Services/style_service/server.py Services/style_service/prompts.py /app/Services/style_service/
COPY Services/style_service/engines/*.py /app/Services/style_service/engines/
COPY Services/style_service/tools/*.py /app/Services/style_service/tools/
COPY Services/style_service/tests/*.py /app/Services/style_service/tests/
COPY Services/style_service/THIRD_PARTY/*.md /app/Services/style_service/THIRD_PARTY/
RUN mkdir -p /app/.runtime && chown 10001:10001 /app/.runtime

USER 10001:10001
EXPOSE 8766
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD python -c "import os,pathlib,urllib.request; p=os.environ.get('STYLE_API_TOKEN_FILE',''); t=pathlib.Path(p).read_text().strip() if p else ''; h={'Authorization':'Bearer '+t} if t else {}; r=urllib.request.urlopen(urllib.request.Request('http://127.0.0.1:8766/health',headers=h),timeout=5); assert r.status==200"
CMD ["python", "-m", "Services.style_service.server"]
