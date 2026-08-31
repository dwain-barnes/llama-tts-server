# Set it up (Windows)

You need a Windows PC. An NVIDIA graphics card makes it fast; without one it
still works, just slowly. Nothing you say ever leaves the machine.

There are three steps and you only do the first two once.

## 1. Get the two programs

The assistant is built on llama.cpp, which you compile once. Follow
[Build it yourself](../README.md#build-it-yourself) in the main README, then
either:

- copy `llama-server.exe`, `llama-tts-server.exe` and every `.dll` beside them
  into a folder called `bin` next to this file, **or**
- create `config.local.json` next to this file and put the full paths in it:

  ```json
  { "bin": { "llamaServer": "C:\\src\\llama.cpp\\build\\bin\\Release\\llama-server.exe",
             "llamaTtsServer": "C:\\src\\llama.cpp\\build\\bin\\Release\\llama-tts-server.exe" } }
  ```

If prebuilt binaries are available for your release, unzip them into `bin` and
skip the compiling.

## 2. Double-click `Setup.bat`

It looks at your graphics card, picks weights that will fit, downloads about
8 GB the first time, and writes the answers into `config.local.json`. Run it again any
time; it skips whatever you already have.

It also fills `..\models\voices\` with four starter voices - `default`, `calm`,
`happy` and `narration`. That folder is the voice library; anything you drop in
it becomes a voice.

Want to see what it would do without downloading anything?

```powershell
.\setup.ps1 -DryRun
```

## 3. Double-click `Start Voice Assistant.bat`

It starts both models, warms them up, and prints **READY**. That takes about a
minute the first time. Leave that window open.

If you have Python installed it also starts the browser front end and opens
<http://localhost:8123>. Hold the big mic button, speak, let go, and the answer
comes back out loud. No Python? The window says so and carries on - `talk.ps1`
below does not need it. To skip the browser entirely:

```powershell
.\start-voice-assistant.ps1 -NoWebUi
```

Then, in a second PowerShell window in this folder:

```powershell
.\talk.ps1
```

Press Enter, say something, press Enter again. It answers out loud.

Already have a recording?

```powershell
.\talk.ps1 -InputWav C:\path\to\question.wav
```

## Changing the voice

In the browser, the chip at the top right names the voice that will speak next.
Click it to open the voice library: a card for each voice with a preview button,
and an **Add a voice** card that records about ten seconds from your microphone
(or takes a WAV you already have), names it, and adds it without a restart. Your
pick is remembered.

From PowerShell, name it directly:

```powershell
.\talk.ps1 -Voice narration
```

To see what is there:

```powershell
(Invoke-RestMethod http://127.0.0.1:8100/v1/audio/voices).voices.name
```

Press Ctrl+C in the first window when you are finished. Both servers shut down.

## When something goes wrong

| what you see | what it means |
|---|---|
| "Port 8090 is already in use" | An older copy is still running. Close its window, or change the port in `config.local.json`. |
| "The model replied with nothing at all" | The `--reasoning off` flag went missing. Start from the `.bat` file, which always sets it. |
| "No usable NVIDIA GPU found" | Either you have no NVIDIA card, or its driver is not installed. It will fall back to CPU and be slow. |
| "the thinking model stopped unexpectedly" | Look in `logs\llm.err.log`. Usually out of video memory: run `setup.ps1 -Quant UD-Q4_K_XL`. |
| The browser page says "server unreachable" | The launcher window is closed or still starting. The pills go green as soon as both models answer. |
| The browser will not give the page a microphone | Use `http://localhost:8123`, not the machine's IP - browsers only allow microphone access on localhost or HTTPS. |
| "a voice named ... already exists" | Pick another name, or delete the WAV from `..\models\voices\`. |
| A new voice is refused for its length | The clip has to be between 3 and 30 seconds of RIFF/WAVE audio. |
| Recording does nothing | ffmpeg is missing. `winget install Gyan.FFmpeg`, or record in Windows Sound Recorder and use `-InputWav`. |
| Setup cannot find the speech model | The Pocket TTS GGUFs are not on Hugging Face yet. See the note in the main README. |

Everything the two servers print goes to `logs\`.

## Files here

| file | what it is |
|---|---|
| `Setup.bat` / `setup.ps1` | one-time setup: hardware check, model download, config |
| `Start Voice Assistant.bat` / `start-voice-assistant.ps1` | starts, warms and supervises both servers |
| `Talk.bat` / `talk.ps1` | record, ask, hear the answer |
| `..\webui\` + `..\scripts\webui-server.py` | the browser front end, started for you when Python is present |
| `..\models\voices\` | the voice library - one WAV per voice, written by setup and by the browser |
| `config.json` | shipped defaults, never written to |
| `config.local.json` | your settings, written by setup, ignored by git |
| `config.md` | what every setting does |
| `common.ps1` | shared helpers, not run directly |


