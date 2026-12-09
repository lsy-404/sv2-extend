#!/usr/bin/env python3
"""Remote Render reference server (protocol v1), standard library only.

Content key canonicalization (clients must match byte for byte):
  * Input is the segment object without its "key" field.
  * Objects: keys sorted by UTF-8 byte order (code point order), emitted as
    {"k":v,...}; arrays as [a,b,...]; no whitespace anywhere.
  * Numbers: rounded to 6 decimals, printed fixed-point with trailing zeros
    and a dangling "." removed, never an exponent; integer-valued numbers have
    no fraction ("13.0" -> "13"); "-0" -> "0".
  * Strings: JSON escaping of '"' and '\\', \\b \\f \\n \\r \\t, other control
    characters < 0x20 as \\u00xx (lowercase hex); everything else, including
    non-ASCII, raw UTF-8.
  * true / false / null as in JSON.
  * Hash: 64-bit FNV-1a (offset 0xcbf29ce484222325, prime 0x100000001b3) over
    the UTF-8 bytes of the canonical string; key = "v1-" + 16 lowercase hex.
"""
import argparse
import bisect
import io
import json
import math
import re
import struct
import threading
import time
import uuid
import wave
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

SAMPLE_RATE = 48000
PAD = 0.1
MAX_BODY = 64 * 1024
SESSION_TTL = 3600
MAX_WAIT = 5.0
INFO = {
    "protocol": 1,
    "voices": [{"id": "ref.sine", "name": "Reference Sine", "language": "any"}],
    "sampleRate": SAMPLE_RATE,
    "phraseGapSeconds": 0.3,
    "maxSegmentSeconds": 12,
    "maxSegmentNotes": 128,
}


def canon_number(x):
    s = f"{x:.6f}".rstrip("0").rstrip(".")
    return "0" if s in ("", "-0") else s


def canon(v):
    if v is True:
        return "true"
    if v is False:
        return "false"
    if v is None:
        return "null"
    if isinstance(v, (int, float)):
        return canon_number(v)
    if isinstance(v, str):
        return json.dumps(v, ensure_ascii=False)
    if isinstance(v, list):
        return "[" + ",".join(canon(x) for x in v) + "]"
    if isinstance(v, dict):
        return "{" + ",".join(
            json.dumps(k, ensure_ascii=False) + ":" + canon(v[k]) for k in sorted(v, key=lambda k: k.encode("utf-8"))
        ) + "}"
    raise ValueError("unsupported value")


def content_key(segment):
    data = canon({k: v for k, v in segment.items() if k != "key"}).encode("utf-8")
    h = 0xCBF29CE484222325
    for b in data:
        h = ((h ^ b) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"v1-{h:016x}"


class ApiError(Exception):
    def __init__(self, status, code, message):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


def validate(seg):
    try:
        if not isinstance(seg, dict) or not isinstance(seg.get("key"), str):
            raise ValueError("segment must be an object with a key")
        if not isinstance(seg.get("voice"), dict) or not isinstance(seg["voice"].get("id"), str):
            raise ValueError("voice.id is required")
        for f in ("start", "end"):
            if isinstance(seg.get(f), bool) or not isinstance(seg.get(f), (int, float)):
                raise ValueError(f + " must be a number")
        if seg["end"] <= seg["start"]:
            raise ValueError("end must be after start")
        notes = seg.get("notes")
        if not isinstance(notes, list) or not notes:
            raise ValueError("notes must be a non-empty array")
        for n in notes:
            for f in ("start", "end", "pitch"):
                if isinstance(n.get(f), bool) or not isinstance(n.get(f), (int, float)):
                    raise ValueError("note." + f + " must be a number")
        for pts in (seg.get("parameters") or {}).values():
            for p in pts:
                if len(p) != 2 or not all(isinstance(c, (int, float)) for c in p):
                    raise ValueError("curve points must be [seconds, value]")
    except (ValueError, AttributeError, TypeError) as e:
        raise ApiError(400, "INVALID_SEGMENT", str(e))


class Curve:
    def __init__(self, points, default=0.0):
        pts = sorted((float(t), float(v)) for t, v in points or [])
        self.t = [p[0] for p in pts]
        self.v = [p[1] for p in pts]
        self.default = default

    def at(self, t):
        if not self.t:
            return self.default
        i = bisect.bisect_right(self.t, t)
        if i == 0:
            return self.v[0]
        if i == len(self.t):
            return self.v[-1]
        t0, t1 = self.t[i - 1], self.t[i]
        w = (t - t0) / (t1 - t0) if t1 > t0 else 1.0
        return self.v[i - 1] + (self.v[i] - self.v[i - 1]) * w


HARMONICS = (1.0, 0.5, 0.33, 0.25)


def render_sine(seg):
    ws = seg["start"] - PAD
    n = max(1, round((seg["end"] + PAD - ws) * SAMPLE_RATE))
    params = seg.get("parameters") or {}
    pitch_delta, loudness = Curve(params.get("pitchDelta")), Curve(params.get("loudness"))
    buf = [0.0] * n
    ramp = 0.02
    for note in seg["notes"]:
        i0 = max(0, int((note["start"] - ws) * SAMPLE_RATE))
        i1 = min(n, int((note["end"] - ws) * SAMPLE_RATE))
        phase = 0.0
        for i in range(i0, i1):
            t = ws + i / SAMPLE_RATE
            cents = pitch_delta.at(t)
            freq = 440.0 * 2.0 ** ((note["pitch"] - 69 + cents / 100.0) / 12.0)
            phase += 2.0 * math.pi * freq / SAMPLE_RATE
            env = min(1.0, (t - note["start"]) / ramp, (note["end"] - t) / ramp)
            if env <= 0:
                continue
            gain = 10.0 ** (loudness.at(t) / 20.0)
            s = sum(a * math.sin(phase * (h + 1)) for h, a in enumerate(HARMONICS))
            buf[i] += 0.2 * env * gain * s
    pcm = struct.pack(f"<{n}h", *(int(max(-1.0, min(1.0, x)) * 32767) for x in buf))
    out = io.BytesIO()
    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SAMPLE_RATE)
        w.writeframes(pcm)
    return out.getvalue(), {"offset": -PAD, "duration": n / SAMPLE_RATE, "sampleRate": SAMPLE_RATE, "channels": 1}


