#!/bin/sh
# Installs what tools/import.py needs (yt-dlp, Demucs) under /data/singing_tool. About 6 GB with the GPU libraries.
set -e
D=${SINGING_TOOL_DATA:-/data/singing_tool}
mkdir -p "$D/songs" "$D/models"
export UV_CACHE_DIR="$D/uv-cache" UV_PYTHON_INSTALL_DIR="$D/python" VIRTUAL_ENV="$D/venv"
[ -d "$D/venv" ] || uv venv --python 3.12 "$D/venv"
uv pip install --upgrade 'yt-dlp[default]' demucs torch soundfile numpy faster-whisper
