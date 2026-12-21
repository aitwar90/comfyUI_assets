# syntax=docker/dockerfile:1.7
# ComfyUI 0.49.3 / Ubuntu 24.04 / ROCm 7.2.4 / Radeon RX 7800 XT (gfx1101)
#
# Build arguments:
#   COMFYUI_REF=v0.49.3
#   INSTALL_LLAMA_CPP=1       - build llama-cpp-python with HIP
#   INSTALL_BITSANDBYTES=1    - install the ROCm-capable PyPI wheel
#   INSTALL_CUPY=1            - build CuPy for ROCm/gfx1101 (requires rocfft/hipfft below)
#   INSTALL_UNSLOTH=0         - optional; installs Unsloth without allowing it to replace PyTorch

FROM rocm/dev-ubuntu-24.04:7.2.4

ARG DEBIAN_FRONTEND=noninteractive
ARG COMFYUI_REF=v0.49.3
ARG INSTALL_LLAMA_CPP=1
ARG INSTALL_BITSANDBYTES=1
ARG INSTALL_CUPY=1
ARG INSTALL_UNSLOTH=0

# ROCm is native to gfx1101 here. Do not force CUDA detection or spoof the GPU arch.
ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    MAX_JOBS=4 \
    PYTORCH_ROCM_ARCH=gfx1101 \
    AMDGPU_TARGETS=gfx1101 \
    GPU_TARGETS=gfx1101 \
    ROCM_PATH=/opt/rocm \
    ROCM_HOME=/opt/rocm \
    HIP_PATH=/opt/rocm \
    MIOPEN_FIND_MODE=2 \
    PYTORCH_TUNABLEOP_ENABLED=1

ENV PATH="/opt/rocm/bin:/opt/rocm/llvm/bin:${PATH}" \
    C_INCLUDE_PATH="/opt/rocm/include" \
    CPLUS_INCLUDE_PATH="/opt/rocm/include" \
    LIBRARY_PATH="/opt/rocm/lib:/opt/rocm/lib64" \
    LD_LIBRARY_PATH="/opt/rocm/lib:/opt/rocm/lib64:/opt/rocm-7.2.4/lib"

# -----------------------------------------------------------------------------
# System packages
# -----------------------------------------------------------------------------
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    git \
    wget \
    pkg-config \
    ninja-build \
    build-essential \
    cmake \
    gfortran \
    python3 \
    python3-dev \
    python3-pip \
    python3-venv \
    ffmpeg \
    espeak-ng \
    fluidsynth \
    fluid-soundfont-gm \
    libssl-dev \
    libffi-dev \
    zlib1g-dev \
    libopenblas-dev \
    libatlas-base-dev \
    libblas-dev \
    liblapack-dev \
    libsndfile1 \
    libasound2-dev \
    libglib2.0-0 \
    libdrm-dev \
    libgl1 \
    libgl1-mesa-dev \
    libglx-mesa0 \
    libegl1 \
    libgles2 \
    libx11-6 \
    libxrender1 \
    libxext6 \
    libsm6 \
    libgomp1 \
    libstdc++6 \
    libtbb-dev \
    libcgal-dev \
    libassimp-dev \
    assimp-utils \
    rocm-dev \
    rocthrust-dev \
    rocprim-dev \
    hipcub-dev \
    hipblas-dev \
    rocblas-dev \
    hipsparse-dev \
    rocsparse-dev \
    hipsolver-dev \
    rocsolver-dev \
    hipblaslt-dev \
    hiprand-dev \
    rocrand-dev \
    rocfft-dev \
    hipfft-dev \
    rccl-dev \
    roctracer-dev \
    rocminfo \
    && mkdir -p /opt/amdgpu/share/libdrm \
    && if [ -e /usr/share/libdrm/amdgpu.ids ]; then \
         ln -sf /usr/share/libdrm/amdgpu.ids /opt/amdgpu/share/libdrm/amdgpu.ids; \
       fi \
    && printf '%s\n' /opt/rocm/lib /opt/rocm/lib64 /opt/rocm-7.2.4/lib > /etc/ld.so.conf.d/rocm.conf \
    && ldconfig \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# -----------------------------------------------------------------------------
# Python virtual environment
# -----------------------------------------------------------------------------
RUN python3 -m venv /opt/venv
ENV VIRTUAL_ENV=/opt/venv
ENV PATH="/opt/venv/bin:${PATH}"

RUN python -m pip install --no-cache-dir --upgrade pip "setuptools<81" wheel packaging

