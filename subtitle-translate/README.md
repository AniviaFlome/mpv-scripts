# Subtitle Translate

mpv script that translates subtitles on screen. Hover a word for a dictionary popup, or show a translation panel.

## Dependencies

- `curl`, `ffmpeg`
- `tesseract`, `rapidocr-onnxruntime`, `easyocr`, `paddleocr` (optional)

## Keys

| Key | Action |
| --- | --- |
| `Ctrl+t` | Open Mode & Quick-Actions OSD GUI (`1`–`5` jump directly to modes, plus quick actions) |
| `Ctrl+o` | OCR current frame (hardsubs / bitmap subs); press again to hide |
| `Ctrl+O` | Toggle auto-OCR mode (activates automatically on subtitle change) |
| `Ctrl+r` | Pin the on-demand panel until the subtitle changes |
| `Ctrl+p` | Session-only settings menu |
| `Ctrl+d` | Dictionary search |
| `Ctrl+g` | Free-text translation |

### Mode & Quick-Actions GUI (`Ctrl+t`)

- Press `1`–`5` or click a row to switch directly to `off`, `dict`, `ondemand`, `always`, or `ocr`.
- Use `j`/`k`, arrow keys, or mouse wheel to move, `Enter`/`Space` to activate, `Esc`/`q`/right-click/outside-click to close.
- Single-key quick actions while open: `s` swap languages, `r` retry current line (bypass cache), `c` copy current translation, `d` dictionary search, `g` free-text translate, `o` one-shot OCR, `m` full settings menu.

### Script Messages

- `open-mode-menu`, `cycle-mode`, `set-mode <name>`, `show-translation`
- `open-settings`, `open-search`, `open-translate`
- `ocr-now`, `ocr-check`, `toggle-ocr-mode`
- `swap-languages`, `retry-translation`, `clear-cache`, `copy-translation`

## Options

`~/.config/mpv/script-opts/subtitle-translate.conf`

Keys

| Option | Default | Description |
| --- | --- | --- |
| `key_mode_menu` | `Ctrl+t` | Open Mode & Quick-Actions GUI |
| `key_cycle_mode` | _(empty)_ | Legacy mode cycling (rebindable) |
| `key_dict_box` | `Ctrl+d` | |
| `key_ocr` | `Ctrl+o` | |
| `key_ocr_auto` | `Ctrl+O` | |
| `key_settings_menu` | `Ctrl+p` | |
| `key_show_translation` | `Ctrl+r` | |
| `key_translate_box` | `Ctrl+g` | |

Translation

| Option | Default | Description |
| --- | --- | --- |
| `lang_from` | `en` | |
| `lang_to` | `tr` | |
| `mode_on_start` | `off` | `off` / `dict` / `ondemand` / `always` / `ocr` |
| `provider` | `mymemory` | `mymemory` / `google` / `duckduckgo` / `lingva` / `libretranslate` / `deepl` / `yandex` / `ollama` / `llamacpp` |
| `word_provider` | `cambridge` | `tureng` / `cambridge` / `wiktionary` / `reverso` / `ollama` / `llamacpp` |

Panel

| Option | Default | Description |
| --- | --- | --- |
| `bg_opacity` | `55` | |
| `color_bg` | `#101010` | |
| `color_outline` | `#101010` | |
| `color_text` | `#ffffff` | |
| `font` | `sans-serif` | |
| `margin_y` | `24` | |
| `max_width_percent` | `80` | |
| `outline_width` | `1` | |
| `panel_font_scale` | `0.85` | |
| `position` | `top-center` | |

Hover dictionary

| Option | Default | Description |
| --- | --- | --- |
| `accent` | `#ff5555` | |
| `color_mirror` | `#ffffff` | |
| `hover_backend` | `replica` | `replica` / `native` / `mirror` |
| `mirror_font` | `monospace` | |
| `mirror_font_size` | `30` | |
| `mirror_margin_y` | `56` | |
| `replica_font_size` | `38` | |
| `replica_outline` | `3` | |

Dictionary popup

