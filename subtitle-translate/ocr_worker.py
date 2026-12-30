#!/usr/bin/env python3
"""Persistent local OCR worker for mpv subtitle-translate.

Keeps Python OCR engines (RapidOCR, EasyOCR, PaddleOCR) warm in memory over a
private Unix domain socket to eliminate multi-second per-frame cold starts.
Exits immediately when mpv closes (POST /shutdown, SIGTERM, or Linux pidfd_open
parent death notification) or after an idle timeout.
"""

import argparse
import errno
import http.server
import json
import os
import select
import signal
import socketserver
import sys
import threading
import time


def _is_cjk_char(ch):
    if not ch:
        return False
    cp = ord(ch)
    return (
        0x3040 <= cp <= 0x30FF  # Hiragana / Katakana
        or 0x3400 <= cp <= 0x9FFF  # CJK Unified Ideographs
        or 0xF900 <= cp <= 0xFAFF  # CJK Compatibility Ideographs
        or 0xAC00 <= cp <= 0xD7AF  # Hangul
    )


def _join_tokens(tokens):
    if not tokens:
        return ""
    out = [tokens[0]]
    for tok in tokens[1:]:
        if not tok:
            continue
        prev = out[-1]
        if prev and _is_cjk_char(prev[-1]) and _is_cjk_char(tok[0]):
            out.append(tok)
        else:
            out.append(" " + tok)
    return "".join(out)


def _sort_boxes_to_text(items):
    """Sort OCR boxes top-to-bottom by text lines, left-to-right within each line.

    Inspired by LunaTranslator's _sort_text_lines so multi-line subtitles keep
    natural reading order.
    """
    entries = []
    for box, text in items:
        if not text:
            continue
        text = str(text).strip()
        if not text:
            continue
        if box is not None and len(box) >= 4:
            try:
                xs = [float(p[0]) for p in box]
                ys = [float(p[1]) for p in box]
                x1, x2 = min(xs), max(xs)
                y1, y2 = min(ys), max(ys)
                entries.append((y1, y2, x1, x2, text))
                continue
            except Exception:
                pass
        entries.append((0.0, 0.0, 0.0, 0.0, text))

    if not entries:
        return ""

    entries.sort(key=lambda e: ((e[0] + e[1]) * 0.5, e[2]))
    lines = []
    for entry in entries:
        y1, y2, x1, x2, text = entry
        yc = (y1 + y2) * 0.5
        h = max(1.0, y2 - y1)
        placed = False
        for line in lines:
            lyc = line["yc"]
            lh = line["h"]
            if abs(yc - lyc) <= max(h, lh) * 0.55:
                line["items"].append(entry)
                n = len(line["items"])
                line["yc"] = (lyc * (n - 1) + yc) / n
                line["h"] = (lh * (n - 1) + h) / n
                placed = True
                break
        if not placed:
            lines.append({"yc": yc, "h": h, "items": [entry]})

    lines.sort(key=lambda l: l["yc"])
    line_texts = []
    for line in lines:
        line["items"].sort(key=lambda e: e[2])
        line_texts.append(_join_tokens([e[4] for e in line["items"]]))
    return " ".join(t for t in line_texts if t)


def _load_image_bgr(image_path, raw_info):
    import numpy as np

    if raw_info:
        w = int(raw_info.get("w", 0))
        h = int(raw_info.get("h", 0))
        stride = int(raw_info.get("stride", 0))
        fmt = str(raw_info.get("format", "bgr0")).lower()
        if w <= 0 or h <= 0 or stride < w * 4:
            raise ValueError("invalid raw frame geometry")
        buf = np.fromfile(image_path, dtype=np.uint8)
        need = h * stride
        if buf.size < need:
            raise ValueError("raw frame file truncated")
        rows = buf[:need].reshape((h, stride))
        pixels = rows[:, : w * 4].reshape((h, w, 4))
        if fmt in ("rgb0", "rgba"):
            bgr = pixels[:, :, [2, 1, 0]]
        elif fmt in ("0rgb", "argb"):
            bgr = pixels[:, :, [3, 2, 1]]
        elif fmt in ("0bgr", "abgr"):
            bgr = pixels[:, :, [1, 2, 3]]
        else:
            # default mpv screenshot-raw format: bgr0 / bgra
            bgr = pixels[:, :, :3]
        return np.ascontiguousarray(bgr)

    try:
        import cv2

        img = cv2.imread(image_path, cv2.IMREAD_COLOR)
        if img is not None:
            return img
    except ImportError:
        pass

    from PIL import Image

    with Image.open(image_path) as im:
        rgb = np.array(im.convert("RGB"))
    return np.ascontiguousarray(rgb[:, :, ::-1])