# Install the ROCm PyTorch pair first. TorchAudio 2.11 uses the stable ABI and
# supports PyTorch 2.11+, so it is intentionally kept at 2.11.0 with Torch 2.12.1.
RUN python -m pip install --no-cache-dir \
      --index-url https://download.pytorch.org/whl/rocm7.2 \
      torch==2.12.1 torchvision==0.27.1 \
    && python -m pip install --no-cache-dir --no-deps \
      --index-url https://download.pytorch.org/whl/rocm7.2 \
      torchaudio==2.11.0

# Constraints stop custom-node dependencies from replacing the ROCm PyTorch stack
# or regressing the NumPy / SciPy / protobuf versions needed by the current nodes.
RUN cat > /opt/rocm-constraints.txt <<'EOF'
torch==2.12.1
torchvision==0.27.1
torchaudio==2.11.0
numpy==2.5.5
scipy==1.18.1
protobuf==4.25.8
PyOpenGL==3.1.10
PyOpenGL-accelerate==3.1.10
setuptools<81
EOF
ENV PIP_CONSTRAINT=/opt/rocm-constraints.txt

# Shared numerical / compatibility foundations.
RUN python -m pip install --no-cache-dir \
      numpy==2.5.5 \
      scipy==1.18.1 \
      protobuf==4.25.8 \
      PyOpenGL==3.1.10 \
      PyOpenGL-accelerate==3.1.10 \
      opencv-contrib-python-headless==5.0.0.93 \
      'pandas>=2.1.0' \
      'PyWavelets>=1.6.0'

# -----------------------------------------------------------------------------
# ComfyUI requirements for the exact source version mounted at runtime.
# The source is NOT copied into the image: /app is a host bind mount in compose.
# We only fetch the pinned requirements.txt to build the Python environment.
# -----------------------------------------------------------------------------
RUN git clone --depth 1 --branch "${COMFYUI_REF}" \
      https://github.com/comfyanonymous/ComfyUI.git /tmp/ComfyUI-build \
    && python - <<'PY'
from pathlib import Path
import re
import shutil
import subprocess
import sys

source = Path('/tmp/ComfyUI-build/requirements.txt')
target = Path('/tmp/comfyui-requirements.txt')
lines = source.read_text(encoding='utf-8').splitlines()
# PyTorch and TorchVision were installed explicitly from the ROCm 7.2 index.
# TorchAudio is installed separately with --no-deps to preserve the stable ABI pair.
pattern = re.compile(r'^\s*(torch|torchvision|torchaudio)(?:\s|[<>=!~;\[]|$)', re.I)
target.write_text('\n'.join(line for line in lines if not pattern.match(line)) + '\n', encoding='utf-8')
print(f'Filtered ComfyUI requirements written to {target}')
subprocess.check_call([sys.executable, '-m', 'pip', 'install', '--no-cache-dir', '-r', str(target)])
subprocess.check_call([sys.executable, '-m', 'pip', 'install', '--no-cache-dir', 'comfy-aimdo==0.6.2', 'comfy-kitchen==0.2.44'])
shutil.rmtree('/tmp/ComfyUI-build')
target.unlink(missing_ok=True)
PY

# -----------------------------------------------------------------------------
# General ComfyUI, image, model, and 3D dependencies
# -----------------------------------------------------------------------------
RUN python -m pip install --no-cache-dir \
      toml \
      piexif \
      uv \
      GitPython \
      segment-anything-py \
      imageio-ffmpeg \
      'transformers>=4.50.3,<5' \
      'huggingface-hub>=0.34,<1' \
      scikit-image \
      matplotlib \
      dill \
      PyGithub \
      requests \
      einops \
      kornia \
      pillow \
      diffusers \
      safetensors \
      open_clip_torch \
      torchmetrics \
      pytorch-msssim \
      pytorch-lightning \
      peft \
      imageio \
      tqdm \
      torchtyping \
      jaxtyping \
      OmegaConf \
      pyhocon \
      iopath \
      easydict \
      nibabel \
      accelerate \
      timm \
      onnxruntime==1.27.0 \
      gguf \
      torch-geometric \
      pymunk \
      scikit-learn \
      flatbuffers \
      loguru \
      pyfqmr \
      meshlib \
      eigency \
      trimesh \
      fast-simplification \
      plyfile \
      pygltflib \
      xatlas \
      pymeshlab \
      gpytoolbox \
      PyMCubes \
      libigl \
      pyvista \
      pymeshfix \
      igraph \
      mmgp \
      open3d \
      av \
      freetype-py \
      pyglet \
      networkx \
      absl-py \
      sounddevice \
      pymatting \
      pooch \
      jsonschema \
      filelock \
      importlib-metadata

