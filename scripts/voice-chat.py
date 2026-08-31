#!/usr/bin/env python3
"""Audio in, spoken reply out: llama-server (multimodal LLM) -> llama-tts-server.

Sends a WAV to a llama-server that has an audio-capable mmproj loaded, takes the
text reply and speaks it with the TTS server, writing reply.wav.

Only the standard library is required; `requests` is used when it is installed.

Example:
    python scripts/voice-chat.py I:\\models\\pocket-tts\\out.wav -o reply.wav
"""

import argparse
import base64
import json
import os
import sys
import time
import urllib.request

DEFAULT_LLM_URL = "http://127.0.0.1:8090"
DEFAULT_TTS_URL = "http://127.0.0.1:8100"
DEFAULT_SYSTEM_PROMPT = (
    "You are a helpful voice assistant. "
    "Reply in one or two short conversational sentences."
)

try:
    import requests  # type: ignore
except ImportError:  # pragma: no cover - exercised only without requests
    requests = None


def post_json(url, payload, timeout, want_bytes=False):
    """POST JSON. Returns parsed JSON, or raw bytes when want_bytes is set."""
    body = json.dumps(payload).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if requests is not None:
        resp = requests.post(url, data=body, headers=headers, timeout=timeout)
        resp.raise_for_status()
        return resp.content if want_bytes else resp.json()
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        data = resp.read()
    return data if want_bytes else json.loads(data.decode("utf-8"))


def ask_llm(args, audio_b64):
    """Send the audio (and prompt text) to llama-server; return the reply text."""
    content = [{"type": "text", "text": args.prompt}]
    if audio_b64 is not None:
        content.append({
            "type": "input_audio",
            "input_audio": {"data": audio_b64, "format": "wav"},
        })
    payload = {
        "model": args.model,
        "messages": [
            {"role": "system", "content": args.system},
            {"role": "user", "content": content},
        ],
        "temperature": args.temperature,
        "max_tokens": args.max_tokens,
    }
    data = post_json(
        args.llm_url.rstrip("/") + "/v1/chat/completions", payload, args.timeout
    )
    return data["choices"][0]["message"]["content"].strip()


def speak(args, text):
    """Send text to the TTS server; return WAV bytes."""
    payload = {"input": text, "response_format": "wav"}
    if args.max_seconds:
        payload["max_seconds"] = args.max_seconds
    return post_json(
        args.tts_url.rstrip("/") + "/v1/audio/speech",
        payload,
        args.timeout,
        want_bytes=True,
    )


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("wav", nargs="?",
                   help="input WAV to send to the model (omit for text-only)")
    p.add_argument("-p", "--prompt", default="What did the speaker say? Answer them.",
                   help="text prompt sent alongside the audio")
    p.add_argument("-o", "--output", default="reply.wav", help="output WAV path")
    p.add_argument("--llm-url", default=DEFAULT_LLM_URL)
    p.add_argument("--tts-url", default=DEFAULT_TTS_URL)
    p.add_argument("--system", default=DEFAULT_SYSTEM_PROMPT)
    p.add_argument("--model", default="gemma", help="model name field (unused by llama-server)")
    p.add_argument("--max-seconds", type=float, default=30.0,
                   help="TTS runaway cap in seconds (0 disables)")
    p.add_argument("--max-tokens", type=int, default=192)
    p.add_argument("--temperature", type=float, default=0.7)
    p.add_argument("--timeout", type=float, default=300.0)
    p.add_argument("--text-only", action="store_true",
                   help="skip TTS, just print the reply")
    args = p.parse_args(argv)

    audio_b64 = None
    if args.wav:
        if not os.path.isfile(args.wav):
            p.error("no such file: %s" % args.wav)
        with open(args.wav, "rb") as f:
            audio_b64 = base64.b64encode(f.read()).decode("ascii")

    t0 = time.time()
    try:
        reply = ask_llm(args, audio_b64)
    except Exception as exc:
        print("LLM request failed: %s" % exc, file=sys.stderr)
        return 1
    t_llm = time.time() - t0

    print(reply)
    print("[llm %.2fs]" % t_llm, file=sys.stderr)

    if args.text_only:
        return 0

    t1 = time.time()
    try:
        wav = speak(args, reply)
    except Exception as exc:
        print("TTS request failed: %s" % exc, file=sys.stderr)
        return 1
    t_tts = time.time() - t1

    if not wav.startswith(b"RIFF"):
        print("TTS server did not return a WAV", file=sys.stderr)
        return 1

    with open(args.output, "wb") as f:
        f.write(wav)
    print("[tts %.2fs] wrote %s (%d bytes), total %.2fs"
          % (t_tts, args.output, len(wav), time.time() - t0), file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
