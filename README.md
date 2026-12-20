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

You need a model whose GGUF has FIM tokens and that handles FIM well. Coder models
such as Qwen2.5-Coder are the safe choice. Recent general Qwen models (tested:
Qwen3.8-27B) also work, and you can use them for both suggestions and Ctrl+I chat
mode. Models without FIM training usually return nothing; **Test connection** tells
you whether `/infill` is supported. The quickest setup uses llama.cpp's presets, which download
the model and listen on port 8012, the plugin's default:

```sh
llama-server --fim-qwen-1.5b-default   # or --fim-qwen-3b-default / --fim-qwen-7b-default
```

Or point it at your own GGUF:

```sh
llama-server -m qwen2.5-coder-7b-q8_0.gguf --port 8012 -ngl 99 -fa on \
  -ub 1024 -b 1024 --ctx-size 0 --cache-reuse 256
```

## Inline edit (Ctrl+I)

This works like Copilot's inline chat. Press `Ctrl+I` in the script editor, type what
you want, and press `Enter`.

- **No selection:** code is generated at the caret and shown as a normal suggestion.
  `Tab` accepts it, `Esc` discards it.
- **With a selection:** the selected lines are rewritten. You see a diff: the old lines
  are tinted red and the new ones green. `Tab` (or `Ctrl+Enter`) applies it, `Esc`
  discards it, and a single `Ctrl+Z` undoes an applied rewrite.
- In the prompt, `↑`/`↓` recall earlier instructions, and `Esc` cancels (including a
  request that's still running).

There are two ways to generate (**Generate with** in the panel):

- **FIM model (default):** your instruction is placed in the code as a comment, and the
  same FIM model used for suggestions writes the code. This works well with base coder
  models such as `--fim-qwen-*`.
- **Chat model:** uses `/v1/chat/completions`. You need an instruct model (e.g.
  Qwen2.5-Coder-7B-Instruct); base models tend to rewrite the whole file or invent
  functions. In router mode, set **Chat model** to the instruct model and keep **Model**
  on the FIM one.

`Ctrl+I` is also Godot's *Auto Indent*. While the plugin is enabled, the plugin takes
it. Change **Shortcut** under *Inline edit* if you want Auto Indent back on `Ctrl+I`.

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
| `Ctrl+I` | Inline edit: generate or rewrite code from an instruction (configurable) |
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

- **Enabled**, **Auto-trigger** and **Tab beats autocomplete** toggles.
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
| `generation/n_predict` | 512 | Max tokens per suggestion; the model usually stops earlier at the end of the block |
| `generation/t_max_prompt_ms` / `t_max_predict_ms` | 500 / 3000 | llama.cpp time limits that keep suggestions fast |
| `generation/temperature` | 0.1 | Only used by the `/v1/completions` backend |
| `inline/shortcut` | `Ctrl+I` | Opens the inline edit prompt |
| `inline/mode` | FIM model | FIM (instruction as comment) or Chat (`/v1/chat/completions`) |
| `inline/chat_model` | | Model for Chat mode; empty = **Model** |
| `inline/max_tokens` | 512 | Max tokens per inline edit |
| `inline/temperature` | 0.2 | Chat mode and the `/v1/completions` backend |
| `inline/disable_thinking` | on | Chat mode: send `enable_thinking=false` so reasoning models answer right away (~1 s instead of ~11 s on Qwen3.8-27B) |
| `inline/timeout_s` | 120 | Inline edits can be long; a router may need to load the model |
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

## License

MIT; see [LICENSE](LICENSE). A copy is included in `addons/llama_complete/` so it travels with the addon.