# A few packages declare incompatible duplicate OpenCV / PyOpenGL distributions.
# Their Python modules work with the single contrib-headless OpenCV and pinned
# PyOpenGL already installed above, so install their code without re-resolving deps.
RUN python -m pip install --no-cache-dir --no-deps \
      rembg \
      controlnet-aux \
      mediapipe \
      pyrender \
      git+https://github.com/facebookresearch/sam2.git

# Dependencies for the GeometryPack and Jovimetrix custom nodes that are mounted
# from the host. Do not clone or modify those custom-node directories in the image.
RUN python -m pip install --no-cache-dir \
      comfy-env==0.3.89 \
      comfy-3d-viewers==0.2.44 \
      aenum \
    && python -m pip install --no-cache-dir --no-deps \
      git+https://github.com/cozy-comfyui/cozy_comfyui.git@main \
      git+https://github.com/cozy-comfyui/cozy_comfy.git@main

# Optional 3D utility packages used by some mounted node packs.
RUN python -m pip install --no-cache-dir --no-deps \
      git+https://github.com/shader-slang/slang-torch.git \
      git+https://github.com/EasternJournalist/utils3d.git \
      git+https://github.com/ashawkey/kiuikit.git

# Slang compiler/runtime used by some 3D workflows.
ARG SLANG_VERSION=2024.10
RUN set -eux; \
    mkdir -p /tmp/slang-dist /opt/venv/lib/python3.12/site-packages/slangtorch/bin; \
    curl -fL "https://github.com/shader-slang/slang/releases/download/v${SLANG_VERSION}/slang-${SLANG_VERSION}-linux-x86_64.tar.gz" \
      -o /tmp/slang.tar.gz; \
    tar -xzf /tmp/slang.tar.gz -C /tmp/slang-dist; \
    SLANGC="$(find /tmp/slang-dist -type f -name slangc -print -quit)"; \
    test -n "${SLANGC}"; \
    install -m 0755 "${SLANGC}" /usr/local/bin/slangc; \
    install -m 0755 "${SLANGC}" /opt/venv/lib/python3.12/site-packages/slangtorch/bin/slangc; \
    find /tmp/slang-dist -type f \( -name '*.so' -o -name '*.so.*' \) -exec cp -f {} /usr/local/lib/ \;; \
    ldconfig; \
    rm -rf /tmp/slang-dist /tmp/slang.tar.gz

# -----------------------------------------------------------------------------
# Audio and music dependencies
# -----------------------------------------------------------------------------
# stable-audio-tools itself is intentionally NOT installed here: its current
# package metadata requires Python <3.11 and torch==2.7.1. The shared runtime is
# Python 3.12 / torch 2.12.1, so installing it here would create a false success
# followed by a broken or downgraded environment.
RUN python -m pip install --no-cache-dir --no-deps \
      git+https://github.com/descriptinc/audiotools.git@ffe03e96b4d2dfb3ddecad289a6a95a7e96cc8c6

RUN python -m pip install --no-cache-dir \
      librosa \
      soundfile \
      pydub \
      pretty_midi \
      pyfluidsynth \
      demucs \
      hydra-core \
      pyttsx3 \
      pyloudnorm \
      fastcore \
      bokeh \
      holoviews \
      wandb==0.25.0 \
      webdataset \
      pedalboard \
      umap-learn \
      alias-free-torch==0.0.6 \
      auraloss==0.4.0 \
      descript-audio-codec==1.0.0 \
      aeiou==0.0.21 \
      einops-exts \
      ema-pytorch==0.2.3 \
      encodec==0.1.1 \
      gradio \
      k-diffusion \
      laion-clap \
      local-attention \
    && python -m pip install --no-cache-dir \
      ffmpeg-python tiktoken more-itertools \
    && python -m pip install --no-cache-dir --no-deps \
      git+https://github.com/openai/whisper.git

# Build CuPy from source for this ROCm release. Do NOT use cupy-rocm-7-0:
# that prebuilt wheel targets ROCm 7.0, while this image is ROCm 7.2.4.
# CuPy's ROCm backend is experimental; its required FFT/RCCL libraries are
# installed above and the build is targeted specifically at gfx1101.
RUN if [ "${INSTALL_CUPY}" = "1" ]; then \
      CUPY_INSTALL_USE_HIP=1 ROCM_HOME=/opt/rocm HCC_AMDGPU_TARGET=gfx1101 \
      python -m pip install --no-cache-dir --no-binary=cupy cupy==14.3.0; \
    fi

