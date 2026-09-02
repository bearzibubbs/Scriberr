# Multi-stage build for Scriberr: builds React UI and Go server, then
# ships a slim runtime with Python, uv, and ffmpeg for WhisperX/yt-dlp.

########################
# UI build stage
########################
FROM node:20-alpine AS ui-builder
WORKDIR /web

# Install deps and build web/frontend
COPY web/frontend/package*.json ./frontend/
RUN cd frontend \
  && npm ci

COPY web/frontend ./frontend
RUN cd frontend \
  && npm run build


########################
# Go build stage
########################
FROM golang:1.24-bookworm AS go-builder
WORKDIR /src

# Pre-cache modules
COPY go.mod go.sum ./
RUN go mod download

# Copy source
COPY . .

# Copy built UI into embed path
RUN rm -rf internal/web/dist && mkdir -p internal/web
COPY --from=ui-builder /web/frontend/dist internal/web/dist

# Build binary (arch matches builder platform)
RUN CGO_ENABLED=0 \
  go build -o /out/scriberr cmd/server/main.go

# Build CLI binaries (cross-platform)
RUN mkdir -p /out/bin/cli \
  && GOOS=linux GOARCH=amd64 go build -o /out/bin/cli/scriberr-linux-amd64 ./cmd/scriberr-cli \
  && GOOS=darwin GOARCH=amd64 go build -o /out/bin/cli/scriberr-darwin-amd64 ./cmd/scriberr-cli \
  && GOOS=darwin GOARCH=arm64 go build -o /out/bin/cli/scriberr-darwin-arm64 ./cmd/scriberr-cli \
  && GOOS=windows GOARCH=amd64 go build -o /out/bin/cli/scriberr-windows-amd64.exe ./cmd/scriberr-cli


########################
# Runtime stage
########################
FROM python:3.11-slim AS runtime

ENV PYTHONUNBUFFERED=1 \
  HOST=0.0.0.0 \
  PORT=8080 \
  DATABASE_PATH=/app/data/scriberr.db \
  UPLOAD_DIR=/app/data/uploads \
  WHISPERX_ENV=/app/whisperx-env \
  UV_PYTHON_INSTALL_DIR=/app/whisperx-env/uv-python \
  APP_ENV=production \
  PUID=1000 \
  PGID=1000

WORKDIR /app