class Session:
    def __init__(self, sid):
        self.sid = sid
        self.last = time.time()
        self.tracks = {}  # trackId -> [declared keys]
        self.contents = {}  # key -> segment
        self.pending = set()  # (trackId, key) queued or rendering
        self.events = []
        self.seq = 0
        self.cond = threading.Condition()

    def emit(self, **event):
        with self.cond:
            self.seq += 1
            self.events.append({"seq": self.seq, **event})
            self.cond.notify_all()


class State:
    def __init__(self, delay):
        self.delay = delay
        self.lock = threading.Lock()
        self.sessions = {}
        self.audio = {}  # key -> (wav bytes, descriptor)
        self.queue = deque()
        self.queue_cv = threading.Condition()
        threading.Thread(target=self.worker, daemon=True).start()

    def session(self, sid):
        now = time.time()
        with self.lock:
            for k in [k for k, s in self.sessions.items() if now - s.last > SESSION_TTL]:
                del self.sessions[k]
            s = self.sessions.get(sid)
            if s is None:
                raise ApiError(404, "SESSION_NOT_FOUND", "session does not exist or has expired")
            s.last = now
            return s

    def enqueue(self, sid, session, track_id, key):
        if (track_id, key) in session.pending:
            return
        session.pending.add((track_id, key))
        with self.queue_cv:
            self.queue.append((sid, session, track_id, key))
            self.queue_cv.notify()

    def ready_event(self, track_id, key):
        return {"type": "ready", "trackId": track_id, "key": key, "audio": {"url": f"/v1/audio/{key}.wav", **self.audio[key][1]}}

    def worker(self):
        while True:
            with self.queue_cv:
                while not self.queue:
                    self.queue_cv.wait()
                sid, session, track_id, key = self.queue.popleft()
            try:
                self.render_item(session, track_id, key)
            finally:
                session.pending.discard((track_id, key))

    def render_item(self, session, track_id, key):
        def live():
            return key in session.tracks.get(track_id, ()) and self.sessions.get(session.sid) is session

        if not live():
            return
        if key not in self.audio:
            seg = session.contents[key]
            time.sleep(self.delay / 2)
            if not live():
                return
            session.emit(type="progress", trackId=track_id, key=key, progress=0.5)
            time.sleep(self.delay / 2)
            if not live():
                return
            if seg["voice"]["id"] != "ref.sine":
                session.emit(type="failed", trackId=track_id, key=key,
                             error={"code": "VOICE_NOT_FOUND", "message": "unknown voice " + seg["voice"]["id"]})
                return
            try:
                self.audio[key] = render_sine(seg)
            except Exception as e:
                session.emit(type="failed", trackId=track_id, key=key, error={"code": "RENDER_FAILED", "message": str(e)})
                return
            if not live():
                return
        session.emit(**self.ready_event(track_id, key))


KEY_RE = re.compile(r"^v1-[0-9a-f]{16}$")


