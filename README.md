# llama-tts-server

A small HTTP server that gives llama.cpp's TTS support a warm, OpenAI-compatible endpoint. It serves both **Qwen3-TTS** and **Pocket TTS**.

llama.cpp ships TTS only as a one-shot CLI: every call loads the model, speaks once, and exits. On my machine that load costs about 2.8 seconds per reply, which is usually longer than the speech itself. This server loads the model once and then answers `POST /v1/audio/speech` until you stop it. After the first request, a short sentence takes under a second.

I use it as the mouth of a fully local voice assistant, with Voxtral doing the listening on a separate llama-server. The whole stack fits in under 12 GB on one RTX 3090.

## What you get

- `POST /v1/audio/speech`, the same request shape the OpenAI API uses. Text in, WAV out.
- `GET /health` for supervisors and scripts.
- A length cap that stops the model when it forgets to stop itself (see "runaways" below).
- Both TTS pipelines llama.cpp supports, with the right per-model rules applied automatically.
- One process, one model load, no Python.

## Requirements

- A llama.cpp checkout of master at or after commit `9f0d017`. The TTS work has merged, so no PR fetch is needed.
- The normal llama.cpp build tools: CMake and a C++ compiler. CUDA is optional but recommended.
- About 2.5 GB of model files, downloaded below.

Tested on Windows 11 with CUDA 12.9 and an RTX 3090. Linux should build the same way but I haven't tested it there.

## Build

```
git clone https://github.com/ggml-org/llama.cpp
cd llama.cpp
git apply ..\llama-tts-server.patch
cmake -B build -DGGML_CUDA=ON
cmake --build build --config Release -t llama-tts-server
```

The patch is against llama.cpp master and was written and verified on commit `9f0d017`. It touches four files: `common/arg.cpp` (lets `--host`/`--port` through for the TTS example), `tools/tts/CMakeLists.txt` (adds the target), `tools/tts/README.md` (docs) and the new `tools/tts/tts-server.cpp`.

For a CPU-only build, drop `-DGGML_CUDA=ON`. Pocket TTS runs comfortably faster than realtime on CPU.

