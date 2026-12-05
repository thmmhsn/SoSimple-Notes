#!/usr/bin/env bash
# Sets up the local model used by Subnote's "Edit with AI" on macOS.
set -euo pipefail

MODEL="${SUBNOTE_OLLAMA_MODEL:-qwen3.5:9b}"

if ! command -v ollama >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    echo "Installing Ollama with Homebrew..."
    brew install ollama
  else
    echo "Ollama is not installed. Install it from https://ollama.com/download or via Homebrew, then re-run." >&2
    exit 1
  fi
fi

if ! curl -fsS http://127.0.0.1:11434/api/version >/dev/null 2>&1; then
  echo "Starting the Ollama service..."
  if command -v brew >/dev/null 2>&1 && brew list ollama >/dev/null 2>&1; then
    brew services start ollama
  else
    nohup ollama serve >/tmp/ollama.log 2>&1 &
  fi
  for _ in $(seq 1 30); do
    curl -fsS http://127.0.0.1:11434/api/version >/dev/null 2>&1 && break
    sleep 1
  done
fi

echo "Pulling ${MODEL} (this downloads several GB the first time)..."
ollama pull "${MODEL}"

echo "Ready. Subnote will use ${MODEL} at http://127.0.0.1:11434."
