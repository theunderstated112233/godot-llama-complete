# llama.cpp Inline Completion for Godot 4

Copilot-style ghost-text code completion in Godot's script editor, using
fill-in-the-middle (FIM) on a local [llama.cpp](https://github.com/ggml-org/llama.cpp) server.

- Uses llama-server's native **`/infill`** endpoint, which applies the model's own FIM
  tokens. It also sends your **other open scripts** as repo-level context (`input_extra`).
  That context is sent in a stable order, so llama.cpp's prompt cache keeps requests fast.
- Optional **OpenAI-compatible `/v1/completions`** backend with a configurable FIM
  template, for servers that don't have `/infill`.
- Suggestions appear as dimmed text at the caret. Typing characters that match the
  suggestion shortens it instead of sending a new request.
- No dock and no buffer rewriting. Accepting a suggestion is a normal insert, and you
  undo it with a single Ctrl+Z.

Tested with Godot 4.7.2 and llama.cpp b13000.

## Install

Copy `addons/llama_complete` into your project's `addons/` folder, then enable
**llama.cpp Inline Completion** in *Project → Project Settings → Plugins*.

## Run a FIM model

You need a model trained for FIM, such as Qwen2.5-Coder. General chat models
usually return nothing. The quickest setup uses llama.cpp's presets, which download
the model and listen on port 8012, the plugin's default:

```sh
llama-server --fim-qwen-1.5b-default   # or --fim-qwen-3b-default / --fim-qwen-7b-default
```

Or point it at your own GGUF:

```sh
llama-server -m qwen2.5-coder-7b-q8_0.gguf --port 8012 -ngl 99 -fa on \
  -ub 1024 -b 1024 --ctx-size 0 --cache-reuse 256
```

## Router mode

llama-server can run as a router that loads and unloads models on demand. You start it
without `-m`, for example `llama-server --models-dir ~/models`. The plugin detects this
automatically.

1. Open the **Llama Complete** panel and pick a model from the **▾** next to *Model*.
   The list shows each model's status (loaded, unloaded, sleeping…). If the model you
   pick isn't loaded, the plugin starts loading it right away.
2. Completion requests include the model and `?autoload=false`. If the router has
   unloaded the model, for example to make room for another one, the request fails
   immediately instead of hanging. The plugin then loads the model with
   `POST /models/load`, shows progress in the status line, and retries the suggestion
   once the model is ready.

Turn off **Load model on demand** if you'd rather load models yourself. Pick a model
trained for FIM (e.g. Qwen2.5-Coder). Test connection reports an error when the
selected model doesn't support infill.

## Keys

| Key | Action |
| --- | --- |
| *(just type)* | A suggestion is requested after a short pause |
| `Alt+\` | Request a suggestion now (configurable) |
| `Tab` | Accept the whole suggestion |
| `Shift+Tab` | Accept the next line |
| `Ctrl+→` (`Option+→` on macOS) | Accept the next word |
| `Esc` | Dismiss |

While Godot's autocomplete popup is open, the suggestion stays visible. Only its first
line is shown (with `…` if there's more), so it doesn't cover the popup. `Tab` accepts
the suggestion and closes the popup, and `Enter` picks the popup item. To give `Tab` to
the popup instead, turn off **Tab beats autocomplete** (`general/tab_accepts_over_popup`).

## Settings panel

The **Llama Complete** tab in the bottom panel shows:

- **Enabled** and **Auto-trigger** toggles.
- A status line: idle, requesting, the latency and token count of the last suggestion,
  or the last error.
- **Test connection**: checks the server is reachable, shows which model it runs, and
  confirms it supports FIM. It also fills the model dropdown from `/v1/models` (or the
  router's model list in router mode). In router mode it loads the selected model first
  if needed.
- Every setting below, grouped by section. Settings that don't apply to the current
  backend are dimmed.

## Settings

Settings are stored in Godot's editor settings, so they apply to every project. You can
also find them under *Editor → Editor Settings → Llama Complete*. That dialog and the
panel always show the same values.

| Setting | Default | Notes |
| --- | --- | --- |
| `general/auto_trigger` | on | Request a suggestion after typing pauses |
| `general/debounce_ms` | 250 | Length of that pause |
| `general/trigger_shortcut` | `Alt+Backslash` | e.g. `Ctrl+Shift+Space` |
| `general/max_line_suffix` | 8 | Don't auto-trigger when more than this many characters follow the caret |
| `general/tab_accepts_over_popup` | on | `Tab` accepts the suggestion even while the autocomplete popup is open |
| `server/backend` | llama.cpp `/infill` | or OpenAI-compatible `/v1/completions` |
| `server/endpoint` | `http://127.0.0.1:8012` | |
| `server/api_key` | | Sent as `Authorization: Bearer` (llama-server `--api-key`) |
| `server/model` | | Required in router mode; optional for a single-model server |
| `server/load_model_on_demand` | on | Router mode: load the selected model when it isn't loaded, then retry |
| `server/fim_template` | Qwen-style | Only used by the `/v1/completions` backend: `{prefix}`, `{suffix}` |
| `context/prefix_lines` / `suffix_lines` | 256 / 64 | Lines around the caret sent to the model |
| `context/include_open_scripts` | on | Send other open scripts as extra context |
| `context/open_scripts_max_chars` | 16000 | Total budget for that context |
| `generation/n_predict` | 128 | Max tokens per suggestion |
| `generation/t_max_prompt_ms` / `t_max_predict_ms` | 500 / 1000 | llama.cpp time limits that keep suggestions fast |
| `generation/temperature` | 0.1 | Only used by the `/v1/completions` backend |
| `debug/log_requests` | off | Print each request, its timing and its result to the Output panel |

FIM templates for other model families (`/v1/completions` backend):

- Qwen2.5-Coder: `<|fim_prefix|>{prefix}<|fim_suffix|>{suffix}<|fim_middle|>`
- DeepSeek-Coder: `<｜fim▁begin｜>{prefix}<｜fim▁hole｜>{suffix}<｜fim▁end｜>`
- StarCoder2 / Codestral-style: `<fim_prefix>{prefix}<fim_suffix>{suffix}<fim_middle>`
- CodeLlama: `<PRE> {prefix} <SUF>{suffix} <MID>`

## Limitations

- Godot's CodeEdit has no API for virtual lines. A multi-line suggestion is drawn on
  top of the lines below the caret until you accept or dismiss it.
- Only works in the script editor (GDScript and other text files). The shader editor
  isn't supported.