Windows notes: add `-G "Visual Studio 17 2022" -A x64` to the first cmake line if CMake picks the wrong generator, and `-DCMAKE_CUDA_ARCHITECTURES=86` (for a 3090; use your card's value) cuts the CUDA build to about 5 minutes. Clone somewhere short like `C:\src`: llama.cpp has paths deep enough that a long parent directory trips the 260-character limit and checkout fails with "Filename too long".

## Get the models

Two files from the ggml-org repo on Hugging Face:

```
python scripts/download_models.py
```

Or fetch them by hand from `ggml-org/Qwen3-TTS-12Hz-1.7B-Base-GGUF`: the `Q8_0` model file and the `bf16` mmproj file, into a `models` folder.

For Pocket TTS, convert one language directory of `kyutai/pocket-tts` (see llama.cpp's `tools/tts/README.md`) into a model plus mmproj pair, and keep one of its reference voices handy: Pocket TTS will not start without one.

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

### Pocket TTS

Pocket TTS needs both GGUFs and a speaker reference. The server refuses to start without `--tts-speaker-file`, because the model emits near-silence otherwise:

```
build\bin\Release\llama-tts-server.exe -m models\pocket-tts-en.gguf --mmproj models\mmproj-pocket-tts-en.gguf --tts-speaker-file voices\default_voice.wav --port 8100
```

Language is baked into the weights, one model per language, so a request `lang` field cannot be honoured. The server ignores it and sets `X-TTS-Lang-Ignored: 1` on the response rather than failing an otherwise valid request.

## API

`POST /v1/audio/speech` takes JSON:

| field | required | notes |
|---|---|---|
| `input` | yes | The text to speak. Capped at 4096 characters. |
| `lang` | no | ISO 639-1 code, default `en`. Qwen3-TTS only; ignored by Pocket TTS. |
| `max_frames` | no | Overrides the runaway cap, in frames. |
| `max_seconds` | no | The same cap in seconds, converted using the model's frame rate. |
| `response_format` | no | Only `wav` is supported. |

Unknown fields are ignored, so clients written for the OpenAI endpoint mostly work as-is.

The frame rate is not exposed by libmtmd, so the server measures it from the first completed request (generated frames divided by the audio duration it produced) and uses the measured value afterwards. The first request falls back to 12.5 fps. Both shipped models measure exactly 12.5 fps in practice.

## Voices

For Qwen3-TTS the Base model has no voice of its own. It is a *cloning* model: without a reference clip it invents a speaker for every generation, so if your client sends a reply one sentence at a time the voice changes at every full stop. Pass a reference and it stays put:

```
--tts-speaker-file voices\reference.wav
```

Any clean speech works, including a clip this server produced earlier. Qwen suggest 4 to 10 seconds; measured here across six separate requests, median pitch wandered over a 79 Hz range with no reference, 37 Hz with a 3-second clip and 17 Hz with a 7-second one. The reference is loaded once at startup and costs nothing per request.

If you leave it out the server says so on stdout. For Pocket TTS the reference is not optional and the server exits with an error instead.

## Runaways

Qwen3-TTS sometimes misses its end-of-speech token and fills the rest of its budget with breathing sounds. In my testing this happened to roughly 1 in 30 short utterances. Left alone it can run to 41 seconds of heavy breathing for a one-word reply.

The server stops at 512 frames unless you say otherwise, which is about 41 seconds; `-n` moves that ceiling. It does not size a budget per utterance for you, so a client that cares should send `max_frames` (or `max_seconds`, which the server converts for you) on each request. Mine sends `min(512, (words + digits) * 14 + 30)`, sized so real speech never gets cut — digits count as words because "1,085" is five spoken words. If your client cares about tight audio, trimming trailing near-silence on your side is a cheap extra safety net.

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

Pocket TTS on CPU only (24 threads, no GPU), English model plus mmproj and a reference voice:

| | |
|---|---|
| model load, once at startup | ~0.2 s |
| 4.0 s of audio | 1.24 s (3.2x realtime) |
| 3.3 s of audio, warm | 1.10 s (3.0x realtime) |

## Full voice chain: audio in, spoken reply out

`scripts/voice-chat.py` wires this server to a llama-server running an audio-capable
multimodal model, so a WAV goes in and a spoken WAV comes back. It needs only the
standard library (`requests` is used if present).

Start the two servers. The TTS server is happy on CPU; give the language model the GPU:

```
build\bin\Release\llama-tts-server.exe -m models\pocket-tts-en.gguf --mmproj models\mmproj-pocket-tts-en.gguf --tts-speaker-file voices\default_voice.wav --port 8100
```

```
set CUDA_VISIBLE_DEVICES=0
llama-server.exe -m gemma-4-E4B-it-Q8_0.gguf --mmproj mmproj-BF16.gguf -ngl 99 -c 8192 --reasoning off --port 8090
```

`--reasoning off` matters for a voice loop. Gemma 4 is a thinking model, and left on it
spends the whole token budget in `reasoning_content` and returns an empty `content`,
which the TTS server then rejects as an empty `input`. The per-request
`chat_template_kwargs` and `reasoning_budget` fields did not override this; the server
flag did.

Then:

```
python scripts\voice-chat.py question.wav -o reply.wav
```

The script base64-encodes the WAV into an OpenAI-style `input_audio` content part,
asks the model to answer as a voice assistant, sends the text reply to
`POST /v1/audio/speech` with a `max_seconds` cap, and writes `reply.wav`. Useful flags:
`--llm-url`, `--tts-url`, `--prompt`, `--system`, `--max-seconds`, `--text-only`.

On a multi-GPU box set `CUDA_VISIBLE_DEVICES` for each process so the language model
does not land on a card that is already busy.

## Credits

Built on llama.cpp and its TTS work (merged via PR #26254) by its authors.
## License

MIT, same as llama.cpp. See LICENSE.