# The current bitsandbytes PyPI wheel includes Linux ROCm 7.2.4 builds for gfx1101.
RUN if [ "${INSTALL_BITSANDBYTES}" = "1" ]; then \
      python -m pip install --no-cache-dir bitsandbytes==0.51.0; \
    fi

# llama.cpp uses GGML_HIP (not the obsolete GGML_HIPBLAS option).
RUN if [ "${INSTALL_LLAMA_CPP}" = "1" ]; then \
      HIPCXX="$(hipconfig -l)/clang" HIP_PATH="$(hipconfig -R)" \
      CMAKE_ARGS="-DGGML_HIP=ON -DGPU_TARGETS=gfx1101 -DCMAKE_BUILD_TYPE=Release" \
      CMAKE_BUILD_PARALLEL_LEVEL=4 FORCE_CMAKE=1 \
      python -m pip install --no-cache-dir llama-cpp-python; \
    fi

# Optional Unsloth installation. Kept off by default because Unsloth's AMD
# installer can pull xFormers / a different PyTorch unless dependency resolution
# is deliberately bypassed. Enable only after testing the training workflows.
RUN if [ "${INSTALL_UNSLOTH}" = "1" ]; then \
      python -m pip install --no-cache-dir \
        'datasets>=3.4.1,<5' \
        'trl>=0.15.2,<1' \
        'huggingface-hub>=0.34,<1' \
        hf_transfer sentencepiece msgspec tyro typeguard cut-cross-entropy psutil \
      && python -m pip install --no-cache-dir --no-deps \
        git+https://github.com/unslothai/unsloth-zoo.git \
        git+https://github.com/unslothai/unsloth.git; \
    fi

# -----------------------------------------------------------------------------
# Runtime paths
# -----------------------------------------------------------------------------
WORKDIR /app/ComfyUI
RUN mkdir -p /app/ComfyUI /app/ComfyUI/custom_nodes
ENV PYTHONPATH="/app/ComfyUI:/app/ComfyUI/custom_nodes"

# Build-time smoke test: checks import/linkage only. GPU execution is verified
# after the container is started with /dev/kfd and the DRM device passed through.
RUN python - <<'PY'
import os
import torch
import torchvision
import torchaudio
import cv2
import comfy_kitchen
from OpenGL import GL

assert torch.version.hip is not None, f'Expected ROCm PyTorch, got {torch.__version__}'
print('torch:', torch.__version__, 'HIP:', torch.version.hip)
print('torchvision:', torchvision.__version__)
print('torchaudio:', torchaudio.__version__)
print('OpenCV:', cv2.__version__, 'xfeatures2d:', hasattr(cv2, 'xfeatures2d'))
print('comfy_kitchen:', getattr(comfy_kitchen, '__version__', 'import OK'))
print('OpenGL: import OK')

if os.environ.get('INSTALL_CUPY', '1') == '1':
    import cupy
    print('CuPy:', cupy.__version__)
else:
    print('CuPy: disabled at build time')

if os.environ.get('INSTALL_BITSANDBYTES', '1') == '1':
    import bitsandbytes
    print('bitsandbytes:', getattr(bitsandbytes, '__version__', 'import OK'))
else:
    print('bitsandbytes: disabled at build time')
PY

EXPOSE 8188

# Intentionally not installed in this common AMD environment:
# - xformers: current wheel tested here has no usable attention operator for
#   torch 2.12.1 / ROCm 7.2 / Python 3.12. Use PyTorch SDPA instead.
# - spconv-cu126, CUDA cumm, CUDA FlashAttention: NVIDIA/CUDA packages.
# - torch-scatter-rocm / torch-sparse-rocm / related PyG native wheels: these are
#   tied to exact Torch/ROCm builds; no matching 2.12.1 wheel was validated.
# - PyTorch3D: needs a separately validated source build for this exact stack.
# - stable-audio-tools: Python <3.11 + torch 2.7.1 requirement conflict.
# - NerfAcc / nvdiffrast ROCm forks: experimental source builds, not assumed
#   compatible merely because their repositories can be cloned.
# - No custom node is cloned, overwritten, or mass-patched here; the host bind
#   mount remains the owner of ComfyUI/custom_nodes and all local modifications.