# System deps: curl for uv install, ca-certs, ffmpeg for yt-dlp, git for git+ installs, gosu for user switching
# Build tools: gcc, g++, make for compiling Python C extensions (needed for NeMo dependencies like texterrors)
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  curl ca-certificates ffmpeg git gosu \
  build-essential gcc g++ make python3-dev unzip\
  && rm -rf /var/lib/apt/lists/*

# Install uv (fast Python package manager) directly to system PATH
RUN curl -LsSf https://astral.sh/uv/install.sh | sh \
  && cp /root/.local/bin/uv /usr/local/bin/uv \
  && chmod 755 /usr/local/bin/uv \
  && uv --version

# Install yt-dlp standalone binary
RUN curl -L https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp -o /usr/local/bin/yt-dlp \
  && chmod a+rx /usr/local/bin/yt-dlp \
  && yt-dlp --version

# Install Deno (JavaScript runtime required for yt-dlp YouTube downloads)
# YouTube now requires JS execution for video cipher decryption
# See: https://github.com/yt-dlp/yt-dlp/issues/14404
RUN curl -fsSL https://deno.land/install.sh | sh \
  && cp /root/.deno/bin/deno /usr/local/bin/deno \
  && chmod 755 /usr/local/bin/deno \
  && deno --version

# Create default user (will be modified at runtime if needed)
RUN groupadd -g 1000 appuser \
  && useradd -m -u 1000 -g 1000 appuser \
  && mkdir -p /app/data/uploads /app/data/transcripts \
  && chown -R appuser:appuser /app

########################
# Bake WhisperX + PyAnnote Python environments at BUILD time.
#
# At runtime, WhisperXAdapter/PyAnnoteAdapter.PrepareEnvironment() blocks HTTP
# startup on `uv sync --all-extras --dev --native-tls`, which is a multi-GB
# download (torch/ctranslate2/nvidia wheels) that can hang indefinitely on
# CPU-only nodes. Reproducing that exact setup here means CheckEnvironmentReady
# (`uv run --native-tls --project <env> python -c "<import>"`) passes
# immediately at container start and PrepareEnvironment is skipped entirely.
# Mirrors internal/transcription/adapters/whisperx_adapter.go (cloneWhisperX,
# updateWhisperXDependencies, uvSyncWhisperX) and pyannote_adapter.go
# (setupPyAnnoteEnvironment) exactly.
########################

# WhisperX: clone pinned upstream, apply the same pyproject.toml patches the
# adapter applies at runtime, then sync. This cluster has no GPU, so the
# "pytorch" index is repointed at PyTorch's CPU wheel host instead of a CUDA
# host — that alone keeps every marker branch (torch/torchaudio/triton) on
# CPU-only wheels and drops the ~2.5GB of nvidia-cuda/cudnn/cublas deps that
# only ship with the CUDA-tagged torch wheel.
RUN mkdir -p ${WHISPERX_ENV} \
  && git clone https://github.com/m-bain/WhisperX.git ${WHISPERX_ENV}/WhisperX \
  && sed -i 's/ctranslate2<4.5.0/ctranslate2==4.6.0/' ${WHISPERX_ENV}/WhisperX/pyproject.toml \
  && sed -i 's|https://download.pytorch.org/whl/cu128|https://download.pytorch.org/whl/cpu|' ${WHISPERX_ENV}/WhisperX/pyproject.toml \
  && grep -q 'yt-dlp' ${WHISPERX_ENV}/WhisperX/pyproject.toml \
  || sed -i 's/"transformers>=4.48.0",/"transformers>=4.48.0",\n    "yt-dlp[default]",/' ${WHISPERX_ENV}/WhisperX/pyproject.toml

# The comment above is wrong about "that alone": repointing the "pytorch"
# index only fixes torch/torchaudio/triton, which upstream's own
# [tool.uv.sources] maps to that index. torchvision is NOT listed there at
# all, so it silently resolved from plain PyPI -- a build compiled against a
# different libtorch than the CPU-wheel torch/torchaudio above. That ABI
# mismatch is exactly `RuntimeError: operator torchvision::nms does not
# exist` / `Could not import module 'Wav2Vec2ForCTC'` at transcription time,
# and it doesn't fail the `import whisperx` sanity check below (which never
# calls the op), so a broken bake looks permanently fine at build time.
# Pin torchvision to the same (CPU) index as torchaudio.
RUN python3 - <<'PYEOF'
import sys

path = "/app/whisperx-env/WhisperX/pyproject.toml"
with open(path) as f:
    content = f.read()

old = '''torchaudio = [
  { index = "pytorch-cpu", marker = "sys_platform == 'darwin'" },
  { index = "pytorch-cpu", marker = "platform_machine != 'x86_64' and platform_machine != 'AMD64' and sys_platform != 'darwin'" },
  { index = "pytorch", marker = "(platform_machine == 'x86_64' or platform_machine == 'AMD64') and sys_platform != 'darwin'" },
]'''

new = old + '''
torchvision = [
  { index = "pytorch-cpu", marker = "sys_platform == 'darwin'" },
  { index = "pytorch-cpu", marker = "platform_machine != 'x86_64' and platform_machine != 'AMD64' and sys_platform != 'darwin'" },
  { index = "pytorch", marker = "(platform_machine == 'x86_64' or platform_machine == 'AMD64') and sys_platform != 'darwin'" },
]'''

if old not in content:
    sys.exit(
        "torchaudio [tool.uv.sources] block not found verbatim -- "
        "upstream WhisperX pyproject.toml format changed, update this patch"
    )

with open(path, "w") as f:
    f.write(content.replace(old, new))
PYEOF

RUN cd ${WHISPERX_ENV}/WhisperX \
  && uv sync --all-extras --dev --native-tls \
  && uv run --native-tls --project ${WHISPERX_ENV}/WhisperX python -c "import whisperx"

# PyAnnote: same pyproject.toml the adapter writes at runtime, then sync.
# "pytorch" index repointed at the CPU wheel host for the same no-GPU reason
# as the WhisperX bake above.
RUN mkdir -p ${WHISPERX_ENV}/pyannote \
  && cat > ${WHISPERX_ENV}/pyannote/pyproject.toml <<'PYPROJECT_EOF'
[project]
name = "pyannote-diarization"
version = "0.1.0"
description = "Audio diarization using PyAnnote"
requires-python = ">=3.10"
dependencies = [
    "torch>=2.5.0",
    "torchaudio>=2.5.0",
    "huggingface-hub>=0.28.1",
    "pyannote.audio==4.0.2"
]

[tool.uv.sources]
torch = [
    { index = "pytorch-cpu", marker = "sys_platform == 'darwin'" },
    { index = "pytorch-cpu", marker = "platform_machine != 'x86_64' and sys_platform != 'darwin'" },
    { index = "pytorch", marker = "platform_machine == 'x86_64' and sys_platform == 'linux'" },
]
torchaudio = [
    { index = "pytorch-cpu", marker = "sys_platform == 'darwin'" },
    { index = "pytorch-cpu", marker = "platform_machine != 'x86_64' and sys_platform != 'darwin'" },
    { index = "pytorch", marker = "platform_machine == 'x86_64' and sys_platform == 'linux'" },
]

[[tool.uv.index]]
name = "pytorch"
url = "https://download.pytorch.org/whl/cpu"
explicit = true

[[tool.uv.index]]
name = "pytorch-cpu"
url = "https://download.pytorch.org/whl/cpu"
explicit = true
PYPROJECT_EOF

RUN cd ${WHISPERX_ENV}/pyannote \
  && uv sync --native-tls \
  && uv run --native-tls --project ${WHISPERX_ENV}/pyannote python -c "from pyannote.audio import Pipeline"

# Env is baked as root; hand ownership to appuser (runtime entrypoint only
# re-chowns /app/whisperx-env when it starts as root, so this must be right).
RUN chown -R appuser:appuser ${WHISPERX_ENV}

# Copy binary and entrypoint script
COPY --from=go-builder /out/scriberr /app/scriberr
COPY --from=go-builder /out/bin/cli /app/bin/cli
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh

# Make entrypoint script executable and set up basic permissions
RUN chmod +x /usr/local/bin/docker-entrypoint.sh \
  && chown appuser:appuser /app/scriberr

# Expose port and declare volume for persistence
EXPOSE 8080
VOLUME ["/app/data"]

# Start as root to allow user ID changes, entrypoint script will switch users
# Verify uv is available
RUN uv --version

# Use entrypoint script that handles user switching and permissions
ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["/app/scriberr"]
