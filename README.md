# llama-tts-server

**A voice assistant that runs entirely on your own PC.** You speak, it answers
out loud, and nothing you say ever reaches the internet. A warm turn takes under
two seconds on a single graphics card.

At the centre of it is a small HTTP server that gives llama.cpp's text-to-speech
a warm, OpenAI-compatible endpoint. llama.cpp ships TTS only as a one-shot CLI:
every call loads the model, speaks once, and exits. That load costs about 2.8
seconds per reply, which is usually longer than the speech itself. This server
loads the model once and then answers `POST /v1/audio/speech` until you stop it.

You can use it either way: as the whole assistant, or as one piece of your own
stack.

## Hear it

**[â–¶ demo-conversation.mp3](demo/demo-conversation.mp3)** â€” a real, unedited turn
through the chain. Both voices are Pocket TTS: the question was synthesized with
one reference voice, fed to the assistant as audio, and answered with another.

> **User (audio):** "Hey! Quick question. Why should I care about running a voice
> assistant locally instead of using the cloud?"
>
> **Assistant (audio):** "You should care because running a voice assistant
> locally keeps your data private. Plus, it can work even if your internet
> connection is down."

Gemma heard the question directly (no speech-to-text model in the chain) and the
reply began speaking **1.74 s** after the request, streamed sentence by sentence.
More clips on the [demo Space](https://huggingface.co/spaces/EryriLabs/pocket-tts-demo).

---

## Just want to use it?

You do not need to know any of the rest of this. Go to **[`package/`](package/)**
and follow the three steps there. It checks your graphics card, picks weights
that fit it, downloads what it needs, and gives you a `.bat` file to double-click.

```
package\Setup.bat                  <- run once
package\Start Voice Assistant.bat  <- run each time, wait for READY
package\talk.ps1                   <- press Enter, speak, press Enter
```

Windows only for now. An NVIDIA card makes it fast; without one it still works,
just slowly.

---

## Talk to it in your browser

If Python is installed, `Start Voice Assistant.bat` also brings up a small local
web app and opens it for you at **<http://localhost:8123>**. Hold the mic button
(or click it once for hands-free), speak, and the answer streams back as text
and plays out loud sentence by sentence, while the model is still writing the
rest.

![The browser front end: a dark chat window with a big mic button and per-reply timings](webui/screenshot.png)

- The page records with WebAudio and encodes 24 kHz mono 16-bit WAV itself - no
  libraries, no build step, nothing fetched from a CDN. It works with the
  network cable out.
- `scripts/webui-server.py` (standard library only) serves the page and proxies
  the whole chain, so the browser never talks to ports 8090 or 8100 directly.
- Under each reply is the time to the first word and the first sound. The status
  pills say whether each model is up.
- It is a real conversation: history is kept per browser session, and **New
  chat** forgets it.

### What you said, written down

There is no speech-to-text in this chain and there is not going to be - the
model listens to your audio and answers it, which is the whole point. So a
spoken turn appears in the transcript as a chip: a waveform, and *Spoken -
2.7s*. Once the reply is finished, the same model is asked one extra question -
what did that clip say? - and the chip turns into the words, with a small
microphone and the duration left underneath so it is still visibly something
you said out loud. It usually lands about two tenths of a second after the reply
ends. The words are also written back into the conversation history, in place of
the placeholder that used to stand in for a spoken turn, so when the audio ages
out of the context window the model remembers the question rather than the fact
that one was asked.

Nothing waits for it. The request goes out *after* the reply is done, never
before and never alongside, so the answer you hear is not delayed by a single
millisecond. And the conversation always wins: if you have started your next
turn by the time it would be sent, it is not sent, and if you start one while it
is in flight, the connection is closed under it and the card goes straight back
to you. Rapid-fire talking therefore costs you the transcripts, not the speed -
the chip simply stays as it was, which is honest, because nobody wrote those
words down. The same is true of a reply you cut off mid-sentence, and of any
transcription that fails: it is logged and forgotten. Set `TRANSCRIBE_SPOKEN =
False` at the top of `scripts/webui-server.py` to turn the whole thing off.

### Conversation mode

**[▶ Watch it running on a $249 Jetson](https://github.com/dwain-barnes/jetson-voice-assistant/blob/main/demo/jetson-demo.mp4)**
— 30 seconds of real, unedited hands-free conversation. The same UI and chain
you get here, on far bigger hardware.

One click and you just talk: an adaptive voice-activity detector calibrates to
your room's noise for a second, then watches energy levels, spots when you
start and stop speaking, auto-sends each utterance, and plays the reply.

Talk over it and it stops mid-sentence and yields. The reply is cut off where
you cut it off, the words it never got to say are never spoken, and what you
were saying while you interrupted is the next thing it answers.

The **Conversation** button next to the mic is the hands-free path: press it
once and you never touch the page again. The microphone stays open, a voice
activity detector in the page decides where each thing you say begins and ends,
and every finished utterance is sent on its own. The dock says which phase it is
in - *listening to the room*, *conversation - listening*, *hearing you*,
*thinking - talk over it*, *speaking - talk over it* - and the level meter turns
teal to say it is your turn. **Esc**, or the button again, ends it.

#### Barge-in

A small **Barge-in** toggle appears beside **Conversation** while the mode is
on. With it on the microphone is never switched off - not while the assistant is
thinking, not while it is talking - and interrupting works the way it does with
a person: you start talking, it stops.

Everything is stopped, not just the sound. The audio still queued for the
sentences it had written but not yet spoken is thrown away, the streaming
request is aborted in the browser, and `POST /api/interrupt` tells the server to
stop pulling tokens out of the language model and to stop feeding the speech
server - a reply cut off after two sentences does not quietly synthesise the
other fifteen. The cut-off reply is marked **interrupted** in the transcript,
with an em dash where it stopped, and it is stored in the conversation history
as only what was actually said. Ask it later what it just told you and it
answers from the truncated version, because that is the only version it has.

Short replies are a different case, and worth knowing about. The model usually
finishes writing long before the last sentence has been spoken, so if you cut in
near the end there is no stream left to abort and nothing to truncate: the sound
stops and it yields, but the reply on screen and in its memory is the whole
thing, because the whole thing is what it wrote. `/api/interrupt` reports
`stopped: 0` in that case. Only a reply cut off *while it was still being
written* is marked interrupted and shortened in the history.

Interrupting has to cost more than starting to speak into silence, or the
assistant's own voice coming back through the microphone would cut it off
constantly. So while it holds the floor the detector wants roughly twice the
volume (`interruptK`) and several times the persistence (`interruptMs`, counted
net - loud windows add, quiet ones take the same back) before it believes you.
A cough, a chair, a "mm-hm" fades back to nothing; someone actually talking
crosses the line in about half a second. On top of that the first `echoGuardMs`
of every spoken chunk is a blind spot while the echo canceller settles on the
new sound.

**Barge-in needs the browser's echo canceller.** The page asks for
`echoCancellation`, `noiseSuppression` and `autoGainControl`, then reads back
what it was actually given (`track.getSettings()`, also logged to the console
and shown in the toggle's tooltip). If echo cancellation was refused, the toggle
is disabled with a tooltip saying why and the mode falls back to half duplex,
because without it the assistant reliably interrupts itself. Headphones remove
the problem entirely. Loud speakers close to the microphone can still beat the
echo canceller and make it talk over itself - if that happens, switch barge-in
off. The choice is remembered; conversation mode itself still never starts by
itself.

With barge-in off it is **half duplex**, which is what it was before: while the
assistant is thinking or talking it stops listening entirely, and only opens its
ears again a quarter of a second after the last sentence has played. That stops
it hearing itself and answering its own reply. Speakers work fine, you just wait
your turn.

The microphone never opens on its own. The preference is remembered, so a
returning session highlights the button, but it still costs one click - a page
that could open a microphone on load is not one worth having.

The detector is deliberately simple - rolling RMS against an adaptive noise
floor - and every number it uses is at the top of `webui/app.js`:

| constant | default | what it does |
|---|---|---|
| `windowMs` | 20 | length of the RMS windows the detector reasons in |
| `calibrateMs` | 1000 | how long it listens to the room before arming |
| `thresholdK` | 3.2 | speech is anything above `noiseFloor * k` |
| `floorMin` | 0.004 | absolute floor, so a silent room cannot trigger on hiss |
| `floorMax` | 0.06 | ceiling on the measured floor, so a loud room is clamped rather than going deaf |
| `adapt` | 0.02 | how fast the floor follows the room while nothing is happening |
| `startMs` | 120 | speech-level audio needed before it says you have started |
| `endMs` | 700 | quiet needed before it says you have finished |
| `minSpeechMs` | 350 | anything with less voiced audio than this is a cough, and is dropped |
| `prerollMs` | 300 | audio kept from *before* the start, so the first syllable survives |
| `maxUtterMs` | 30000 | hard stop, so a stuck microphone cannot record forever |
| `resumeDelayMs` | 250 | settle time after the reply before listening again |
| `interruptK` | 6.4 | the bar for cutting the reply off, as `noiseFloor * k`. Kept at twice `thresholdK`, so tuning the room tunes both |
| `interruptMs` | 250 | **net** loud audio needed to interrupt: a loud 20 ms window adds, a quiet one takes the same back. Real speech dips below any bar between syllables, so an unbroken run of this length never happens - but a bang decays to nothing while talking climbs. In practice about half a second of speech |
| `echoGuardMs` | 300 | blind to interruptions for this long after each spoken chunk starts, while the echo canceller converges. Evidence is frozen, not erased, so someone who began talking just before the chunk did is not made to start again |

Raise `thresholdK` if a noisy room keeps triggering it; raise `endMs` if it cuts
you off while you think mid-sentence; lower it if the pause before an answer
feels long. Raise `interruptK` if the assistant talks over itself through loud
speakers, or `interruptMs` if a passing noise keeps stopping it mid-reply; lower
either if you have to shout to get a word in.

### Picking a voice

The chip in the top bar names the voice that will speak the next reply. Click it
for the voice library: a card per voice, a preview button on each that says one
line in that voice, and the active one highlighted. Your choice is kept in the
browser and sent with every message.

![The voice library: a slide-out panel of voice cards, each with a coloured waveform, the active one highlighted, and an add-a-voice composer open below](webui/screenshot-voices.png)

**Add a voice** records about ten seconds from your microphone - or takes a WAV
you already have - and uploads it through the proxy to the speech server, which
saves it into the voices folder and offers it straight away. No restart. The
first preview of a new voice takes a second while it is synthesised; after that
it is cached in the page.

No Python? The launcher says so and carries on - `package\talk.ps1` is the
PowerShell path and needs nothing extra. `-NoWebUi` skips the browser on purpose.

Serve it to yourself only. It listens on `127.0.0.1`, has no authentication, and
browsers will not hand a page a microphone unless it came from `localhost` or
HTTPS.

---

## How it works

Three parts, all local:

| part | what it does | where it runs |
|---|---|---|
| `llama-server` with **Gemma 4 E4B** + its audio projector | hears your recording and writes a reply | GPU |
| **`llama-tts-server`** with **Pocket TTS** | turns that reply into speech | CPU |
| `talk.ps1` / `scripts/voice-chat.py` | records, chains the two, plays the answer | wherever |
| `scripts/webui-server.py` + `webui/` | the same chain behind a browser page on port 8123 | wherever |

Keeping speech on the CPU is deliberate. Pocket TTS runs at about 5.8x realtime
without a GPU, which is far faster than anyone talks, so it leaves the entire
card to the language model.

The Pocket TTS weights are
[`EryriLabs/pocket-tts-GGUF`](https://huggingface.co/EryriLabs/pocket-tts-GGUF) â€”
made for this project. Other Pocket TTS conversions on the Hub target ONNX,
CoreML or MLX, and the GGUF ones ship without the multimodal projector â€” this is
the first complete model + mmproj pair that runs on llama.cpp's own Pocket TTS
support, so nobody has to run the conversion themselves.

## Speed

Measured on one RTX 3090, Gemma 4 E4B at Q8_0 on the GPU, Pocket TTS on the CPU,
after warm-up:

| stage | warm |
|---|---|
| hearing and thinking (`llama-server`) | 0.62 s |
| speaking (`llama-tts-server`) | 1.27 s |
| **full turn, recording in to audio out** | **1.89 s** |

`talk.ps1` and `scripts/voice-chat.py` stream by default: the reply is generated
with `stream: true` and each finished sentence is sent to the speech server while
the model writes the next one. That does not make the whole turn shorter, it
makes the *wait* shorter. On a four-sentence answer to "Tell me three
interesting facts about Wales", warm:

| | time to first audio | time to the last byte |
|---|---|---|
| `--no-stream` (speak the whole reply at once) | 3.65 s | 3.68 s |
| streaming, sentence by sentence | **1.32 to 1.76 s** | 4.1 to 6.0 s |

The last-byte figure is slightly worse because each sentence pays its own
request overhead, but nobody waits for the last byte: playback of sentence one
starts while sentence two is still being synthesised, so the answer finishes
speaking sooner than the non-streaming version does. Pass `-NoStream`
(`--no-stream` in Python) for the old behaviour.

Pocket TTS synthesis runs at **5.76x realtime on CPU alone**. Startup to READY,
with both models warmed, is a few seconds once the weights are in the OS cache
and around a minute on a cold first run.

The speech server on its own, with Qwen3-TTS at Q8_0 on the GPU:

| | |
|---|---|
| model load, once at startup | ~2.8 s |
| first request | ~1.9 s (graph allocation) |
| short sentence after that | 0.6 to 1.0 s |
| synthesis speed | 3.0 to 3.5x realtime |
| VRAM peak during synthesis | just under 8 GB |

And Pocket TTS on CPU only (24 threads, no GPU):

| | |
|---|---|
| model load, once at startup | ~0.2 s |
| 4.0 s of audio | 1.24 s (3.2x realtime) |
| 3.3 s of audio, warm | 1.10 s (3.0x realtime) |

## What the speech server gives you

- `POST /v1/audio/speech`, the same request shape the OpenAI API uses. Text in, WAV out.
- A **voice library**: point it at a folder of reference clips and every one becomes a
  named voice you can ask for per request, the way `voice` works on the OpenAI endpoint.
- `POST /v1/audio/voices` to add a voice at runtime - record ten seconds, send it, use it.
- `GET /health` for supervisors and scripts.
- A length cap that stops the model when it forgets to stop itself (see "Runaways" below).
- Both TTS pipelines llama.cpp supports, with the right per-model rules applied automatically.
- One process, one model load, no Python.

---

# For developers

## Requirements

- A llama.cpp checkout of master at or after commit `9f0d017`. The TTS work has merged, so no PR fetch is needed.
- The normal llama.cpp build tools: CMake and a C++ compiler. CUDA is optional but recommended.
- About 2.5 GB of model files for the speech server alone, or about 8 GB for the full assistant.

Tested on Windows 11 with CUDA 12.9 and an RTX 3090. Linux should build the same
way but I haven't tested it there.

## Build it yourself

```
git clone https://github.com/ggml-org/llama.cpp
cd llama.cpp
git apply ..\llama-tts-server.patch
cmake -B build -DGGML_CUDA=ON
cmake --build build --config Release -t llama-tts-server
```

The patch is against llama.cpp master and was written and verified on commit
`9f0d017`. It touches four files: `common/arg.cpp` (lets `--host`/`--port`
through for the TTS example), `tools/tts/CMakeLists.txt` (adds the target),
`tools/tts/README.md` (docs) and the new `tools/tts/tts-server.cpp`.

For a CPU-only build, drop `-DGGML_CUDA=ON`. Pocket TTS runs comfortably faster
than realtime on CPU, so a CPU build of `llama-tts-server` paired with a CUDA
build of `llama-server` is a good split on a single-card machine.

Windows notes:

- Add `-G "Visual Studio 17 2022" -A x64` to the first cmake line if CMake picks the wrong generator.
- `-DCMAKE_CUDA_ARCHITECTURES=86` (for a 3090; use your card's value) cuts the CUDA build to about 5 minutes.
- Add `-DLLAMA_CURL=OFF` if configure fails looking for libcurl. It is only needed for llama.cpp's own model downloader, which none of this uses.
- Clone somewhere short like `C:\src`: llama.cpp has paths deep enough that a long parent directory trips the 260-character limit and checkout fails with "Filename too long".

## Get the models

For Qwen3-TTS, two files from the ggml-org repo on Hugging Face:

```
python scripts/download_models.py
```

Or fetch them by hand from `ggml-org/Qwen3-TTS-12Hz-1.7B-Base-GGUF`: the `Q8_0`
model file and the `bf16` mmproj file, into a `models` folder.

For Pocket TTS, download the ready-made GGUFs from
[`EryriLabs/pocket-tts-GGUF`](https://huggingface.co/EryriLabs/pocket-tts-GGUF)
(`package\setup.ps1` does this automatically), or convert one language directory of
[`kyutai/pocket-tts`](https://huggingface.co/kyutai/pocket-tts) (see llama.cpp's
`tools/tts/README.md`) into a model plus mmproj pair, and keep one of its
reference voices handy: Pocket TTS will not start without one.

For the full assistant, `package\setup.ps1` fetches everything, including
`unsloth/gemma-4-E4B-it-GGUF` and a reference voice from
[`kyutai/tts-voices`](https://huggingface.co/kyutai/tts-voices).

## Run

```
build\bin\Release\llama-tts-server.exe -m models\Qwen3-TTS-12Hz-1.7B-Base-Q8_0.gguf --mmproj models\mmproj-Qwen3-TTS-12Hz-1.7B-Base-bf16.gguf -ngl 99 --port 8100
```

Wait for the health check to go green, then:

```
curl http://127.0.0.1:8100/v1/audio/speech -H "Content-Type: application/json" -d "{\"input\": \"Hello from a warm server.\"}" -o hello.wav
```

That line is for `cmd`. In PowerShell `curl` is an alias for `Invoke-WebRequest`,
and PowerShell also rewrites the quotes on the way to a native program, so use
`curl.exe` and the stop-parsing token:

```
curl.exe --% -s http://127.0.0.1:8100/v1/audio/speech -H "Content-Type: application/json" -d "{\"input\": \"Hello from a warm server.\"}" -o hello.wav
```

### Pocket TTS

Pocket TTS needs both GGUFs and a speaker reference. The server refuses to start
without `--tts-speaker-file`, because the model emits near-silence otherwise:

```
build\bin\Release\llama-tts-server.exe -m models\pocket-tts-en.gguf --mmproj models\mmproj-pocket-tts-en.gguf --tts-speaker-file voices\default_voice.wav --port 8100
```

Language is baked into the weights, one model per language, so a request `lang`
field cannot be honoured. The server ignores it and sets `X-TTS-Lang-Ignored: 1`
on the response rather than failing an otherwise valid request.

## API

`POST /v1/audio/speech` takes JSON:

| field | required | notes |
|---|---|---|
| `input` | yes | The text to speak. Capped at 4096 characters. |
| `lang` | no | ISO 639-1 code, default `en`. Qwen3-TTS only; ignored by Pocket TTS. |
| `max_frames` | no | Overrides the runaway cap, in frames. |
| `max_seconds` | no | The same cap in seconds, converted using the model's frame rate. |
| `voice` | no | Name of a voice from the library. Unknown name -> 400 listing what there is. |
| `response_format` | no | Only `wav` is supported. |

Unknown fields are ignored, so clients written for the OpenAI endpoint mostly
work as-is.

The frame rate is not exposed by libmtmd, so the server measures it from the
first completed request (generated frames divided by the audio duration it
produced) and uses the measured value afterwards. The first request falls back
to 12.5 fps. Both shipped models measure exactly 12.5 fps in practice.

## Voices

For Qwen3-TTS the Base model has no voice of its own. It is a *cloning* model:
without a reference clip it invents a speaker for every generation, so if your
client sends a reply one sentence at a time the voice changes at every full stop.
Pass a reference and it stays put:

```
--tts-speaker-file voices\reference.wav
```

Any clean speech works, including a clip this server produced earlier. Qwen
suggest 4 to 10 seconds; measured here across six separate requests, median pitch
wandered over a 79 Hz range with no reference, 37 Hz with a 3-second clip and
17 Hz with a 7-second one. The reference is loaded once at startup and costs
nothing per request.

If you leave it out the server says so on stdout. For Pocket TTS the reference is
not optional and the server exits with an error instead.

### The voice library

One reference clip means one voice. Point the server at a *folder* of them and
each file becomes a voice you can name per request:

```
--tts-voices-dir models\voices
```

`calm.wav` becomes the voice `calm`. `--tts-speaker-file` still works alongside
it and becomes the voice named `default`, so an existing setup keeps behaving
exactly as it did.

| endpoint | does |
|---|---|
| `GET /v1/audio/voices` | Lists the voices, which one is the default, and whether the folder is writable. |
| `POST /v1/audio/speech` with `"voice": "calm"` | Speaks in that voice. Unknown name -> 400 listing the real ones. The reply carries `X-TTS-Voice`. |
| `POST /v1/audio/voices` | `{"name": "...", "data": "<base64 WAV>"}` saves a clip into the folder and offers it immediately. |

An uploaded clip has to be a RIFF/WAVE file, mono or stereo, 3 to 30 seconds. The
name is reduced to letters, digits, `.`, `-` and `_` before it becomes a
filename. A name already in use is a 409, and so is uploading at all when the
server was started without `--tts-voices-dir`.

```sh
curl http://127.0.0.1:8100/v1/audio/voices
curl http://127.0.0.1:8100/v1/audio/speech -H "Content-Type: application/json" \
     -d '{"input":"Hello there","voice":"narration"}' -o out.wav
```

**Switching voice costs nothing measurable.** The model is the same either way -
only the reference waveform changes - and libmtmd derives the speaker
conditioning inside every generation regardless of which clip it is given, so
there is no per-voice state to rebuild. Alternating between two voices measured
355 ms per second of audio against 380 ms for repeating one voice (16 requests
each, CPU build); the difference is smaller than the run-to-run noise, and the
wrong way round. What the server does cache is the *decoded* clip: reading and
resampling a WAV is real work, so each voice is decoded on first use and reused
after that.

That the voices genuinely differ is easy to check, and worth checking, because
sampling is seeded randomly - the same voice does not produce the same bytes
twice. Across 8 samples of one sentence per voice, `default` came out at RMS
0.070 +/- 0.008 and `calm` at 0.021 +/- 0.002: about 10 within-voice standard
deviations apart, with no overlap between the two sets at all.

`setup.ps1` fills `models\voices\` with `default` plus three
[kyutai/tts-voices](https://huggingface.co/kyutai/tts-voices) expresso clips
(`calm`, `happy`, `narration` - two different speakers, three deliveries). It is
idempotent: a voice already on disk is left alone.

## Runaways

Qwen3-TTS sometimes misses its end-of-speech token and fills the rest of its
budget with breathing sounds. In my testing this happened to roughly 1 in 30
short utterances. Left alone it can run to 41 seconds of heavy breathing for a
one-word reply.

The server stops at 512 frames unless you say otherwise, which is about 41
seconds; `-n` moves that ceiling. It does not size a budget per utterance for
you, so a client that cares should send `max_frames` (or `max_seconds`, which the
server converts for you) on each request. Mine sends
`min(512, (words + digits) * 14 + 30)`, sized so real speech never gets cut Ã¢â‚¬â€
digits count as words because "1,085" is five spoken words. If your client cares
about tight audio, trimming trailing near-silence on your side is a cheap extra
safety net.

## Multi-GPU machines

`--device` picks the GPU for the language model, but the audio projector grabs
GPU 0 no matter what you pass. Set the environment variable
`MTMD_BACKEND_DEVICE` (for example `CUDA1`) to move it. Without this you get a
surprise 2 GB on a card you thought was free.

`CUDA_VISIBLE_DEVICES` is read when a process starts, so set it separately for
each server rather than once for the shell. `package\start-voice-assistant.ps1`
does this: it pins the language model to the card named by `gpuIndex` in
`config.local.json` and hides every GPU from the speech server.

## Full voice chain: audio in, spoken reply out

`scripts/voice-chat.py` wires this server to a llama-server running an
audio-capable multimodal model, so a WAV goes in and a spoken WAV comes back. It
needs only the standard library (`requests` is used if present). It is the
cross-platform equivalent of `package\talk.ps1`.

Start the two servers. The TTS server is happy on CPU; give the language model
the GPU:

```
build\bin\Release\llama-tts-server.exe -m models\pocket-tts-en.gguf --mmproj models\mmproj-pocket-tts-en.gguf --tts-speaker-file voices\default_voice.wav --port 8100
```

```
set CUDA_VISIBLE_DEVICES=0
llama-server.exe -m gemma-4-E4B-it-Q8_0.gguf --mmproj mmproj-BF16.gguf -ngl 99 -c 8192 --reasoning off --port 8090
```

`--reasoning off` matters for a voice loop. Gemma 4 is a thinking model, and left
on it spends the whole token budget in `reasoning_content` and returns an empty
`content`, which the TTS server then rejects as an empty `input`. The
per-request `chat_template_kwargs` and `reasoning_budget` fields did not override
this; the server flag did.

Then:

```
python scripts\voice-chat.py question.wav -o reply.wav
```

The script base64-encodes the WAV into an OpenAI-style `input_audio` content
part, asks the model to answer as a voice assistant, sends the text reply to
`POST /v1/audio/speech` with a `max_seconds` cap, and writes `reply.wav`. Useful
flags: `--llm-url`, `--tts-url`, `--prompt`, `--system`, `--max-seconds`,
`--voice`, `--text-only`. `package\talk.ps1` takes `-Voice` for the same thing.

### The same chain over HTTP

`scripts/webui-server.py` is that chain with a browser in front of it. Run it
next to the two servers (it reads `package/config.local.json` for the ports):

```
python scripts\webui-server.py --port 8123
```

| endpoint | what it does |
|---|---|
| `GET /` | the page in `webui/` |
| `GET /api/health` | both backends, aggregated: `{"llm":{"ok":true,...},"tts":{...},"ok":true}` |
| `POST /api/chat` | `{sessionId, turnId, audio: <base64 wav>, text, voice}` in, server-sent events out |
| `POST /api/interrupt` | `{sessionId, turnId}` - stop that reply now. What barge-in calls |
| `GET /api/audio/<id>` | one synthesised sentence, as a WAV |
| `GET /api/voices` | the speech server's voice library, passed straight through |
| `POST /api/voices` | `{name, data}` - adds a voice; the speech server does the validating |
| `POST /api/speak` | `{text, voice}` in, one WAV out. What the preview buttons use. |
| `POST /api/clear` | `{sessionId}` - forget that conversation |

Every `/api/chat` event is one `data:` line of JSON with a `type`:

```
session   {sessionId, turnId}             the ids to send with the next turn
start     {firstTokenMs}                  the model has begun writing
delta     {text}                          a token or two of the reply
sentence  {index, text}                   a finished sentence, now queued for speech
audio     {index, url, seconds, ttsMs, atMs}   that sentence, spoken
error     {message, index?}               one sentence failed, or the stream did
done      {text, sentences, firstTokenMs, firstAudioMs, llmMs, totalMs,
           interrupted, ok}
transcript {turnId, text}                 what the spoken turn said, after the
                                          fact - the last event, if it comes
```

Deltas and audio events interleave, because the speech server is already working
on sentence one while the model writes sentence two. History is kept in memory
per `sessionId`; the audio of older turns is dropped from the context, the text
is kept.

`done` is not the end of the stream. A turn that arrived as audio may be
followed by one `transcript` event carrying what the model heard in it, so a
client must keep reading until the stream closes rather than hanging up on
`done`. It is optional in every sense: it does not come for typed turns, for
interrupted ones, when the transcription fails, or when a newer turn for that
session started first - in which case the one in flight is cancelled outright,
so the next question is never queued behind it. `TRANSCRIBE_SPOKEN` at the top
of `scripts/webui-server.py` switches it off; nothing else changes.

#### Interrupting a turn

`turnId` is chosen by the client and echoed in the `session` event; if the
client does not send one the server invents it, which costs nothing but means
that turn cannot be aimed at.

```
POST /api/interrupt
{"sessionId": "...", "turnId": "..."}     -> 200 {"ok":true,"sessionId":...,
                                                  "turnId":...,"stopped":1}
```

`stopped` is how many live turns were found and told to stop: `1` normally, `0`
if the reply had already finished, which is not an error - interrupting is a
race with the assistant finishing and either outcome is fine. Omitting `turnId`
stops whatever that session has running. The call takes a couple of
milliseconds; it sets a flag and returns, it does not wait for the turn to
unwind.

The streaming loop checks that flag between tokens and between sentences. When
it is set it stops reading from the language model and closes the connection to
it, sentences already queued for speech are dropped rather than synthesised, and
the partial reply is stored in the session history with an em dash appended -
what was said, not what was going to be said. `done` then carries
`interrupted: true` and `ok: false`. A browser that simply hangs up mid-stream
gets the same treatment: the first failed write marks the turn dead and sets the
same flag.

---

## Credits

- **[llama.cpp](https://github.com/ggml-org/llama.cpp)** and its TTS work, merged via PR #26254, by its authors. This project is a patch on top of it.
- **[Kyutai](https://kyutai.org/)** for [Pocket TTS](https://huggingface.co/kyutai/pocket-tts) and the [tts-voices](https://huggingface.co/kyutai/tts-voices) collection.
- **Google** for [Gemma 4](https://huggingface.co/google/gemma-4-E4B-it), the model that does the listening and thinking.
- **[Unsloth](https://huggingface.co/unsloth)** for the Gemma 4 GGUF quants, including the UD series that makes the smaller-card path possible.

## License

MIT. See [LICENSE](LICENSE) Ã¢â‚¬â€ it carries both the ggml authors' copyright, since
this builds on their work, and mine for the parts that are new here.

The models are under their own licences, which are not MIT: check the Gemma
terms and Kyutai's model cards before you ship anything built on them.