| Option | Default | Description |
| --- | --- | --- |
| `dict_max_groups` | `4` | |
| `dict_max_lines` | `6` | |
| `dict_max_terms` | `6` | |
| `dict_url_template` | tureng URL | `{word}` placeholder |
| `popup_font_size` | `32` | |
| `popup_offset` | `18` | |
| `popup_padding_x` | `0.35` | |
| `popup_padding_y` | `0.3` | |

Prefetch and cache

| Option | Default | Description |
| --- | --- | --- |
| `cache_dir` | _(empty)_ | |
| `cache_max_entries` | `5000` | |
| `disk_cache` | yes | |
| `prefetch` | yes | |
| `prefetch_all` | no | |
| `prefetch_ahead` | `20` | |
| `prefetch_concurrency` | `2` | |

Debugging

| Option | Default | Description |
| --- | --- | --- |
| `show_hitboxes` | no | |
| `verbose` | no | |

DeepL

| Option | Default | Description |
| --- | --- | --- |
| `deepl_api_key` | _(empty)_ | Pro API key (`:fx` suffix = free tier) |
| `deepl_api_path` | _(empty)_ | Path for the secret |

LibreTranslate

| Option | Default | Description |
| --- | --- | --- |
| `libretranslate_url` | `https://libretranslate.com` | Self-hosted instance |
| `libretranslate_api_key` | _(empty)_ | If the instance needs one |
| `libretranslate_api_path` | _(empty)_ | Path for the secret |

Lingva

| Option | Default | Description |
| --- | --- | --- |
| `lingva_instance` | `https://lingva.ml` | Instance URL |

MyMemory

| Option | Default | Description |
| --- | --- | --- |
| `mymemory_email` | _(empty)_ | Raises anonymous quota |
| `mymemory_email_path` | _(empty)_ | Path for the secret |

Yandex

| Option | Default | Description |
| --- | --- | --- |
| `yandex_api_key` | _(empty)_ | Service-account API key |
| `yandex_api_path` | _(empty)_ | Path for the secret |
| `yandex_folder_id` | _(empty)_ | Folder ID |
| `yandex_folder_id_path` | _(empty)_ | Path for the secret |

Ollama (local or remote LLM)

| Option | Default | Description |
| --- | --- | --- |
| `ollama_url` | `http://127.0.0.1:11434` | Ollama server URL |
| `ollama_model` | _(empty)_ | Model name (e.g. `translategemma:4b`; required or pick in `Ctrl+p`) |
| `ollama_timeout` | `30` | Request timeout in seconds |
| `ollama_keep_alive` | `10m` | Keep model loaded in memory (`0` unloads immediately) |
| `ollama_prompt` | _(empty)_ | Optional prompt template (`{from}`, `{to}`, `{from_code}`, `{to_code}`, `{text}`) |
| `ollama_think` | `no` | Enable model thinking traces (`no` sends `"think":false` for faster output) |
| `ollama_api_key` | _(empty)_ | Optional Bearer token for remote/proxied Ollama |
| `ollama_api_path` | _(empty)_ | Path for the secret |

llama.cpp / OpenAI-compatible local AI (`llama-server`, `llama-swap`, LM Studio, vLLM, LocalAI)

| Option | Default | Description |
| --- | --- | --- |
| `llamacpp_url` | `http://127.0.0.1:8080` | Server URL (trailing `/v1` is handled automatically) |
| `llamacpp_model` | _(empty)_ | Optional model ID (omit for single-model `llama-server`; required or pick in `Ctrl+p` for `llama-swap` / multi-model servers) |
| `llamacpp_timeout` | `30` | Request timeout in seconds (raise e.g. to `90` when `llama-swap` cold-loads large models) |
| `llamacpp_prompt` | _(empty)_ | Optional prompt template (`{from}`, `{to}`, `{from_code}`, `{to_code}`, `{text}`) |
| `llamacpp_think` | `no` | Enable model thinking traces (`no` sends `"chat_template_kwargs":{"enable_thinking":false}`; set `yes` if a strict server rejects it) |
| `llamacpp_api_key` | _(empty)_ | Optional Bearer token for authenticated/proxied servers |
| `llamacpp_api_path` | _(empty)_ | Path for the secret |