def make_handler(state, token):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def send(self, status, body, ctype="application/json"):
            if not isinstance(body, bytes):
                body = json.dumps(body, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            if self.close_connection:
                self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def read_json(self):
            length = int(self.headers.get("Content-Length") or 0)
            if length > MAX_BODY:
                self.close_connection = True
                raise ApiError(413, "BODY_TOO_LARGE", "request body exceeds 64 KiB")
            try:
                body = json.loads(self.rfile.read(length) or b"null")
            except ValueError:
                raise ApiError(400, "INVALID_JSON", "request body is not valid JSON")
            if not isinstance(body, dict):
                raise ApiError(400, "INVALID_JSON", "request body must be an object")
            return body

        def dispatch(self, method):
            try:
                if token and self.headers.get("Authorization") != f"Bearer {token}":
                    if method != "GET":
                        self.close_connection = True
                    raise ApiError(401, "UNAUTHORIZED", "missing or invalid bearer token")
                url = urlparse(self.path)
                parts = url.path.strip("/").split("/")
                query = parse_qs(url.query)
                result = self.route(method, parts, query)
                if result is not None:
                    self.send(*result)
            except ApiError as e:
                self.send(e.status, {"error": {"code": e.code, "message": e.message}})

        do_GET = lambda self: self.dispatch("GET")
        do_POST = lambda self: self.dispatch("POST")
        do_PUT = lambda self: self.dispatch("PUT")

        def route(self, method, p, query):
            if p[0] != "v1":
                raise ApiError(404, "NOT_FOUND", "unknown endpoint")
            p = p[1:]
            if method == "GET" and p == ["info"]:
                return 200, INFO
            if method == "POST" and p == ["sessions"]:
                body = self.read_json()
                if not isinstance(body.get("project"), str):
                    raise ApiError(400, "INVALID_REQUEST", "project must be a string")
                sid = uuid.uuid4().hex
                s = Session(sid)
                with state.lock:
                    state.sessions[sid] = s
                return 200, {"sessionId": sid}
            if method == "GET" and len(p) == 2 and p[0] == "audio" and p[1].endswith(".wav"):
                key = p[1][:-4]
                if key not in state.audio:
                    raise ApiError(404, "AUDIO_NOT_FOUND", "no audio for key")
                return 200, state.audio[key][0], "audio/wav"
            if len(p) >= 3 and p[0] == "sessions":
                s = state.session(p[1])
                if method == "PUT" and len(p) == 4 and p[2] == "tracks":
                    return 200, self.put_track(s, p[3], self.read_json())
                if method == "POST" and p == ["sessions", p[1], "segments"]:
                    return 200, self.post_segments(s, self.read_json())
                if method == "GET" and p[2] == "events" and len(p) == 3:
                    return 200, self.events(s, query)
            raise ApiError(404, "NOT_FOUND", "unknown endpoint")

        def put_track(self, s, track_id, body):
            segs = body.get("segments")
            if not isinstance(segs, list) or not all(isinstance(x, dict) and isinstance(x.get("key"), str) for x in segs):
                raise ApiError(400, "INVALID_REQUEST", "segments must be an array of objects with a key")
            keys = list(dict.fromkeys(x["key"] for x in segs))
            s.tracks[track_id] = keys
            missing, ready = [], []
            for key in keys:
                if key in state.audio:
                    ev = state.ready_event(track_id, key)
                    ready.append({k: ev[k] for k in ("trackId", "key", "audio")})
                elif key in s.contents:
                    state.enqueue(s.sid, s, track_id, key)
                else:
                    missing.append(key)
            return {"missing": missing, "ready": ready}

        def post_segments(self, s, body):
            track_id, segs = body.get("trackId"), body.get("segments")
            if not isinstance(track_id, str) or not isinstance(segs, list):
                raise ApiError(400, "INVALID_REQUEST", "trackId and segments are required")
            accepted, rejected = [], []
            for seg in segs:
                key = seg.get("key") if isinstance(seg, dict) else None
                try:
                    validate(seg)
                    if content_key(seg) != key:
                        raise ApiError(400, "KEY_MISMATCH", "key does not match segment content")
                except ApiError as e:
                    rejected.append({"key": key, "code": e.code, "message": e.message})
                    continue
                s.contents[key] = seg
                accepted.append(key)
                if key in s.tracks.get(track_id, ()):
                    state.enqueue(s.sid, s, track_id, key)
            return {"accepted": accepted, "rejected": rejected}

        def events(self, s, query):
            try:
                after = int(query.get("after", ["0"])[0])
                wait = min(max(float(query.get("wait", ["0"])[0]), 0.0), MAX_WAIT)
            except ValueError:
                raise ApiError(400, "INVALID_REQUEST", "after and wait must be numbers")
            deadline = time.time() + wait
            with s.cond:
                while s.seq <= after:
                    left = deadline - time.time()
                    if left <= 0:
                        break
                    s.cond.wait(left)
                events = [e for e in s.events if e["seq"] > after]
                return {"seq": s.seq, "events": events}

    return Handler


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8790)
    ap.add_argument("--token")
    ap.add_argument("--delay", type=float, default=0.5, help="simulated render latency per segment in seconds")
    args = ap.parse_args()
    server = ThreadingHTTPServer((args.host, args.port), make_handler(State(args.delay), args.token))
    server.daemon_threads = True
    print(f"listening on {args.host}:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
