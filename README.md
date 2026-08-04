# llama-tts-server

A small HTTP server that gives llama.cpp's new Qwen3-TTS support a warm, OpenAI-compatible endpoint.

llama.cpp PR #26254 adds Qwen3-TTS, but only as a one-shot CLI: every call loads the model, speaks once, and exits. On my machine that load costs about 2.8 seconds per reply, which is usually longer than the speech itself. This server loads the model once and then answers `POST /v1/audio/speech` until you stop it. After the first request, a short sentence takes under a second.

I use it as the mouth of a fully local voice assistant, with Voxtral doing the listening on a separate llama-server. The whole stack fits in under 12 GB on one RTX 3090.

## What you get

- `POST /v1/audio/speech`, the same request shape the OpenAI API uses. Text in, WAV out.
- `GET /health` for supervisors and scripts.
- A length cap that stops the model when it forgets to stop itself (see "runaways" below).
- One process, one model load, no Python.

## Requirements

- A llama.cpp checkout with PR #26254 (needed until it merges into master)
- The normal llama.cpp build tools: CMake and a C++ compiler. CUDA is optional but recommended.
- About 2.5 GB of model files, downloaded below.

Tested on Windows 11 with CUDA 12.9 and an RTX 3090. Linux should build the same way but I haven't tested it there.

## Build

```
git clone https://github.com/ggml-org/llama.cpp
cd llama.cpp
git fetch origin pull/26254/head:qwen3-tts
git checkout qwen3-tts
git apply ..\llama-tts-server.patch
cmake -B build -DGGML_CUDA=ON
cmake --build build --config Release -t llama-tts-server
```

The patch was written and tested against commit `2f40d38` of that branch. Once the PR merges, clone master and skip the fetch and checkout lines.

Windows notes: add `-G "Visual Studio 17 2022" -A x64` to the first cmake line if CMake picks the wrong generator, and `-DCMAKE_CUDA_ARCHITECTURES=86` (for a 3090; use your card's value) cuts the CUDA build to about 5 minutes. Clone somewhere short like `C:\src`: llama.cpp has paths deep enough that a long parent directory trips the 260-character limit and checkout fails with "Filename too long".

## Get the models

Two files from the ggml-org repo on Hugging Face:

```
python scripts/download_models.py
```

Or fetch them by hand from `ggml-org/Qwen3-TTS-12Hz-1.7B-Base-GGUF`: the `Q8_0` model file and the `bf16` mmproj file, into a `models` folder.

## Run

```
build\bin\Release\llama-tts-server.exe -m models\Qwen3-TTS-12Hz-1.7B-Base-Q8_0.gguf --mmproj models\mmproj-Qwen3-TTS-12Hz-1.7B-Base-bf16.gguf -ngl 99 --port 8100
```

Wait for the health check to go green, then:

```
curl http://127.0.0.1:8100/v1/audio/speech -H "Content-Type: application/json" -d "{\"input\": \"Hello from a warm server.\"}" -o hello.wav
```

That line is for `cmd`. In PowerShell `curl` is an alias for `Invoke-WebRequest`, and PowerShell also rewrites the quotes on the way to a native program, so use `curl.exe` and the stop-parsing token:

```
curl.exe --% -s http://127.0.0.1:8100/v1/audio/speech -H "Content-Type: application/json" -d "{\"input\": \"Hello from a warm server.\"}" -o hello.wav
```

## API

`POST /v1/audio/speech` takes JSON:

| field | required | notes |
|---|---|---|
| `input` | yes | The text to speak. Capped at 4096 characters. |
| `lang` | no | ISO 639-1 code, default `en`. |
| `max_frames` | no | Overrides the runaway cap. The model produces 12.5 frames per second of audio. |
| `response_format` | no | Only `wav` is supported. |

Unknown fields are ignored, so clients written for the OpenAI endpoint mostly work as-is.

## Voices

The Base model has no voice of its own. It is a *cloning* model: without a reference clip it invents a speaker for every generation, so if your client sends a reply one sentence at a time the voice changes at every full stop. Pass a reference and it stays put:

```
--tts-speaker-file voices\reference.wav
```

Any clean speech works, including a clip this server produced earlier. Qwen suggest 4 to 10 seconds; measured here across six separate requests, median pitch wandered over a 79 Hz range with no reference, 37 Hz with a 3-second clip and 17 Hz with a 7-second one. The reference is loaded once at startup and costs nothing per request.

If you leave it out the server says so on stdout.

## Runaways

Qwen3-TTS sometimes misses its end-of-speech token and fills the rest of its budget with breathing sounds. In my testing this happened to roughly 1 in 30 short utterances. Left alone it can run to 41 seconds of heavy breathing for a one-word reply.

The server stops at 512 frames unless you say otherwise, which is about 41 seconds; `-n` moves that ceiling. It does not size a budget per utterance for you, so a client that cares should send `max_frames` on each request. Mine sends `min(512, (words + digits) * 14 + 30)`, sized so real speech never gets cut — digits count as words because "1,085" is five spoken words. If your client cares about tight audio, trimming trailing near-silence on your side is a cheap extra safety net.

## Multi-GPU machines

`--device` picks the GPU for the language model, but the audio projector grabs GPU 0 no matter what you pass. Set the environment variable `MTMD_BACKEND_DEVICE` (for example `CUDA1`) to move it. Without this you get a surprise 2 GB on a card you thought was free.

## Performance

Measured on one RTX 3090, Q8_0 model:

| | |
|---|---|
| model load, once at startup | ~2.8 s |
| first request | ~1.9 s (graph allocation) |
| short sentence after that | 0.6 to 1.0 s |
| synthesis speed | 3.0 to 3.5x realtime |
| VRAM peak during synthesis | just under 8 GB |

## Credits

Built on llama.cpp and the Qwen3-TTS work in PR #26254 by its authors.
## License

MIT, same as llama.cpp. See LICENSE.