`mymemory` (without email), `google`, `duckduckgo`, local `ollama`, and local `llamacpp` need no credentials.

## OCR

`Ctrl+o` runs one-shot OCR on the current frame. `Ctrl+O` (or mode `5` in `Ctrl+t`) enables auto-OCR mode, which automatically detects subtitle changes (both burned-in hardsubs via fast visual change detection and bitmap tracks like PGS/VobSub via subtitle timing events) and translates them continuously.

General

| Option | Default | Description |
| --- | --- | --- |
| `ocr_enabled` | `yes` | |
| `ocr_backend` | `tesseract` | `tesseract` / `custom` / `rapidocr` / `easyocr` / `paddleocr` / `baiduocr` |
| `ocr_daemon` | `yes` | Keep Python OCR models hot in a local Unix-socket worker (stops on mpv exit) |
| `ocr_daemon_idle_timeout` | `3600` | Seconds of inactivity before worker exits (`0` disables idle exit) |
| `ocr_threads` | `4` | ONNX Runtime CPU threads for RapidOCR worker |
| `ocr_model_dir` | _(empty)_ | Optional directory with custom `det.onnx`, `rec.onnx`, `dict.txt` for RapidOCR |
| `ocr_capture_mode` | `auto` | `auto` (subtitles for PGS/VobSub, video for hardsubs) / `video` / `subtitles` |
| `ocr_auto_method` | `analysis` | `analysis` (2-stage stability + diff gating) / `period` (fixed interval) |
| `ocr_auto_interval` | `0.3` | Auto-OCR check interval in seconds |
| `ocr_stable_sim` | `0.80` | Minimum frame-to-frame similarity to consider subtitle stable |
| `ocr_diff_sim` | `0.93` | Similarity threshold below which subtitle is treated as changed |
| `ocr_text_diff` | `2` | Max UTF-8 edit distance treated as OCR jitter (ignored) |
| `ocr_crop_h` | `0.25` | |
| `ocr_scale` | `2` | |
| `ocr_sharpen` | yes | |
| `ocr_lang` | _(empty)_ | Overrides `lang_from` for OCR |
| `ocr_min_chars` | `2` | Drop shorter reads |
| `ocr_max_chars` | `200` | Drop longer reads |
| `ocr_min_alpha_ratio` | `0.5` | Drop symbol soup (`0` disables) |
| `ocr_display_seconds` | `5` | Auto-hide panel in one-shot mode (`0` disables) |

Tesseract only

| Option | Default | Description |
| --- | --- | --- |
| `ocr_psm` | `6` | Segmentation mode |
| `ocr_oem` | `1` | LSTM only |
| `ocr_tessconfig` | _(empty)_ | Extra `-c key=value` opts |
| `ocr_blacklist` | _(empty)_ | Chars tesseract never emits |

EasyOCR

| Option | Default | Description |
| --- | --- | --- |
| `ocr_cuda` | `no` | Use CUDA |

Custom backend

| Option | Default | Description |
| --- | --- | --- |
| `ocr_command` | _(empty)_ | CLI (`{image}`, `{lang}` placeholders) |

Baidu OCR (cloud account needed)

| Option | Default | Description |
| --- | --- | --- |
| `baiduocr_api_key` | _(empty)_ | App API Key |
| `baiduocr_api_path` | _(empty)_ | Path for the secret |
| `baiduocr_secret_key` | _(empty)_ | App Secret Key |
| `baiduocr_secret_path` | _(empty)_ | Path for the secret |

## Example config

```ini
provider=mymemory
lang_from=en
lang_to=tr
word_provider=cambridge

position=top-center
panel_font_scale=0.85

popup_font_size=32
accent=#cba6f7
prefetch_concurrency=2

ocr_backend=tesseract
```

## Troubleshooting

Duplicate instances: home-manager `programs.mpv.scripts` bundling plus a
`--script=` worktree flag loads two copies at once (stale overlay wins
races: seeded query, missing suggestions, accent header). Keep one source:
either drop the bundled entry or drop the `--script` flag. Confirm single
load via the terminal line `subtitle-translate vX.Y.Z` (exactly one).
