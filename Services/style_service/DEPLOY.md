# 易摄影风格服务：Linux CPU 部署

此文件是部署操作说明，不代表镜像已构建或服务器已验收。正式开发和提交在
主线程指定的服务器工作目录完成；不要用 reset/clean 删除尚未提交的迁入改动。
本机 CUDA venv、研究图片、私照、令牌和 `.runtime` 不进入镜像或 Git。

## 运行布局

- 基础镜像 `python:3.11-slim`；先从[官方 CPU index](https://pytorch.org/get-started/previous-versions/)
  安装 torch 2.9.1 / torchvision 0.24.1，再安装固定 requirements。构建会断言没有 CUDA 构建。
- 工作目录 `/app`，以 `python -m Services.style_service.server` 启动，UID/GID 为 10001。
- 三引擎共用 named volume `/app/.runtime`。源码在 `vendor/irodori`、`vendor/cliptone`，
  权重在 `models/cliptone`、`models/siglip`；全部通过相应 ROOT 环境变量显式指定。
- `prepare` 可写模型卷；`style` 和隔离网络的 `verify` 只读挂载。CPU/OMP/MKL/torch 线程均设 4；
  主服务限 4 CPU、12 GiB，给 16 GiB VM 留出系统余量。实际时延和内存仍须在 VM 量测。
- Irodori 仅固定参数管线及 MIT LICENSE，不下载其训练模型；SigLIP 固定 safetensors 快照；
  CLIPtone 使用三份真实权重。CLIPtone 适配器权重授权尚未明确，仅用于当前私有研究原型，
  不随镜像或仓库发布，不宣称已有商业授权。

## 配置与构建

以下命令在已迁入、核对并由主线程提交的服务器仓库根执行。需要已安装 Docker Engine
和 Compose v2。先检查根 `.dockerignore` 排除了 `.runtime/`、`.git/`、真实 `.env`、缓存和图片；
Dockerfile 使用源代码白名单 COPY，不复制工作树其余内容。

```bash
cp -n Services/style_service/.env.example Services/style_service/.env
```

编辑 `.env` 中的部署占位值。令牌是独立文件，绝不放在 `.env`、Git、Docker ARG、命令参数或聊天。
首次可由服务器管理员生成，不输出内容；已有文件会因 O_EXCL 拒绝覆盖：

```bash
sudo install -d -m 700 /etc/yi-photography
sudo python3 - <<'PY'
import os, secrets
path = '/etc/yi-photography/style-api-token'
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
with os.fdopen(fd, 'w') as stream:
    stream.write(secrets.token_urlsafe(48) + '\n')
os.chown(path, 10001, 10001)
PY
```

`.env` 的 `STYLE_API_TOKEN_FILE` 只填这个私有文件的绝对路径。Compose 文件型 secret 是
bind mount，不能依赖 uid/gid 字段替你修正宿主权限；文件需能被容器 UID 10001 读取。
参见 [Docker Compose secrets](https://docs.docker.com/compose/how-tos/use-secrets/)。

```bash
export STYLE_VCS_REF="$(git rev-parse HEAD)"
export STYLE_IMAGE_TAG="$(git rev-parse --short=12 HEAD)"
docker compose --env-file Services/style_service/.env -f Services/style_service/compose.yaml build --pull style
```

构建记录需保留完整 commit、image ID 和后续模型清单。镜像 tag 使用不可混淆的提交号；
不要把含未提交变更的镜像标记成该 commit 的干净构建。

## 显式准备、离线核验与启动

首次准备会访问官方 GitHub、Google Drive 和 Hugging Face；不会使用用户登录、浏览器 cookies
或私照。已有异常工件不会当成功，Irodori 已存在但不完整的目录也不会自动 reset 或删除。

```bash
docker compose --env-file Services/style_service/.env -f Services/style_service/compose.yaml --profile setup run --rm --no-deps prepare
docker compose --env-file Services/style_service/.env -f Services/style_service/compose.yaml --profile setup run --rm --no-deps verify
docker compose --env-file Services/style_service/.env -f Services/style_service/compose.yaml up -d --no-build style
docker compose --env-file Services/style_service/.env -f Services/style_service/compose.yaml ps
```

`verify` 使用 `network_mode: none`；准备脚本 `--verify-only` 只读本地 hash/manifest，不运行 Git、
下载器或模型初始化。退出 0 且三引擎都 VERIFIED 才能继续；资产就绪不等于真实推理验收。
运行时不隐式联网补模型。升级模型 pin 时使用新的 `STYLE_RUNTIME_VOLUME` 并重新准备，保留旧卷。

宿主默认只发布 `127.0.0.1:8766`。容器为端口转发监听 0.0.0.0，因而 Compose 模式始终要求
有效 token 文件；裸 Python CLI 没有 token 时只能监听 loopback。需要 iPhone 访问时，先由用户
确认受信 LAN 接口，再在 `.env` 设置 `STYLE_BIND_ADDRESS`。远程访问必须带 token。外网访问
应走 HTTPS 反向代理；本部署文件不会修改公网端口、路由或防火墙。

## 健康、版本与真实合成图端到端验收

以下命令在容器内读取已挂载令牌，不把它放进命令参数，也不打印响应中的图像正文。
健康只证明 HTTP 服务在运行；capabilities 及合成图处理才覆盖模型加载和真实请求路径。

```bash
docker compose --env-file Services/style_service/.env -f Services/style_service/compose.yaml exec -T style python - <<'PY'
import base64, io, json, os
from pathlib import Path
import httpx
from PIL import Image
token = Path(os.environ['STYLE_API_TOKEN_FILE']).read_text().strip()
headers = {'Authorization': 'Bearer ' + token}
with httpx.Client(base_url='http://127.0.0.1:8766', headers=headers, timeout=180) as client:
    health = client.get('/health'); health.raise_for_status()
    caps = client.get('/v1/capabilities'); caps.raise_for_status()
    assert all(row['available'] for row in caps.json()['engines'])
    image = Image.new('RGB', (64, 48))
    image.putdata([(40 + x * 3, 50 + y * 3, 170 - x * 2) for y in range(48) for x in range(64)])
    data = io.BytesIO(); image.save(data, format='JPEG', quality=95)
    response = client.post('/v1/process', json={
        'request_id': 'server-synthetic-smoke-01',
        'image_base64': base64.b64encode(data.getvalue()).decode('ascii'),
        'engines': ['irodori', 'cliptone', 'siglip'], 'preset': 'warm',
        'instruction': '暖调，低饱和', 'strength': 0.7})
    response.raise_for_status(); rows = response.json()['results']
    assert len(rows) == 3 and all(row['status'] == 'ready' for row in rows)
    for row in rows:
        if row['engine'] == 'siglip':
            assert row['rankings'] and row['score_kind'] == 'raw_logit'
        else:
            with Image.open(io.BytesIO(base64.b64decode(row['image_base64']))) as result:
                assert result.format == 'JPEG' and result.size == (64, 48)
        if row['engine'] == 'cliptone':
            assert row['metadata']['model_inference'] is True
        if row['engine'] == 'irodori':
            assert row['metadata']['model_used'] is False
    print(json.dumps({'health': health.json(), 'engines': [
        {'id': row['engine'], 'status': row['status'], 'revision': row['revision'],
         'elapsed_ms': row['elapsed_ms']} for row in rows]}, ensure_ascii=True))
PY
```

核对代码版本和 CPU 构建，不读取或输出令牌：

```bash
docker image inspect "yi-photography-style:${STYLE_IMAGE_TAG}" --format '{{.Id}} {{index .Config.Labels "org.opencontainers.image.revision"}}'
docker compose --env-file Services/style_service/.env -f Services/style_service/compose.yaml exec -T style python -c "import torch,torchvision; print(torch.__version__,torchvision.__version__,torch.version.cuda,torch.get_num_threads()); assert torch.version.cuda is None"
```

再由主线程记录该 VM 的真实时延、内存与失败行为。合成图通过不证明真实人像质量、任意中文理解、
相机兼容性或 iPhone 联机已验收；Irodori 参数管线、CLIPtone 模型调色和 SigLIP 候选排序需分别说明。

## 回滚

升级前记录当前 image ID/tag、代码 commit 和 `STYLE_RUNTIME_VOLUME`，保留旧镜像及模型卷。
若新模型 pin 不兼容旧清单，不要覆盖旧卷。回滚时将 `.env` 恢复到已记录的旧镜像 tag 和旧卷名，
先用旧镜像运行隔离网络的 `verify`，再执行：

```bash
docker compose --env-file Services/style_service/.env -f Services/style_service/compose.yaml up -d --no-build style
```

重复健康、capabilities、合成图和镜像 label 核验。不要运行 `down -v` 或清理旧卷；代码回滚不等于
模型资产回滚，只有实际核验通过后才记录恢复成功。
