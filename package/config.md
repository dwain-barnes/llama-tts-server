# config.json, explained

There are two files:

- **`config.json`** ships with the repository and holds the defaults. Nothing
  writes to it, so updating the repository never disturbs your setup.
- **`config.local.json`** is yours. `setup.ps1` creates it and fills in the
  paths it worked out. It is ignored by git. Anything in it wins over
  `config.json`, key by key, so it only needs the settings you actually change.

To change a setting by hand, put it in `config.local.json`:

```json
{
  "gpuIndex": 1,
  "quant": "UD-Q4_K_XL"
}
```

Every path may be absolute or relative to the repository root.

| key | what it does | default |
|---|---|---|
| `gpuIndex` | Which NVIDIA card the language model runs on. Set per process as `CUDA_VISIBLE_DEVICES`, so the two servers never fight over a card. Run `nvidia-smi` to see the numbering. | `0` |
| `llmPort` | Port for `llama-server` (the model that listens and thinks). | `8090` |
| `ttsPort` | Port for `llama-tts-server` (the model that speaks). | `8100` |
| `webUiPort` | Port for the browser front end (`scripts\webui-server.py`), which the launcher starts when Python is installed and then opens in your browser. The page talks only to this port; it never sees `llmPort` or `ttsPort`. | `8123` |
| `quant` | Which Gemma weight file to use: `auto`, `Q8_0`, `UD-Q4_K_XL`, or any other filename suffix present in the Unsloth repo. `auto` picks from free VRAM. | `auto` |
| `contextSize` | Context window passed to `llama-server` as `-c`. | `8192` |
| `llmGpuLayers` | Layers offloaded to the GPU (`-ngl`). `setup.ps1` sets this to `0` when it decides you are running on CPU. | `99` |
| `ttsOnCpu` | Keep the TTS model on the CPU. Pocket TTS runs about 5.8x realtime on CPU, so this leaves the whole GPU for the language model. Set to `false` only if you have VRAM to spare. | `true` |
| `modelsDir` | Where the downloaded weights live. Filled in by `setup.ps1`. | `<repo>\models` |
| `bin.llamaServer` | Full path to `llama-server.exe`. | found by `setup.ps1` |
| `bin.llamaTtsServer` | Full path to the GPU `llama-tts-server.exe`. | found by `setup.ps1` |
| `bin.llamaTtsServerCpu` | Full path to a CPU-only `llama-tts-server.exe`, if you built one as well. Used in preference to the CUDA build when `ttsOnCpu` is true. Optional, and set by hand: without it the CUDA build runs with `-ngl 0` and every GPU hidden, which comes to the same thing. | empty |
| `models.llm` | Gemma weights. | filled in by `setup.ps1` |
| `models.llmMmproj` | Gemma multimodal projector (this is what lets it hear you). | filled in by `setup.ps1` |
| `models.tts` | Pocket TTS weights. | filled in by `setup.ps1` |
| `models.ttsMmproj` | Pocket TTS projector. | filled in by `setup.ps1` |
| `models.voice` | Reference voice WAV. Pocket TTS will not start without one. Swap in any clean 4-10 second clip to change the voice. | filled in by `setup.ps1` |
| `models.voicesDir` | The voice library: a folder of reference WAVs, one voice per file, named after the file. The browser writes new voices here. | `models\voices` next to `models.voice` |
| `pocketTtsLocalSource` | Folder to copy the Pocket TTS GGUFs from, while they are not yet published on Hugging Face. See the TODO in `setup.ps1`. | `I:\models\pocket-tts` |

## Quant tiers used by `auto`

| free VRAM | choice | roughly |
|---|---|---|
| 10 GB or more | `Q8_0` | 7.6 GB of weights, best quality |
| 6 GB or more | `UD-Q4_K_XL` | 4.2 GB of weights, very close in quality |
| less, or no NVIDIA GPU | `UD-Q4_K_XL` on CPU | slow but it works; `llmGpuLayers` is set to `0` |

## Changing the voice

Easiest: open <http://localhost:8123>, click the voice chip at the top right, and
pick a card. That choice is per browser and takes effect on the next message.

To add one, use **Add a voice** in that panel, or drop a WAV into the folder
`models.voicesDir` points at and restart. The filename becomes the voice name, so
`aunt-mary.wav` is the voice `aunt-mary`. Four to ten seconds of clear speech is
plenty; the server accepts 3 to 30. There are several hundred to choose from at
<https://huggingface.co/kyutai/tts-voices>.

`models.voice` is still the fallback the server starts with, offered as the voice
named `default`. Pocket TTS will not start without it.
