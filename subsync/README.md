# Subsync

Multi-backend subtitle synchronizer for mpv with an interactive ASS OSD overlay GUI (`autosubsync-mpv` style).

## Features

- **Multiple sync backends** (configurable default + live switching in the OSD menu):
  - **`suba`** — Whisper + multi-cut alignment (default for audio sync)
  - **`alass`** — Fast Rust dynamic programming aligner (default for subtitle-to-subtitle sync; preserves `.ass`/`.ssa` styling)
  - **`ffsubsync`** — VAD + FFT aligner (supports `--vad silero`, `--vad fused`, `--gss`, etc.)
  - **`auto`** — Automatically selects the first available backend (`suba` → `alass` → `ffsubsync` for audio; `alass` → `ffsubsync` for sub-to-sub)
- **External & embedded text subtitles** — Automatically extracts embedded `.srt`/`.ass`/`.vtt` tracks via `ffmpeg` and rejects bitmap subtitles cleanly.
- **Multi-audio support** — Extracts the selected audio track when a non-first audio stream is active.
- **Manual 2-point sync** — Computes both `sub-delay` and `sub-speed` to fix linear FPS drift without external tools.
- **Non-destructive by default** — Loads synced subtitles from a temp file with one-key **Save** and **Revert** actions, plus **Cancel** for in-flight jobs.

## Default Keybinds

- `n` — Open/close the Subsync OSD menu
- `Alt+n` — Quick-sync active subtitle to audio

Inside the boxed OSD menu (`autosubsync-mpv` style):
- `j` / `DOWN` / `WHEEL_DOWN`, `k` / `UP` / `WHEEL_UP` — Move selection
- `ENTER` / `SPACE` / `MBTN_LEFT` / `RIGHT` / `l` — Activate item
- `LEFT` / `h` — Go back / close
- `1`–`9` — Jump to and activate item
- `ESC` / `MBTN_RIGHT` / `q` / `n` — Go back / close menu

## Options (`script-opts/subsync.conf`)

| Option | Default | Description |
| :--- | :--- | :--- |
| `key_menu` | `n` | Key to toggle OSD menu (empty disables) |
| `key_quick_sync` | `Alt+n` | Key to run audio sync immediately |
| `key_cancel` | `""` | Key to cancel a running sync |
| `audio_engine` | `suba` | `suba` / `alass` / `ffsubsync` / `auto` / `ask` |
| `sub_engine` | `alass` | `alass` / `ffsubsync` / `auto` / `ask` |
| `ffmpeg_path` | `ffmpeg` | Path to `ffmpeg` binary |
| `suba_path` | `suba` | Path to `suba` binary |
| `alass_path` | `""` | Path to `alass` (auto-detects `alass-cli` then `alass`) |
| `ffsubsync_path` | `ffsubsync` | Path to `ffsubsync` binary |
| `suba_model` | `""` | Optional Whisper model for `suba` (`-m`) |
| `suba_duration` | `0` | Optional analysis duration in seconds (`-d`) |
| `suba_threshold` | `0` | Optional similarity threshold (`--threshold`) |
| `alass_split_penalty` | `0` | Optional split penalty (`--split-penalty`) |
| `alass_no_splits` | `no` | Disable split detection (`--no-splits`) |
| `ffsubsync_vad` | `""` | Optional VAD (`webrtc` / `silero` / `fused` / `auditok`) |
| `ffsubsync_max_offset` | `0` | Optional `--max-offset-seconds` |
| `ffsubsync_gss` | `no` | Enable golden-section search (`--gss`) |
| `save_mode` | `temp` | `temp` / `beside` / `overwrite` |
| `extract_selected_audio` | `yes` | Extract active audio track when non-first audio is selected |
| `unload_old_sub` | `no` | Remove previous subtitle track after loading synced track |
| `verbose` | `no` | Log executed commands to mpv console |
| `pos_x` / `pos_y` | `50` / `50` | Boxed menu position on 1280×720 virtual canvas |
| `rect_width` / `rect_height` | `420` / `40` | Menu row box dimensions |
| `font` | `sans-serif` | OSD menu font |
| `font_size` | `22` | OSD menu font size |
| `accent` | `#cba6f7` | Active row fill & title accent (`#RRGGBB`) |
| `inactive_color` | `#313244` | Inactive row background (`#RRGGBB`) |
| `border_color` | `#11111b` | Box border color (`#RRGGBB`) |
| `text_color` / `active_text_color` | `#cdd6f4` / `#11111b` | Row text colors (`#RRGGBB`) |