class EngineManager:
    def __init__(self):
        self._lock = threading.Lock()
        self._key = None
        self._engine = None
        self._engine_kind = None

    def _build_rapidocr(self, cuda, threads, model_dir):
        extra = {}
        if model_dir and os.path.isdir(model_dir):
            det = os.path.join(model_dir, "det.onnx")
            rec = os.path.join(model_dir, "rec.onnx")
            keys = os.path.join(model_dir, "dict.txt")
            if os.path.isfile(det):
                extra["det_model_path"] = det
            if os.path.isfile(rec):
                extra["rec_model_path"] = rec
            if os.path.isfile(keys):
                extra["rec_keys_path"] = keys

        try:
            from rapidocr_onnxruntime import RapidOCR

            kwargs = dict(extra)
            kwargs["use_cls"] = False
            # Match LunaTranslator's dbcrnn.cpp max-side scaling: rapidocr_onnxruntime
            # defaults to det_limit_type="min" (736px), which blows up wide subtitle
            # strips (~1280x180) by 4x to ~5200x736 (~20x slower + fragmented boxes).
            kwargs["det_limit_type"] = "max"
            kwargs["det_limit_side_len"] = 960
            if threads > 0:
                kwargs["intra_op_num_threads"] = threads
            if cuda:
                kwargs["det_use_cuda"] = True
                kwargs["rec_use_cuda"] = True
            try:
                return ("rapidocr_onnxruntime", RapidOCR(**kwargs))
            except TypeError:
                # Older rapidocr_onnxruntime builds may reject optional kwargs
                kwargs.pop("intra_op_num_threads", None)
                kwargs.pop("use_cls", None)
                kwargs.pop("det_limit_type", None)
                kwargs.pop("det_limit_side_len", None)
                return ("rapidocr_onnxruntime", RapidOCR(**kwargs))
        except ImportError:
            pass

        try:
            from rapidocr import RapidOCR

            params = {
                "Global.use_cls": False,
                "Det.limit_type": "max",
                "Det.limit_side_len": 960,
            }
            if threads > 0:
                params["EngineConfig.onnxruntime.intra_op_num_threads"] = threads
            if "det_model_path" in extra:
                params["Det.model_path"] = extra["det_model_path"]
            if "rec_model_path" in extra:
                params["Rec.model_path"] = extra["rec_model_path"]
            if "rec_keys_path" in extra:
                params["Rec.rec_keys_path"] = extra["rec_keys_path"]
            try:
                return ("rapidocr", RapidOCR(params=params))
            except TypeError:
                return ("rapidocr", RapidOCR())
        except ImportError:
            raise ModuleNotFoundError("rapidocr not installed.")

    def _build_easyocr(self, lang, cuda):
        try:
            import easyocr
        except ImportError:
            raise ModuleNotFoundError("easyocr not installed.")
        return ("easyocr", easyocr.Reader([lang or "en"], gpu=bool(cuda), quantize=True))

    def _build_paddleocr(self, lang):
        try:
            from paddleocr import PaddleOCR
        except ImportError:
            raise ModuleNotFoundError(
                "paddleocr not installed. (lang codes vary by version — override with ocr_lang)"
            )
        engine = PaddleOCR(
            lang=lang or "en",
            use_doc_orientation_classify=False,
            use_doc_unwarping=False,
            use_textline_orientation=False,
        )
        return ("paddleocr", engine)

    def _ensure_engine(self, backend, lang, cuda, threads, model_dir):
        key = (backend, lang, bool(cuda), int(threads), model_dir or "")
        if self._key == key and self._engine is not None:
            return self._engine_kind, self._engine
        self._engine = None
        self._key = None
        self._engine_kind = None
        if backend == "rapidocr":
            kind, eng = self._build_rapidocr(cuda, threads, model_dir)
        elif backend == "easyocr":
            kind, eng = self._build_easyocr(lang, cuda)
        elif backend == "paddleocr":
            kind, eng = self._build_paddleocr(lang)
        else:
            raise ValueError(f"unsupported worker backend: {backend}")
        self._key = key
        self._engine = eng
        self._engine_kind = kind
        return kind, eng

    def recognize(self, req):
        backend = str(req.get("backend", ""))
        lang = str(req.get("lang", ""))
        cuda = bool(req.get("cuda", False))
        threads = int(req.get("threads", 4) or 4)
        model_dir = str(req.get("model_dir", "") or "")
        image_path = str(req.get("image_path", ""))
        raw_info = req.get("raw")

        if not image_path or not os.path.isfile(image_path):
            raise FileNotFoundError("capture image missing")

        t0 = time.monotonic()
        with self._lock:
            kind, eng = self._ensure_engine(backend, lang, cuda, threads, model_dir)
            img = _load_image_bgr(image_path, raw_info)

            if kind == "rapidocr_onnxruntime":
                try:
                    res, _ = eng(img, use_cls=False)
                except TypeError:
                    res, _ = eng(img)
                items = []
                for item in res or []:
                    if len(item) >= 2 and item[1]:
                        items.append((item[0], item[1]))
                text = _sort_boxes_to_text(items)
            elif kind == "rapidocr":
                res = eng(img, use_cls=False)
                boxes = getattr(res, "boxes", None)
                txts = getattr(res, "txts", None)
                if txts is not None:
                    items = []
                    for i, txt in enumerate(txts):
                        box = boxes[i] if boxes is not None and i < len(boxes) else None
                        items.append((box, txt))
                    text = _sort_boxes_to_text(items)
                else:
                    text = ""
            elif kind == "easyocr":
                rgb = img[:, :, ::-1]
                res = eng.readtext(rgb, detail=1)
                items = [(item[0], item[1]) for item in (res or []) if len(item) >= 2 and item[1]]
                text = _sort_boxes_to_text(items)
            elif kind == "paddleocr":
                res = eng.predict(img)
                parts = []
                for page in res or []:
                    if isinstance(page, dict):
                        for txt in page.get("rec_texts", []) or []:
                            if txt:
                                parts.append(str(txt))
                text = " ".join(parts)
            else:
                text = ""

        elapsed_ms = int((time.monotonic() - t0) * 1000)
        return text, elapsed_ms


class ThreadingUnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True


def _make_handler(manager, touch_fn, shutdown_fn):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            # Keep stderr clean unless fatal
            return

        def _send_json(self, code, payload):
            raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self):
            touch_fn()
            if self.path == "/health":
                self._send_json(200, {"ok": True, "pid": os.getpid()})
                return
            self._send_json(404, {"ok": False, "error": "not found"})

        def do_POST(self):
            touch_fn()
            if self.path == "/shutdown":
                self._send_json(200, {"ok": True})
                shutdown_fn()
                return
            if self.path != "/ocr":
                self._send_json(404, {"ok": False, "error": "not found"})
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                self._send_json(400, {"ok": False, "error": "invalid Content-Length"})
                return
            try:
                if length <= 0 or length > 1024 * 1024:
                    self._send_json(400, {"ok": False, "error": "invalid request size"})
                    return
                body = self.rfile.read(length)
                req = json.loads(body.decode("utf-8"))
                if not isinstance(req, dict):
                    self._send_json(400, {"ok": False, "error": "invalid JSON object"})
                    return
                text, elapsed_ms = manager.recognize(req)
                self._send_json(200, {"ok": True, "text": text, "elapsed_ms": elapsed_ms})
            except Exception as exc:
                msg = str(exc).strip() or exc.__class__.__name__
                low = msg.lower()
                if "onednn" in low or "convertpirattribute" in low:
                    msg += (
                        " [CPU oneDNN bug in this paddlepaddle build — use ocr_backend=rapidocr on CPU, "
                        "or a GPU build for paddleocr]"
                    )
                self._send_json(500, {"ok": False, "error": msg})

    return Handler


