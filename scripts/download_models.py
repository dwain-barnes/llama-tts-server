"""Download the two Qwen3-TTS files llama-tts-server needs, into ./models."""
import os

from huggingface_hub import hf_hub_download

REPO = "ggml-org/Qwen3-TTS-12Hz-1.7B-Base-GGUF"
FILES = [
    "Qwen3-TTS-12Hz-1.7B-Base-Q8_0.gguf",
    "mmproj-Qwen3-TTS-12Hz-1.7B-Base-bf16.gguf",
]

os.makedirs("models", exist_ok=True)
for name in FILES:
    path = hf_hub_download(repo_id=REPO, filename=name, local_dir="models")
    print("downloaded", path)
print("done. point llama-tts-server at the two files in ./models")