def _parent_watchdog(parent_pid, stop_event, server, idle_timeout, last_activity_fn):
    pidfd = None
    if parent_pid > 1 and hasattr(os, "pidfd_open"):
        try:
            pidfd = os.pidfd_open(parent_pid, 0)
        except ProcessLookupError:
            stop_event.set()
            threading.Thread(target=server.shutdown, daemon=True).start()
            return
        except OSError as exc:
            if exc.errno == errno.ESRCH:
                stop_event.set()
                threading.Thread(target=server.shutdown, daemon=True).start()
                return
            pidfd = None
    try:
        while not stop_event.is_set():
            if pidfd is not None:
                try:
                    ready, _, _ = select.select([pidfd], [], [], 1.0)
                    if ready:
                        break
                except OSError:
                    break
            else:
                if parent_pid > 1:
                    if os.getppid() != parent_pid:
                        try:
                            os.kill(parent_pid, 0)
                        except ProcessLookupError:
                            break
                        except PermissionError:
                            pass
                        else:
                            # Reparented while original pid still exists (or reused); exit if ppid changed from initial
                            if os.getppid() != parent_pid:
                                break
                    else:
                        try:
                            os.kill(parent_pid, 0)
                        except ProcessLookupError:
                            break
                        except PermissionError:
                            pass
                stop_event.wait(0.5)
            if idle_timeout > 0 and (time.monotonic() - last_activity_fn()) >= idle_timeout:
                break
    finally:
        if pidfd is not None:
            try:
                os.close(pidfd)
            except OSError:
                pass
    stop_event.set()
    threading.Thread(target=server.shutdown, daemon=True).start()


def main():
    parser = argparse.ArgumentParser(description="Persistent OCR worker for mpv subtitle-translate")
    parser.add_argument("--socket", required=True, help="Unix domain socket path")
    parser.add_argument("--parent-pid", type=int, default=0, help="Parent mpv PID to monitor")
    parser.add_argument("--idle-timeout", type=float, default=3600.0, help="Idle exit timeout in seconds (0 disables)")
    args = parser.parse_args()

    sock_path = args.socket
    parent_pid = args.parent_pid if args.parent_pid > 0 else os.getppid()
    idle_timeout = max(0.0, float(args.idle_timeout))

    if os.path.lexists(sock_path):
        try:
            os.unlink(sock_path)
        except OSError:
            pass

    os.umask(0o077)
    last_activity = [time.monotonic()]
    stop_event = threading.Event()
    manager = EngineManager()

    def touch():
        last_activity[0] = time.monotonic()

    server_ref = [None]

    def request_shutdown():
        stop_event.set()
        srv = server_ref[0]
        if srv is not None:
            threading.Thread(target=srv.shutdown, daemon=True).start()

    handler = _make_handler(manager, touch, request_shutdown)
    server = ThreadingUnixHTTPServer(sock_path, handler)
    server_ref[0] = server
    try:
        os.chmod(sock_path, 0o600)
    except OSError:
        pass

    def on_signal(_signum, _frame):
        request_shutdown()

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    watchdog = threading.Thread(
        target=_parent_watchdog,
        args=(parent_pid, stop_event, server, idle_timeout, lambda: last_activity[0]),
        daemon=True,
    )
    watchdog.start()

    try:
        server.serve_forever(poll_interval=0.2)
    finally:
        stop_event.set()
        try:
            server.server_close()
        except OSError:
            pass
        try:
            if os.path.exists(sock_path):
                os.unlink(sock_path)
        except OSError:
            pass


if __name__ == "__main__":
    main()
