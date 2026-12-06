import AppKit
import FlashCore
import Foundation
import XCTest
import os

@testable import flash

// MARK: - Shared fixture kit

/// Fixture factory shared by the host-side lifecycle and manager suites:
/// tiny Python 3 scripts speaking Protocol v1 binary framing over
/// `FLASH_PLUGIN_SOCK`, written into a temp plugin root next to a temp base
/// data dir. The scripts append one line per spawn (and per ping) into the
/// plugin's data dir, so tests can count restarts without racing the process
/// table.
enum PluginFixtureKit {
  struct Fixture {
    let root: URL
    let baseDataDir: URL
    let pluginID: String
    var dataDir: URL { baseDataDir.appendingPathComponent(pluginID) }

    /// One line per spawn, appended by the script prologue.
    func spawnCount() -> Int { lineCount("spawns") }
    /// One line per `ping` request the fixture observed.
    func pingCount() -> Int { lineCount("pings") }

    private func lineCount(_ name: String) -> Int {
      guard
        let text = try? String(
          contentsOf: dataDir.appendingPathComponent(name), encoding: .utf8)
      else { return 0 }
      return text.split(separator: "\n").count
    }

    func cleanup() {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: baseDataDir)
    }
  }

  /// Resolved Mach-O Python 3 binary (avoids `/usr/bin/python3` xcrun shim).
  static let pythonExecutable: String = {
    let candidates = [
      "/opt/homebrew/bin/python3",
      "/usr/local/bin/python3",
      "/Library/Developer/CommandLineTools/usr/bin/python3",
      "/usr/bin/python3",
    ]
    for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
      if let resolved = realpath(path, nil) {
        defer { free(resolved) }
        return String(cString: resolved)
      }
      return path
    }
    return "/usr/bin/python3"
  }()

  static let handshakeOK =
    #"reply_ok(req_id, {"ok": True, "protocol_version": 1, "plugin_id": PLUGIN_ID})"#
  static let pingOK = #"record("pings", "ping"); reply_ok(req_id, {"ok": True})"#
  static let performOK = #"reply_ok(req_id, {"message": "fixture-done"})"#
  static let queryEmpty = #"reply_ok(req_id, {"items": []})"#
  static let hintsEmpty = #"reply_ok(req_id, {"targets": []})"#
  static let hintsValidateUnhandled = #"reply_unhandled(req_id)"#
  static let textGridEmpty = #"reply_ok(req_id, {"columns": 1, "rows": 1, "lines": []})"#

  private static func indent(_ snippet: String, spaces: Int) -> String {
    let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefix = String(repeating: " ", count: spaces)
    guard !trimmed.isEmpty else { return "\(prefix)pass" }
    let lines = snippet.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    let commonIndent =
      nonEmpty.map { $0.prefix(while: { $0 == " " }).count }.min() ?? 0
    return lines.map { line in
      if line.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
      return prefix + String(line.dropFirst(min(commonIndent, line.count)))
    }.joined(separator: "\n")
  }

  /// Standard Protocol v1 fixture skeleton speaking 16-byte header binary
  /// framing by connecting to the one-shot `AF_UNIX` handshake socket named
  /// by `os.environ["FLASH_PLUGIN_SOCK"]`, exiting 0 cleanly when the host
  /// half-closes the socket (`SHUT_WR`).
  static func script(
    prologue: String = "",
    onHandshake: String = handshakeOK,
    onPing: String = pingOK,
    onPerform: String = performOK,
    onQuery: String = queryEmpty,
    onHints: String = hintsEmpty,
    onHintsValidate: String = hintsValidateUnhandled,
    onTextGrid: String = textGridEmpty,
    onEvent: String = "",
    onCancel: String = "",
    onReply: String = "",
    epilogue: String = ""
  ) -> String {
    """
    #!\(pythonExecutable)
    import json, os, socket, struct, sys, time

    D = os.environ["FLASH_PLUGIN_DATA_DIR"]
    PLUGIN_ID = os.environ.get("FLASH_PLUGIN_ID", "")
    SOCK = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    SOCK.connect(os.environ["FLASH_PLUGIN_SOCK"])
    FD = SOCK.fileno()

    METHOD_NAME_BY_TAG = {
      1: "plugin.mount", 2: "ping", 3: "items.query", 4: "hints.collect",
      5: "hints.text_grid", 6: "hints.validate", 7: "perform",
      8: "plugin.snapshot", 9: "doctor.check", 10: "service.call",
      64: "host.open", 65: "host.fetch", 66: "host.app", 67: "host.ax",
      68: "host.ae", 69: "host.wifi", 70: "host.power", 71: "host.process_table",
      72: "host.hardware", 73: "host.service_call", 74: "host.emit", 75: "host.status_read",
    }
    METHOD_TAG_BY_NAME = {v: k for k, v in METHOD_NAME_BY_TAG.items()}
    LOG_LEVELS = ["off", "error", "warn", "info", "debug", "trace"]
    LOG_LEVEL_TAG = {v: i for i, v in enumerate(LOG_LEVELS)}
    TIMER_PRIO_TAG = {"high": 0, "normal": 1, "low": 2}
    ITEM_PRIOS = ["low", "normal", "important", "urgent"]
    ITEM_PRIO_TAG = {v: i for i, v in enumerate(ITEM_PRIOS)}
    SUBMIT_VARIANTS = ["shift", "option"]
    PENDING_METHOD = {}

    def record(name, text):
      with open(os.path.join(D, name), "a", encoding="utf-8") as f:
        f.write(text + "\\n")
        f.flush()

    def _read_exact(n):
      buf = bytearray()
      while len(buf) < n:
        chunk = os.read(FD, n - len(buf))
        if not chunk:
          return None
        buf.extend(chunk)
      return bytes(buf)

    def _write_all(data):
      view = memoryview(data)
      sent = 0
      while sent < len(data):
        n = os.write(FD, view[sent:])
        if n <= 0:
          break
        sent += n

    class BR:
      def __init__(self, data):
        self.data = data
        self.pos = 0
      def u8(self):
        v = self.data[self.pos]; self.pos += 1; return v
      def b(self):
        return self.u8() != 0
      def u32(self):
        v = struct.unpack_from("<I", self.data, self.pos)[0]; self.pos += 4; return v
      def i32(self):
        v = struct.unpack_from("<i", self.data, self.pos)[0]; self.pos += 4; return v
      def u64(self):
        v = struct.unpack_from("<Q", self.data, self.pos)[0]; self.pos += 8; return v
      def i64(self):
        v = struct.unpack_from("<q", self.data, self.pos)[0]; self.pos += 8; return v
      def f64(self):
        v = struct.unpack_from("<d", self.data, self.pos)[0]; self.pos += 8; return v
      def raw(self):
        n = self.u32(); v = self.data[self.pos:self.pos + n]; self.pos += n; return v
      def s(self):
        return self.raw().decode("utf-8")
      def opt(self, fn):
        return fn() if self.u8() else None
      def val(self):
        t = self.u8()
        if t == 0: return None
        if t == 1: return self.b()
        if t == 2: return self.i64()
        if t == 3: return self.u64()
        if t == 4: return self.f64()
        if t == 5: return self.s()
        if t == 6: return self.raw().hex()
        if t == 7: return [self.val() for _ in range(self.u32())]
        if t == 8: return {self.s(): self.val() for _ in range(self.u32())}
        return None

    def w_u8(b, v): b.append(v & 0xFF)
    def w_bool(b, v): b.append(1 if v else 0)
    def w_u32(b, v): b.extend(struct.pack("<I", int(v)))
    def w_i32(b, v): b.extend(struct.pack("<i", int(v)))
    def w_i64(b, v): b.extend(struct.pack("<q", int(v)))
    def w_u64(b, v): b.extend(struct.pack("<Q", int(v)))
    def w_f64(b, v): b.extend(struct.pack("<d", float(v)))
    def w_bytes(b, raw): w_u32(b, len(raw)); b.extend(raw)
    def w_str(b, s): w_bytes(b, s.encode("utf-8"))
    def w_opt(b, v, fn):
      if v is None: w_u8(b, 0)
      else: w_u8(b, 1); fn(b, v)

    def w_val(b, v):
      if v is None: w_u8(b, 0)
      elif isinstance(v, bool): w_u8(b, 1); w_bool(b, v)
      elif isinstance(v, int): w_u8(b, 2); w_i64(b, v)
      elif isinstance(v, float): w_u8(b, 4); w_f64(b, v)
      elif isinstance(v, str): w_u8(b, 5); w_str(b, v)
      elif isinstance(v, (bytes, bytearray)): w_u8(b, 6); w_bytes(b, v)
      elif isinstance(v, list):
        w_u8(b, 7); w_u32(b, len(v))
        for x in v: w_val(b, x)
      elif isinstance(v, dict):
        w_u8(b, 8); w_u32(b, len(v))
        for k in sorted(v.keys()): w_str(b, k); w_val(b, v[k])

    def r_rect(r):
      return {"x": r.f64(), "y": r.f64(), "width": r.f64(), "height": r.f64()}

    def w_rect(b, d):
      w_f64(b, d["x"]); w_f64(b, d["y"]); w_f64(b, d["width"]); w_f64(b, d["height"])

    def r_effect(r):
      t = r.u8()
      if t == 0: return {"type": "copy_text", "text": r.s()}
      if t == 1: return {"type": "insert_text", "text": r.s()}
      return {"type": "open", "url": r.s()}

    def w_effect(b, d):
      et = d.get("type")
      if et == "copy_text": w_u8(b, 0); w_str(b, d["text"])
      elif et == "insert_text": w_u8(b, 1); w_str(b, d["text"])
      else: w_u8(b, 2); w_str(b, d["url"])

    def r_icon(r):
      t = r.u8()
      if t == 0:
        d = {"kind": "bundle", "bundle_id": r.s()}
        fs = r.opt(r.s)
        if fs is not None: d["fallback_scheme"] = fs
        return d
      if t == 1:
        d = {"kind": "bundles", "bundle_ids": [r.s() for _ in range(r.u32())]}
        fs = r.opt(r.s)
        if fs is not None: d["fallback_scheme"] = fs
        return d
      if t == 2:
        d = {"kind": "pid", "pid": r.i32()}
        g = r.opt(r.b)
        if g is not None: d["gui_only"] = g
        return d
      if t == 3: return {"kind": "file", "path": r.s()}
      if t == 4: return {"kind": "scheme", "scheme": r.s()}
      if t == 5: return {"kind": "terminal"}
      return {"kind": "hidden"}

    def w_icon(b, d):
      k = d.get("kind")
      if k == "bundle":
        w_u8(b, 0); w_str(b, d["bundle_id"]); w_opt(b, d.get("fallback_scheme"), w_str)
      elif k == "bundles":
        w_u8(b, 1); ids = d["bundle_ids"]; w_u32(b, len(ids))
        for x in ids: w_str(b, x)
        w_opt(b, d.get("fallback_scheme"), w_str)
      elif k == "pid":
        w_u8(b, 2); w_i32(b, d["pid"]); w_opt(b, d.get("gui_only"), w_bool)
      elif k == "file": w_u8(b, 3); w_str(b, d["path"])
      elif k == "scheme": w_u8(b, 4); w_str(b, d["scheme"])
      elif k == "terminal": w_u8(b, 5)
      else: w_u8(b, 6)

    def r_variant(r):
      d = {}
      c = r.opt(r.s)
      if c is not None: d["confirm"] = c
      e = r.opt(lambda: r_effect(r))
      if e is not None: d["effect"] = e
      p = r.opt(r.s)
      if p is not None: d["payload"] = p
      return d

    def w_variant(b, d):
      w_opt(b, d.get("confirm"), w_str)
      w_opt(b, d.get("effect"), w_effect)
      w_opt(b, d.get("payload"), w_str)

    def r_item(r):
      d = {"id": r.s()}
      v = r.opt(r.s)
      if v is not None: d["source"] = v
      d["title"] = r.s()
      v = r.opt(r.s)
      if v is not None: d["subtitle"] = v
      v = r.opt(r.s)
      if v is not None: d["url"] = v
      v = r.opt(lambda: {r.s(): r.s() for _ in range(r.u32())})
      if v is not None: d["metadata"] = v
      v = r.opt(lambda: r_effect(r))
      if v is not None: d["effect"] = v
      v = r.opt(r.s)
      if v is not None: d["confirm"] = v
      v = r.opt(lambda: ITEM_PRIOS[r.u8()])
      if v is not None: d["priority"] = v
      v = r.opt(r.u32)
      if v is not None: d["order"] = v
      v = r.opt(lambda: r_icon(r))
      if v is not None: d["icon"] = v
      v = r.opt(r.s)
      if v is not None: d["frecency_key"] = v
      v = r.opt(lambda: {r.s(): r_variant(r) for _ in range(r.u32())})
      if v is not None: d["variants"] = v
      return d

    def w_item(b, it):
      w_str(b, it.get("id", ""))
      w_opt(b, it.get("source"), w_str)
      w_str(b, it.get("title", ""))
      w_opt(b, it.get("subtitle"), w_str)
      w_opt(b, it.get("url"), w_str)
      meta = it.get("metadata")
      if meta is None: w_u8(b, 0)
      else:
        w_u8(b, 1); w_u32(b, len(meta))
        for k in sorted(meta.keys()): w_str(b, k); w_str(b, str(meta[k]))
      w_opt(b, it.get("effect"), w_effect)
      w_opt(b, it.get("confirm"), w_str)
      w_opt(b, it.get("priority"), lambda buf, p: w_u8(buf, ITEM_PRIO_TAG[p]))
      w_opt(b, it.get("order"), w_u32)
      w_opt(b, it.get("icon"), w_icon)
      w_opt(b, it.get("frecency_key"), w_str)
      variants = it.get("variants")
      if variants is None: w_u8(b, 0)
      else:
        w_u8(b, 1); w_u32(b, len(variants))
        for k in sorted(variants.keys()): w_str(b, k); w_variant(b, variants[k])

    def r_perform_context(r):
      d = {"bundle_id": r.s(), "pid": r.i32()}
      wf = r.opt(lambda: r_rect(r))
      if wf is not None: d["front_window_frame"] = wf
      return d

    def decode_call_params(mtag, raw):
      r = BR(raw)
      if mtag == 1:
        d = {"protocol_version": r.u32(), "log_level": LOG_LEVELS[r.u8()]}
        cfg = r.opt(lambda: {r.s(): r.val() for _ in range(r.u32())})
        if cfg is not None: d["config"] = cfg
        snap = r.opt(r.raw)
        if snap is not None: d["snapshot"] = snap.hex()
        hc = r.opt(lambda: {r.s(): r.val() for _ in range(r.u32())})
        if hc is not None: d["host_context"] = hc
        return d
      if mtag == 2:
        return {}
      if mtag == 3:
        d = {}
        src = r.opt(r.s)
        if src is not None: d["source"] = src
        d["query"] = r.s()
        sc = r.opt(r.b)
        if sc is not None: d["scoped"] = sc
        return d
      if mtag in (4, 5):
        d = {"bundle_id": r.s(), "pid": r.i32(), "front_window_frame": r_rect(r)}
        ds = r.opt(r.f64)
        if ds is not None: d["display_scale"] = ds
        return d
      if mtag == 6:
        d = {"bundle_id": r.s(), "pid": r.i32(), "front_window_frame": r_rect(r), "target_id": r.s()}
        ds = r.opt(r.f64)
        if ds is not None: d["display_scale"] = ds
        return d
      if mtag == 7:
        tag = r.u8()
        if tag == 0:
          d = {"kind": "resolve", "item": r_item(r)}
          v = r.opt(r.b)
          if v is not None: d["confirmed"] = v
          v = r.opt(lambda: SUBMIT_VARIANTS[r.u8()])
          if v is not None: d["variant"] = v
          v = r.opt(r.i32)
          if v is not None: d["target_pid"] = v
          return d
        if tag == 1:
          d = {
            "kind": "command",
            "command": r.s(),
            "subcommand": r.s(),
            "args": [r.s() for _ in range(r.u32())],
          }
          v = r.opt(lambda: r_perform_context(r))
          if v is not None: d["context"] = v
          v = r.opt(r.u32)
          if v is not None: d["count"] = v
          v = r.opt(r.b)
          if v is not None: d["confirmed"] = v
          v = r.opt(lambda: SUBMIT_VARIANTS[r.u8()])
          if v is not None: d["variant"] = v
          v = r.opt(r.i32)
          if v is not None: d["target_pid"] = v
          return d
        return {"kind": "navigate", "url": r.s()}
      return {}

    def send_raw(kind_tag, method_tag, call_id, payload=b""):
      hdr = struct.pack("<IHBBQ", len(payload), 0, kind_tag, method_tag, call_id)
      _write_all(hdr + payload)

    def read_frame():
      hdr = _read_exact(16)
      if hdr is None:
        return None
      length, _flags, kind_tag, method_tag, call_id = struct.unpack("<IHBBQ", hdr)
      payload = _read_exact(length) if length > 0 else b""
      if payload is None:
        return None
      if kind_tag == 1:
        r = BR(payload)
        deadline_ms = r.opt(r.u64)
        trace = r.opt(r.s)
        raw_params = r.raw()
        PENDING_METHOD[call_id] = method_tag
        frame = {
          "kind": "call",
          "id": call_id,
          "method": METHOD_NAME_BY_TAG.get(method_tag, ""),
          "params": decode_call_params(method_tag, raw_params),
        }
        if deadline_ms is not None: frame["deadline_ms"] = deadline_ms
        if trace is not None: frame["trace"] = trace
        return kind_tag, frame
      if kind_tag == 5:
        return kind_tag, {"kind": "cancel", "id": call_id}
      if kind_tag == 9:
        r = BR(payload)
        return kind_tag, {"kind": "event", "name": r.s(), "payload": r.val()}
      if kind_tag in (2, 3, 4):
        return kind_tag, {"kind": "reply", "id": call_id, "method_tag": method_tag}
      return kind_tag, {"kind": "other"}

    def w_hint_target(b, t):
      w_str(b, t["id"])
      w_rect(b, t["frame"])
      w_opt(b, t.get("role"), w_str)
      w_opt(b, t.get("label") if "label" in t else t.get("title"), w_str)
      w_opt(b, t.get("url"), w_str)
      w_opt(b, t.get("pid"), w_i32)
      w_opt(b, t.get("priority"), lambda buf, p: w_u8(buf, ITEM_PRIO_TAG[p]))
      w_opt(b, t.get("context_id"), w_str)

    def w_text_grid_line(b, ln):
      if ln.get("kind") == "format":
        w_u8(b, 1); w_u32(b, ln["row"]); w_u32(b, ln["column"])
        w_u32(b, ln["width"]); w_str(b, ln["format"])
      else:
        w_u8(b, 0); w_u32(b, ln["row"]); w_u32(b, ln["column"]); w_str(b, ln["text"])

    def w_text_grid_cell(b, c):
      w_f64(b, c["width"]); w_f64(b, c["height"]); w_f64(b, c["pad_x"]); w_f64(b, c["pad_y"])

    def w_alert(b, a):
      w_str(b, a["title"])
      w_opt(b, a.get("value"), w_str)
      w_opt(b, a.get("widest_value"), w_str)

    def reply_ok(req_id, value):
      mtag = PENDING_METHOD.pop(req_id, 0)
      b = bytearray()
      if mtag == 1:
        w_bool(b, value.get("ok", True))
        w_u32(b, value.get("protocol_version", 1))
        w_str(b, value.get("plugin_id", PLUGIN_ID))
      elif mtag == 2:
        w_bool(b, value.get("ok", True))
      elif mtag == 3:
        items = value.get("items", [])
        w_u32(b, len(items))
        for it in items: w_item(b, it)
      elif mtag == 4:
        targets = value.get("targets", [])
        w_u32(b, len(targets))
        for t in targets: w_hint_target(b, t)
        w_opt(b, value.get("context_pid"), w_i32)
      elif mtag == 5:
        w_u32(b, value.get("columns", 1))
        w_u32(b, value.get("rows", 1))
        lines = value.get("lines", [])
        w_u32(b, len(lines))
        for ln in lines: w_text_grid_line(b, ln)
        w_opt(b, value.get("cell"), w_text_grid_cell)
      elif mtag == 6:
        w_bool(b, value.get("valid", False))
        w_opt(b, value.get("frame"), w_rect)
      elif mtag == 7:
        w_opt(b, value.get("target_pid"), w_i32)
        w_opt(b, value.get("navigation_url"), w_str)
        w_opt(b, value.get("message"), w_str)
        w_opt(b, value.get("alert"), w_alert)
      elif mtag == 8:
        w_opt(b, value.get("state"), w_bytes)
      send_raw(2, mtag, req_id, bytes(b))

    def reply_unhandled(req_id):
      mtag = PENDING_METHOD.pop(req_id, 0)
      send_raw(3, mtag, req_id, b"")

    def reply_err(req_id, message):
      mtag = PENDING_METHOD.pop(req_id, 0)
      b = bytearray()
      w_str(b, message)
      send_raw(4, mtag, req_id, bytes(b))

    def send(frame):
      if frame.get("kind") == "call":
        mtag = METHOD_TAG_BY_NAME[frame["method"]]
        b = bytearray()
        w_opt(b, frame.get("deadline_ms"), w_u64)
        w_opt(b, frame.get("trace"), w_str)
        raw_params = frame.get("params_bytes", b"")
        w_bytes(b, raw_params)
        send_raw(1, mtag, frame["id"], bytes(b))

    def status_text(value):
      return {"kind": "text", "value": value}

    def state_set(key, value):
      b = bytearray()
      if key.startswith("catalog:"):
        w_u8(b, 0)
        w_str(b, key[len("catalog:"):])
        items = value.get("items", [])
        w_u32(b, len(items))
        for it in items: w_item(b, it)
      elif key == "status":
        w_u8(b, 1)
        segs = value.get("segments", {})
        w_u32(b, len(segs))
        for k in sorted(segs.keys()):
          w_str(b, k)
          sv = segs[k]
          if isinstance(sv, dict) and sv.get("kind") == "carousel":
            w_u8(b, 1)
            w_opt(b, sv.get("prefix"), w_str)
            lns = sv.get("lines", [])
            w_u32(b, len(lns))
            for ln in lns: w_str(b, ln)
            w_u32(b, sv.get("cycle_seconds", 5))
          else:
            w_u8(b, 0)
            w_str(b, sv.get("value", "") if isinstance(sv, dict) else str(sv))
      elif key == "timers":
        w_u8(b, 2)
        regs = value.get("registrations", {})
        w_u32(b, len(regs))
        for k in sorted(regs.keys()):
          w_str(b, k)
          reg = regs[k]
          w_u8(b, 0 if reg.get("kind") == "every" else 1)
          w_f64(b, reg["seconds"])
          w_u8(b, TIMER_PRIO_TAG[reg.get("priority", "normal")])
      else:
        w_u8(b, 3)
        w_str(b, key)
        w_val(b, value)
      send_raw(6, 0, 0, bytes(b))

    def state_patch(key, upsert, remove=None):
      source = key[len("catalog:"):] if key.startswith("catalog:") else key
      b = bytearray()
      w_str(b, source)
      w_u32(b, len(upsert))
      for it in upsert: w_item(b, it)
      rem = remove or []
      w_u32(b, len(rem))
      for rid in rem: w_str(b, rid)
      send_raw(7, 0, 0, bytes(b))

    def send_sub(rules):
      b = bytearray()
      w_u32(b, len(rules))
      for r in rules:
        w_str(b, r["event"])
        w_opt(b, r.get("pid"), w_i32)
        w_opt(b, r.get("bundle_id"), w_str)
        notifs = r.get("notifications")
        if notifs is None: w_u8(b, 0)
        else:
          w_u8(b, 1); w_u32(b, len(notifs))
          for n in notifs: w_str(b, n)
      send_raw(8, 0, 0, bytes(b))

    def log_frame(level, msg, fields=None):
      b = bytearray()
      w_u8(b, LOG_LEVEL_TAG.get(level, 3))
      w_str(b, msg)
      f = fields or {}
      w_u32(b, len(f))
      for k in sorted(f.keys()): w_str(b, k); w_str(b, str(f[k]))
      w_u8(b, 0)
      send_raw(10, 0, 0, bytes(b))

    record("spawns", "spawn")
    \(indent(prologue, spaces: 0))

    while True:
      item = read_frame()
      if item is None:
        break
      _, frame = item
      raw_json = json.dumps(frame, separators=(",", ":"))
      t = frame.get("kind")
      if t == "call":
        req_id = frame.get("id")
        method = frame.get("method")
        params = frame.get("params") or {}
        if method == "plugin.mount":
    \(indent(onHandshake, spaces: 6))
        elif method == "ping":
    \(indent(onPing, spaces: 6))
        elif method == "perform":
    \(indent(onPerform, spaces: 6))
        elif method == "items.query":
    \(indent(onQuery, spaces: 6))
        elif method == "hints.collect":
    \(indent(onHints, spaces: 6))
        elif method == "hints.validate":
    \(indent(onHintsValidate, spaces: 6))
        elif method == "hints.text_grid":
    \(indent(onTextGrid, spaces: 6))
        else:
          reply_unhandled(req_id)
      elif t == "event":
        event_name = frame.get("name")
        payload = frame.get("payload") or {}
    \(indent(onEvent, spaces: 4))
      elif t == "cancel":
        cancel_id = frame.get("id")
    \(indent(onCancel, spaces: 4))
      elif t == "reply":
        reply_id = frame.get("id")
    \(indent(onReply, spaces: 4))

    \(indent(epilogue, spaces: 0))
    sys.exit(0)
    """
  }

  /// A minimal valid Protocol v1 manifest with `binary: "run.py"`.
  static func manifest(
    id: String, extra: String = #""status": ["state"]"#, sandboxed: Bool = false
  ) -> String {
    let sandbox = sandboxed ? "" : #""sandbox": false,"#
    return """
      {
        "id": "\(id)",
        "name": "Fixture \(id)",
        "version": "1.0.0",
        "description": "lifecycle fixture",
        "binary": "run.py",
        \(sandbox)
        \(extra)
      }
      """
  }

  static func make(
    id: String, manifest: String, script: String, baseDataDir: URL? = nil
  ) throws -> Fixture {
    let fm = FileManager.default
    let base = fm.temporaryDirectory
      .appendingPathComponent("flash-plugin-fixture-\(id)-\(UUID().uuidString)")
    let root = base.appendingPathComponent("root")
    let dataRoot = baseDataDir ?? base.appendingPathComponent("data")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    try fm.createDirectory(at: dataRoot, withIntermediateDirectories: true)
    try manifest.write(
      to: root.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    let scriptURL = root.appendingPathComponent("run.py")
    try script.write(to: scriptURL, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    return Fixture(root: root, baseDataDir: dataRoot, pluginID: id)
  }
}

extension XCTestCase {
  @discardableResult
  func waitUntilTrue(
    timeout: TimeInterval = 8,
    _ what: String,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
  ) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    if condition() { return true }
    XCTFail("timed out waiting for \(what)", file: file, line: line)
    return false
  }

  func settleRunLoop(_ seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
  }
}

// MARK: - Lifecycle suite

final class PluginProcessLifecycleTests: XCTestCase {
  private let immediateRestartDelay: (Int) -> Int = { _ in 0 }

  private static let catalogManifestExtra =
    #""lifecycle": "publish_then_exit", "sources": [{ "name": "fix.items", "type": "items" }]"#

  private static func publishThenExitScript(rows: Int = 2_000, epilogue: String = "sys.exit(0)")
    -> String
  {
    PluginFixtureKit.script(
      onHandshake: """
        \(PluginFixtureKit.handshakeOK)
        items = [{"id": f"r{i}", "source": "fix.items", "title": f"Row {i}"} for i in range(1, \(rows) + 1)]
        state_set("catalog:fix.items", {"items": items})
        \(epilogue)
        """)
  }

  private func makeProcess(
    _ fixture: PluginFixtureKit.Fixture,
    store: PluginCatalogStore? = nil,
    statusObserved: Bool = true,
    environment: FlashProcessEnvironment = .shared,
    scheduler: PollScheduler = .shared
  ) throws -> PluginProcess {
    let manifest = try PluginManifest.load(from: fixture.root)
    let process = PluginProcess(
      root: fixture.root,
      manifest: manifest,
      origin: .official,
      baseDataDir: fixture.baseDataDir,
      watchFiles: false,
      statusObserved: statusObserved,
      environment: environment,
      installLogDirectory: fixture.baseDataDir.appendingPathComponent("install-logs"),
      scheduler: scheduler)
    process.catalogStore = store
    return process
  }

  private func withSeams(
    attempts: Int? = nil,
    windowSeconds: TimeInterval? = nil,
    idleBeforePingMs: Int? = nil,
    pingTimeoutMs: Int? = nil,
    queryDeadlineMs: Int? = nil,
    restartDelay: ((Int) -> Int)? = nil,
    startupTimeoutSeconds: Int? = nil,
    _ body: () throws -> Void
  ) rethrows {
    let originalAttempts = PluginProcess.restartWindowAttempts
    let originalWindow = PluginProcess.restartWindowSeconds
    let originalIdle = PluginProcess.idleBeforePingMs
    let originalPing = PluginProcess.pingTimeoutMs
    let originalQuery = PluginProcess.queryDeadlineMs
    let originalDelay = PluginProcess.restartDelaySeconds
    let originalStartup = FlashTunables.pluginStartupTimeoutSeconds
    defer {
      PluginProcess.restartWindowAttempts = originalAttempts
      PluginProcess.restartWindowSeconds = originalWindow
      PluginProcess.idleBeforePingMs = originalIdle
      PluginProcess.pingTimeoutMs = originalPing
      PluginProcess.queryDeadlineMs = originalQuery
      PluginProcess.restartDelaySeconds = originalDelay
      FlashTunables.pluginStartupTimeoutSeconds = originalStartup
    }
    if let attempts { PluginProcess.restartWindowAttempts = attempts }
    if let windowSeconds { PluginProcess.restartWindowSeconds = windowSeconds }
    if let idleBeforePingMs { PluginProcess.idleBeforePingMs = idleBeforePingMs }
    if let pingTimeoutMs { PluginProcess.pingTimeoutMs = pingTimeoutMs }
    if let queryDeadlineMs { PluginProcess.queryDeadlineMs = queryDeadlineMs }
    if let restartDelay { PluginProcess.restartDelaySeconds = restartDelay }
    if let startupTimeoutSeconds {
      FlashTunables.pluginStartupTimeoutSeconds = startupTimeoutSeconds
    }
    try body()
  }

  private func recordedFrames(_ fixture: PluginFixtureKit.Fixture, _ name: String)
    -> [[String: Any]]?
  {
    guard
      let text = try? String(
        contentsOf: fixture.dataDir.appendingPathComponent(name), encoding: .utf8)
    else { return nil }
    var frames: [[String: Any]] = []
    for line in text.split(separator: "\n") {
      guard let frame = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
      else { return nil }
      frames.append(frame)
    }
    return frames
  }

  // MARK: 0. Login environment gate

  func testChildSpawnsOnlyOnceTheLoginEnvironmentResolved() throws {
    let fixture = try PluginFixtureKit.make(
      id: "envgate",
      manifest: PluginFixtureKit.manifest(id: "envgate"),
      script: PluginFixtureKit.script(prologue: #"record("path", os.environ.get("PATH", ""))"#))
    defer { fixture.cleanup() }
    let release = DispatchSemaphore(value: 0)
    let environment = FlashProcessEnvironment(seed: ["PATH": "/usr/bin:/bin"]) { _, _ in
      release.wait()
      return ["PATH": "/flash/resolved:/usr/bin:/bin"]
    }
    environment.refresh()
    let process = try makeProcess(fixture, environment: environment)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    XCTAssertEqual(fixture.spawnCount(), 0, "no child before the environment resolved")
    XCTAssertEqual(process.runtimeStateSnapshot(), .installing)
    release.signal()
    waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }
    XCTAssertEqual(fixture.spawnCount(), 1)
    let path = try String(
      contentsOf: fixture.dataDir.appendingPathComponent("path"), encoding: .utf8)
    XCTAssertTrue(path.hasPrefix("/flash/resolved:"), "the child got the resolved PATH: \(path)")
  }

  // MARK: 1. Crash mid-request & Timeout cancel

  func testCrashDuringPerformSettlesFailedNeverUnhandledAndRestarts() throws {
    let fixture = try PluginFixtureKit.make(
      id: "crashmid",
      manifest: PluginFixtureKit.manifest(id: "crashmid"),
      script: PluginFixtureKit.script(
        onPerform: """
          marker = os.path.join(D, "performed")
          if not os.path.exists(marker):
            open(marker, "w").close()
            sys.exit(3)
          \(PluginFixtureKit.performOK)
          """))
    defer { fixture.cleanup() }
    try withSeams(restartDelay: immediateRestartDelay) {
      let process = try makeProcess(fixture)
      defer { process.stopAndWait(reason: "test") }
      process.start()
      waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }

      let settled = expectation(description: "perform settles")
      process.perform(
        .command(
          command: "crashmid", subcommand: "go", args: [], context: nil, count: nil,
          confirmed: nil, variant: nil, targetPID: nil)
      ) {
        outcome in
        guard case .failed = outcome else {
          XCTFail("crash mid-perform must settle failed (got \(outcome))")
          settled.fulfill()
          return
        }
        settled.fulfill()
      }
      wait(for: [settled], timeout: 8)
      waitUntilTrue("respawn after crash") { fixture.spawnCount() >= 2 }
      waitUntilTrue("running again") { process.runtimeStateSnapshot() == .running }
    }
  }

  func testTimedOutRequestSendsProtocolV1CancelFrame() throws {
    let fixture = try PluginFixtureKit.make(
      id: "cancelfix",
      manifest: PluginFixtureKit.manifest(id: "cancelfix"),
      script: PluginFixtureKit.script(
        onPerform: #"record("performs", str(req_id))"#,
        onCancel: #"record("cancels", str(cancel_id))"#))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }

    let settled = expectation(description: "perform timed out")
    process.perform(
      .command(
        command: "cancelfix", subcommand: "slow", args: [], context: nil, count: nil,
        confirmed: nil, variant: nil, targetPID: nil),
      timeoutMs: 120
    ) { outcome in
      if case .failed = outcome {
        settled.fulfill()
      } else {
        XCTFail("expected timeout failure, got \(outcome)")
      }
    }
    wait(for: [settled], timeout: 5)
    waitUntilTrue("cancel frame arrived at plugin") {
      let cancels = try? String(
        contentsOf: fixture.dataDir.appendingPathComponent("cancels"), encoding: .utf8)
      return !(cancels?.trimmed.isEmpty ?? true)
    }
    let perfID = try String(
      contentsOf: fixture.dataDir.appendingPathComponent("performs"), encoding: .utf8
    ).trimmed
    let cancelID = try String(
      contentsOf: fixture.dataDir.appendingPathComponent("cancels"), encoding: .utf8
    ).trimmed
    XCTAssertEqual(cancelID, perfID, "cancel frame must target the exact timed-out call id")
  }

  // MARK: 1b. Text grid & Hints

  func testTextGridRequestsCarryTheContextAndSettleOnceWithTheDecodedGrid() throws {
    let fixture = try PluginFixtureKit.make(
      id: "textgrid",
      manifest: PluginFixtureKit.manifest(id: "textgrid"),
      script: PluginFixtureKit.script(
        onTextGrid: """
          record("requests", raw_json)
          marker = os.path.join(D, "answered")
          if os.path.exists(marker):
            reply_ok(req_id, {"columns": 4, "rows": 2, "lines": [{"kind": "text", "row": 2, "column": 0, "text": "a"}]})
          else:
            open(marker, "w").close()
            reply_ok(req_id, {"columns": 20, "rows": 6, "lines": [
              {"kind": "text", "row": 2, "column": 10, "text": "xa"},
              {"kind": "format", "row": 0, "column": 0, "width": 20, "format": "za"}
            ]})
          """))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }
    let context = AppContext(
      bundleIdentifier: "com.example.term", processID: 4242,
      runningApp: NSRunningApplication.current,
      frontWindowFrame: CGRect(x: 10, y: 20, width: 800, height: 400), allScreensFrame: .null,
      displays: [.init(frame: CGRect(x: 0, y: 0, width: 1000, height: 800), scale: 2)])

    func request() -> PluginTextGrid? {
      let settled = expectation(description: "text_grid settles")
      nonisolated(unsafe) var grid: PluginTextGrid?
      process.textGrid(context: context) {
        grid = $0
        settled.fulfill()
      }
      wait(for: [settled], timeout: 8)
      return grid
    }

    let first = try XCTUnwrap(request())
    XCTAssertEqual(first.columns, 20)
    XCTAssertEqual(first.rows, 6)
    XCTAssertEqual(first.lines.count, 2)
    XCTAssertNil(request(), "off-grid row settles nil")
  }

  func testAHintPullSettlesOnceWithoutTheCallerWaiting() throws {
    let fixture = try PluginFixtureKit.make(
      id: "hintpull",
      manifest: PluginFixtureKit.manifest(id: "hintpull"),
      script: PluginFixtureKit.script(
        onHints: """
          reply_ok(req_id, {"targets": [{
            "id": "pane-1", "title": "Pane 1", "role": "pane",
            "frame": {"x": 10, "y": 20, "width": 100, "height": 50},
            "is_input": True
          }]})
          """))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    process.start()
    waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }
    let context = AppContext(
      bundleIdentifier: "com.example.term", processID: 123,
      runningApp: NSRunningApplication.current,
      frontWindowFrame: CGRect(x: 0, y: 0, width: 400, height: 300), allScreensFrame: .null)

    let settled = expectation(description: "hints settles")
    nonisolated(unsafe) var ids: [String] = []
    process.discoverTargets(context: context, timeout: 4, resolveAtCommit: false) { targets in
      ids = targets.map(\.id)
      settled.fulfill()
    }
    wait(for: [settled], timeout: 8)
    XCTAssertEqual(ids, ["pane-1"])

    process.stopAndWait(reason: "test")
    let stoppedSettled = expectation(description: "stopped plugin settles empty")
    process.discoverTargets(context: context, timeout: 2, resolveAtCommit: false) { targets in
      XCTAssertTrue(targets.isEmpty)
      stoppedSettled.fulfill()
    }
    wait(for: [stoppedSettled], timeout: 5)
  }

  func testDiscoverTargetsWithResolveAtCommitAttachesResolverAndRelocatesMovedTarget() throws {
    let fixture = try PluginFixtureKit.make(
      id: "hintresolve",
      manifest: PluginFixtureKit.manifest(id: "hintresolve"),
      script: PluginFixtureKit.script(
        onHints: """
          wf = params["front_window_frame"]
          reply_ok(req_id, {"targets": [{
            "id": "pane-1", "label": "Pane 1", "role": "tmux-pane",
            "frame": {"x": wf["x"] + 10, "y": wf["y"] + 20, "width": 100, "height": 50}
          }]})
          """))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    final class WindowBox: @unchecked Sendable {
      let lock = NSLock()
      var value: HintWindowSnapshot?
      init(_ value: HintWindowSnapshot?) { self.value = value }
      func get() -> HintWindowSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return value
      }
      func set(_ next: HintWindowSnapshot?) {
        lock.lock()
        value = next
        lock.unlock()
      }
    }
    let liveWindow = WindowBox(
      HintWindowSnapshot(number: 77, layer: 0, frame: CGRect(x: 0, y: 0, width: 400, height: 300)))
    process.hintWindowSnapshotProvider = { _, _ in liveWindow.get() }
    process.start()
    waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }

    let context = AppContext(
      bundleIdentifier: "com.example.term", processID: 123,
      runningApp: NSRunningApplication.current,
      frontWindowFrame: CGRect(x: 0, y: 0, width: 400, height: 300), allScreensFrame: .null)

    let withoutResolve = expectation(description: "discover without resolveAtCommit")
    nonisolated(unsafe) var plainTargets: [JumpTarget] = []
    process.discoverTargets(context: context, timeout: 4, resolveAtCommit: false) { targets in
      plainTargets = targets
      withoutResolve.fulfill()
    }
    wait(for: [withoutResolve], timeout: 8)
    XCTAssertEqual(plainTargets.count, 1)
    XCTAssertNil(plainTargets[0].resolveClickPoint)

    let withResolve = expectation(description: "discover with resolveAtCommit")
    nonisolated(unsafe) var resolvableTargets: [JumpTarget] = []
    process.discoverTargets(context: context, timeout: 4, resolveAtCommit: true) { targets in
      resolvableTargets = targets
      withResolve.fulfill()
    }
    wait(for: [withResolve], timeout: 8)
    XCTAssertEqual(resolvableTargets.count, 1)
    let target = resolvableTargets[0]
    XCTAssertNotNil(
      target.resolveClickPoint,
      "resolveAtCommit: true must attach resolveClickPoint for commit-time revalidation")

    // Move the simulated window by (+50, +30) and revalidate off-main: the click
    // point must track the relocated pane frame.
    liveWindow.set(
      HintWindowSnapshot(
        number: 77, layer: 0, frame: CGRect(x: 50, y: 30, width: 400, height: 300)))

    let resolvedExp = expectation(description: "resolveClickPoint relocated")
    nonisolated(unsafe) var relocatedPoint: CGPoint?
    DispatchQueue.global(qos: .userInitiated).async {
      relocatedPoint = target.resolvedClickPoint(preferred: CGPoint(x: 60, y: 45))
      resolvedExp.fulfill()
    }
    wait(for: [resolvedExp], timeout: 8)
    XCTAssertEqual(relocatedPoint, CGPoint(x: 110, y: 75))

    // If the window disappears before commit, revalidation cancels (returns nil).
    liveWindow.set(nil)
    let missingExp = expectation(description: "resolveClickPoint missing window")
    nonisolated(unsafe) var missingPoint: CGPoint? = .zero
    DispatchQueue.global(qos: .userInitiated).async {
      missingPoint = target.resolvedClickPoint(preferred: CGPoint(x: 60, y: 45))
      missingExp.fulfill()
    }
    wait(for: [missingExp], timeout: 8)
    XCTAssertNil(missingPoint)
  }

  // MARK: 1c. Wire fields

  private func wireRecorder(id: String) throws -> PluginFixtureKit.Fixture {
    try PluginFixtureKit.make(
      id: id,
      manifest: PluginFixtureKit.manifest(
        id: id, extra: #""status": ["state"], "listen": ["core:apps.changed"]"#),
      script: PluginFixtureKit.script(
        prologue: """
          for k, v in sorted(os.environ.items()):
            record("env", f"{k}={v}")
          """,
        onQuery: """
          record("evaluations", raw_json)
          reply_ok(req_id, {"items": [{"id": "ans-2", "source": "\(id)", "title": "2", "effect": {"type": "copy_text", "text": "2"}}]})
          """,
        onEvent: #"record("events", raw_json)"#))
  }

  func testChildEnvironmentCarriesPluginSockAndNoParentPID() throws {
    let fixture = try wireRecorder(id: "wireenv")
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }
    let variables = try String(
      contentsOf: fixture.dataDir.appendingPathComponent("env"), encoding: .utf8
    ).split(separator: "\n")
    XCTAssertTrue(variables.contains("FLASH_PLUGIN_ID=wireenv"))
    XCTAssertTrue(variables.contains { $0.hasPrefix("FLASH_PLUGIN_SOCK=") })
    XCTAssertFalse(variables.contains { $0.hasPrefix("FLASH_PLUGIN_CONFIG=") })
    XCTAssertFalse(variables.contains { $0.hasPrefix("FLASH_PLUGIN_FD=") })
    XCTAssertFalse(variables.contains { $0.hasPrefix("FLASH_PLUGIN_PARENT_PID=") })
  }

  func testFirstAppsChangedCarriesOnlyTheRunningApplications() throws {
    let fixture = try wireRecorder(id: "wireapps")
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    let app: [String: Any] = [
      "bundle_id": "com.example.app", "localized_name": "Example", "pid": 4242,
    ]
    process.runningApplicationsProvider = { [app] }
    process.start()
    var appsChanged: [String: Any]?
    waitUntilTrue("apps.changed delivered") {
      appsChanged = self.recordedFrames(fixture, "events")?
        .first { $0["name"] as? String == "core:apps.changed" }
      return appsChanged != nil
    }
    let payload = try XCTUnwrap(appsChanged?["payload"] as? [String: Any])
    XCTAssertEqual(Set(payload.keys), ["running_applications"])
    let apps = try XCTUnwrap(payload["running_applications"] as? [[String: Any]])
    XCTAssertEqual(apps.map { Set($0.keys) }, [["bundle_id", "localized_name", "pid"]])
  }

  func testEvaluateSendsOnlyTheQuery() throws {
    let fixture = try wireRecorder(id: "wireeval")
    defer { fixture.cleanup() }
    try withSeams(queryDeadlineMs: 8_000) {
      let process = try makeProcess(fixture)
      defer { process.stopAndWait(reason: "test") }
      process.start()
      waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }
      let answered = expectation(description: "evaluate answered")
      process.evaluate(QueryEvaluationRequest(surface: .flashlight, text: "1+1")) { answers in
        XCTAssertEqual(answers.map(\.title), ["2"])
        answered.fulfill()
      }
      wait(for: [answered], timeout: 8)
      let request = try XCTUnwrap(recordedFrames(fixture, "evaluations")?.first)
      let params = try XCTUnwrap(request["params"] as? [String: Any])
      XCTAssertEqual(Set(params.keys), ["query"])
      XCTAssertEqual(params["query"] as? String, "1+1")
    }
  }

  func testWindowFocusChangedCarriesOnlyTheApp() throws {
    let event = PluginEvent.windowFocusChanged(pid: 4242, bundleID: "com.example.app")
    let payload = event.wireValue ?? PluginWireCodec.encodeAnyObject(event.wirePayload)
    let socketFrame = try PluginWireCodec.encodeFrame(.event(name: event.name, payload: payload))
    let decoded = try PluginWireCodec.decodeFrame(socketFrame)
    guard case .event(let name, .object(let wirePayload)) = decoded else {
      XCTFail("expected event frame with object payload, got \(decoded)")
      return
    }
    XCTAssertEqual(name, "core:window.focus.changed")
    XCTAssertEqual(Set(wirePayload.keys), ["pid", "bundle_id"])
    XCTAssertEqual(wirePayload["pid"], .int(4242))
    XCTAssertEqual(wirePayload["bundle_id"], .string("com.example.app"))
  }

  // MARK: 2. Restart parking + re-arm

  func testRestartLoopParksInFailedAndReloadRearms() throws {
    let fixture = try PluginFixtureKit.make(
      id: "crashloop",
      manifest: PluginFixtureKit.manifest(id: "crashloop"),
      script: PluginFixtureKit.script(prologue: "sys.exit(2)"))
    defer { fixture.cleanup() }
    try withSeams(attempts: 2, windowSeconds: 60, restartDelay: immediateRestartDelay) {
      let process = try makeProcess(fixture)
      defer { process.stopAndWait(reason: "test") }
      process.start()
      waitUntilTrue("parked in failed") { process.runtimeStateSnapshot() == .failed }
      XCTAssertEqual(fixture.spawnCount(), 3, "initial + 2 restarts")
      XCTAssertTrue(
        process.statusSnapshot().lastError?.contains("restart loop exhausted") == true)
      process.reload(reason: "rearm")
      waitUntilTrue("re-armed spawns again") { fixture.spawnCount() >= 6 }
      waitUntilTrue("parks again") { process.runtimeStateSnapshot() == .failed }
    }
  }

  func testInitializedCrashLoopStillExhaustsRestartBudget() throws {
    let fixture = try PluginFixtureKit.make(
      id: "initializedcrash",
      manifest: PluginFixtureKit.manifest(id: "initializedcrash"),
      script: PluginFixtureKit.script(
        onHandshake: "\(PluginFixtureKit.handshakeOK)\ntime.sleep(0.05)\nsys.exit(7)"))
    defer { fixture.cleanup() }
    try withSeams(attempts: 1, windowSeconds: 60, restartDelay: immediateRestartDelay) {
      let process = try makeProcess(fixture)
      defer { process.stopAndWait(reason: "test") }
      process.start()
      waitUntilTrue("parks in failed") { process.runtimeStateSnapshot() == .failed }
      XCTAssertEqual(fixture.spawnCount(), 2)
    }
  }

  func testStopDuringBackoffPreventsResurrection() throws {
    let fixture = try PluginFixtureKit.make(
      id: "stopbackoff",
      manifest: PluginFixtureKit.manifest(id: "stopbackoff"),
      script: PluginFixtureKit.script(prologue: "sys.exit(2)"))
    defer { fixture.cleanup() }
    let oneSecondDelay: (Int) -> Int = { _ in 1 }
    try withSeams(attempts: 3, windowSeconds: 60, restartDelay: oneSecondDelay) {
      let process = try makeProcess(fixture)
      process.start()
      waitUntilTrue("first spawn") { fixture.spawnCount() == 1 }
      process.stopAndWait(reason: "test")
      settleRunLoop(1.3)
      XCTAssertEqual(fixture.spawnCount(), 1, "stopped during backoff never respawns")
    }
  }

  // MARK: 3. Handshake NAK / protocol mismatch -> fatal park

  func testHandshakeNakParksFailedWithoutRestartAndDropsCatalog() throws {
    let fixture = try PluginFixtureKit.make(
      id: "hsnak",
      manifest: PluginFixtureKit.manifest(
        id: "hsnak", extra: #""sources": [{ "name": "hsnak.items", "type": "items" }]"#),
      script: PluginFixtureKit.script(
        onHandshake: #"reply_err(req_id, "missing api token")"#))
    defer { fixture.cleanup() }
    let store = PluginCatalogStore()
    store.publish(
      pluginID: "hsnak",
      .rows([Candidate(title: "stale", metadata: [CandidateMetadataKey.source: "hsnak.items"])]))
    try withSeams(attempts: 3, restartDelay: immediateRestartDelay) {
      let process = try makeProcess(fixture, store: store)
      defer { process.stopAndWait(reason: "test") }
      process.start()
      waitUntilTrue("fatal park") { process.runtimeStateSnapshot() == .failed }
      settleRunLoop(0.3)
      XCTAssertEqual(fixture.spawnCount(), 1, "handshake rejection must never restart")
      XCTAssertTrue(store.rows(for: "hsnak").isEmpty, "park drops catalog")
    }
  }

  func testWrongProtocolVersionEchoParksFailedWithoutRestart() throws {
    let fixture = try PluginFixtureKit.make(
      id: "wrongver",
      manifest: PluginFixtureKit.manifest(id: "wrongver"),
      script: PluginFixtureKit.script(
        onHandshake:
          #"reply_ok(req_id, {"ok": True, "protocol_version": 99, "plugin_id": PLUGIN_ID})"#))
    defer { fixture.cleanup() }
    try withSeams(attempts: 3, restartDelay: immediateRestartDelay) {
      let process = try makeProcess(fixture)
      defer { process.stopAndWait(reason: "test") }
      process.start()
      waitUntilTrue("fatal park") { process.runtimeStateSnapshot() == .failed }
      settleRunLoop(0.3)
      XCTAssertEqual(fixture.spawnCount(), 1)
      XCTAssertTrue(process.statusSnapshot().lastError?.contains("version mismatch") == true)
    }
  }

  // MARK: 4. Idle ping

  func testHealthyPluginAnswersIdlePingsAndStaysRunning() throws {
    let fixture = try PluginFixtureKit.make(
      id: "idleok",
      manifest: PluginFixtureKit.manifest(id: "idleok"),
      script: PluginFixtureKit.script())
    defer { fixture.cleanup() }
    try withSeams(idleBeforePingMs: 50, pingTimeoutMs: 2_000) {
      let process = try makeProcess(fixture)
      defer { process.stopAndWait(reason: "test") }
      process.start()
      waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }
      settleRunLoop(0.08)
      process.checkIdleLiveness()
      waitUntilTrue("answered ping") { fixture.pingCount() >= 1 }
      XCTAssertEqual(process.runtimeStateSnapshot(), .running)
      XCTAssertEqual(fixture.spawnCount(), 1)
    }
  }

  func testMissedIdlePingTearsDownAndRestarts() throws {
    let fixture = try PluginFixtureKit.make(
      id: "idlemiss",
      manifest: PluginFixtureKit.manifest(id: "idlemiss"),
      script: PluginFixtureKit.script(onPing: #"record("pings", "ping")"#))
    defer { fixture.cleanup() }
    try withSeams(idleBeforePingMs: 50, pingTimeoutMs: 120, restartDelay: immediateRestartDelay) {
      let process = try makeProcess(fixture)
      defer { process.stopAndWait(reason: "test") }
      process.start()
      waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }
      settleRunLoop(0.08)
      process.checkIdleLiveness()
      waitUntilTrue("restarted after missed ping") { fixture.spawnCount() >= 2 }
      waitUntilTrue("running again") { process.runtimeStateSnapshot() == .running }
    }
  }

  // MARK: 5. Catalog state.set & state.patch

  func testCatalogStateSetAndPatchKeepLastGoodOnMalformed() throws {
    let fixture = try PluginFixtureKit.make(
      id: "catintake",
      manifest: PluginFixtureKit.manifest(
        id: "catintake",
        extra: #""sources": [{ "name": "fix.items", "type": "items" }]"#),
      script: PluginFixtureKit.script(
        onHandshake: """
          \(PluginFixtureKit.handshakeOK)
          state_set("catalog:fix.items", {"items": [
            {"id": "a", "source": "fix.items", "title": "Alpha"},
            {"id": "b", "source": "fix.items", "title": "Beta"}
          ]})
          state_patch("catalog:fix.items",
            [{"id": "b", "source": "fix.items", "title": "Beta v2"},
             {"id": "c", "source": "fix.items", "title": "Gamma"}],
            ["a"])
          # Invalid source should be ignored without wiping last good
          state_set("catalog:other.items", {"items": [{"source": "other.items", "title": "Bad"}]})
          """))
    defer { fixture.cleanup() }
    let store = PluginCatalogStore()
    let process = try makeProcess(fixture, store: store)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    waitUntilTrue("patched catalog landed") {
      store.rows(for: "catintake").map(\.title) == ["Beta v2", "Gamma"]
    }
  }

  // MARK: 6. Timers over state.set("timers")

  func testPluginDeadlinesTickOnceAndEveryRegistrationLeavesWithThePlugin() throws {
    let timers =
      #"{"registrations":{"d0":{"kind":"after","seconds":0.05,"priority":"high"},"i0":{"kind":"every","seconds":3600,"priority":"low"}}}"#
    let tooManyEntries = (0...PluginProtocol.pollMaxRegistrations)
      .map { #""x\#($0)":{"kind":"every","seconds":1,"priority":"low"}"# }
      .joined(separator: ",")
    let tooMany = #"{"registrations":{"# + tooManyEntries + "}}"
    let fixture = try PluginFixtureKit.make(
      id: "pollfix",
      manifest: PluginFixtureKit.manifest(id: "pollfix"),
      script: PluginFixtureKit.script(
        onHandshake: """
          \(PluginFixtureKit.handshakeOK)
          state_set("timers", \(timers))
          """,
        onEvent: """
          if event_name == "core:poll:d0":
            record("ticks", "tick")
            state_set("timers", \(timers))
            state_set("timers", \(tooMany))
            state_set("status", {"segments": {"state": status_text("ticked")}})
          """))
    defer { fixture.cleanup() }
    func registered() -> [String] {
      let listed = DispatchSemaphore(value: 0)
      nonisolated(unsafe) var ids: [String] = []
      PollScheduler.shared.registeredIDs {
        ids = $0.filter { $0.hasPrefix("plugin:pollfix:") }
        listed.signal()
      }
      listed.wait()
      return ids
    }
    func ticks() -> Int {
      let text = try? String(
        contentsOf: fixture.dataDir.appendingPathComponent("ticks"), encoding: .utf8)
      return text?.split(separator: "\n").count ?? 0
    }
    let process = try makeProcess(fixture)
    process.start()
    waitUntilTrue("the deadline ticked") {
      process.statusBarInfo().statusSegments["state"] == .text("ticked")
    }
    waitUntilTrue("only the cadence stays registered") { registered() == ["plugin:pollfix:i0"] }
    settleRunLoop(0.3)
    XCTAssertEqual(ticks(), 1)
    XCTAssertEqual(registered(), ["plugin:pollfix:i0"])
    process.stopAndWait(reason: "test")
    XCTAssertEqual(registered(), [])
  }

  // MARK: 7. Status segments & reload grace

  func testStatusSegmentBurstsMergeDeclaredOnlyAndClearOnTeardown() throws {
    let fixture = try PluginFixtureKit.make(
      id: "statusfix",
      manifest: PluginFixtureKit.manifest(
        id: "statusfix",
        extra:
          #""sources": [{ "name": "fix.items", "type": "items" }], "status": ["alpha", "beta"]"#),
      script: PluginFixtureKit.script(
        onHandshake: """
          \(PluginFixtureKit.handshakeOK)
          for i in range(1, 31):
            state_set("status", {"segments": {"alpha": status_text(f"a{i}")}})
            state_set("catalog:fix.items", {"items": [{"id": f"r{i}", "source": "fix.items", "title": f"row{i}"}]})
          state_set("status", {"segments": {"undeclared": status_text("x"), "beta": status_text("done")}})
          state_set("status", {"segments": {"alpha": status_text("")}})
          """))
    defer { fixture.cleanup() }
    let store = PluginCatalogStore()
    let process = try makeProcess(fixture, store: store)
    process.start()
    waitUntilTrue("burst fully applied") {
      process.statusBarInfo().statusSegments["beta"] == .text("done")
        && process.statusBarInfo().statusSegments["alpha"] == nil
        && store.entry(for: "statusfix")?.generation == 30
    }
    XCTAssertEqual(process.statusBarInfo().statusSegments, ["beta": .text("done")])
    XCTAssertEqual(store.rows(for: "statusfix").map(\.title), ["row30"])
    process.stopAndWait(reason: "test")
    XCTAssertEqual(process.statusBarInfo().statusSegments, [:])
    XCTAssertEqual(store.rows(for: "statusfix").map(\.title), ["row30"])
  }

  func testResidentReloadKeepsStatusUntilReplacementAndHonorsExplicitClears() throws {
    let fixture = try PluginFixtureKit.make(
      id: "statusreload",
      manifest: PluginFixtureKit.manifest(
        id: "statusreload", extra: #""status": ["alpha", "beta"]"#),
      script: PluginFixtureKit.script())
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait() }
    process.start()
    waitUntilTrue("initial startup") { process.runtimeStateSnapshot() == .running }
    process.applyStatusSegments(["alpha": .text(value: "CPU 12%"), "beta": .text(value: "MEM 34%")])

    process.reload(reason: "plugin_files_changed")
    waitUntilTrue("reload finished") {
      fixture.spawnCount() == 2 && process.runtimeStateSnapshot() == .running
    }
    XCTAssertEqual(
      process.statusBarInfo().statusSegments, ["alpha": .text("CPU 12%"), "beta": .text("MEM 34%")])
    process.applyStatusSegments(["alpha": .text(value: "CPU 24%"), "beta": .text(value: "")])
    XCTAssertEqual(process.statusBarInfo().statusSegments, ["alpha": .text("CPU 24%")])
  }

  func testResidentReloadExpiresOnlySegmentsNotRepublished() throws {
    let fixture = try PluginFixtureKit.make(
      id: "statusexpiry",
      manifest: PluginFixtureKit.manifest(
        id: "statusexpiry", extra: #""status": ["alpha", "beta"]"#),
      script: PluginFixtureKit.script())
    defer { fixture.cleanup() }
    let previousGrace = PluginProcess.statusReloadGraceSeconds
    PluginProcess.statusReloadGraceSeconds = 1
    defer { PluginProcess.statusReloadGraceSeconds = previousGrace }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait() }
    process.start()
    waitUntilTrue("initial startup") { process.runtimeStateSnapshot() == .running }
    process.applyStatusSegments(["alpha": .text(value: "CPU 12%"), "beta": .text(value: "MEM 34%")])
    process.reload(reason: "plugins_reload")
    waitUntilTrue("reload finished") {
      fixture.spawnCount() == 2 && process.runtimeStateSnapshot() == .running
    }
    XCTAssertEqual(process.statusBarInfo().statusSegments["alpha"], .text("CPU 12%"))
    process.applyStatusSegments(["beta": .text(value: "MEM 56%")])
    waitUntilTrue("unrefreshed status expires") {
      process.statusBarInfo().statusSegments == ["beta": .text("MEM 56%")]
    }
  }

  func testASecondReloadInsideTheGraceArmsItAgain() throws {
    let fixture = try PluginFixtureKit.make(
      id: "statusrearm",
      manifest: PluginFixtureKit.manifest(id: "statusrearm", extra: #""status": ["alpha"]"#),
      script: PluginFixtureKit.script())
    defer { fixture.cleanup() }
    let now = OSAllocatedUnfairLock(initialState: 0)
    let scheduler = PollScheduler(clock: { now.withLock { $0 } })
    scheduler.setSuspended(true, reason: .session)
    func graceDue() -> [Int] {
      let listed = DispatchSemaphore(value: 0)
      nonisolated(unsafe) var due: [Int] = []
      scheduler.deadlines {
        due = $0.filter { $0.key.hasPrefix("core:plugin_status_grace:statusrearm") }.map(\.value)
        listed.signal()
      }
      listed.wait()
      return due
    }
    let previousGrace = PluginProcess.statusReloadGraceSeconds
    PluginProcess.statusReloadGraceSeconds = 10
    defer { PluginProcess.statusReloadGraceSeconds = previousGrace }
    let process = try makeProcess(fixture, scheduler: scheduler)
    defer { process.stopAndWait() }
    process.start()
    waitUntilTrue("initial startup") { process.runtimeStateSnapshot() == .running }
    process.applyStatusSegments(["alpha": .text(value: "CPU 12%")])

    process.reload(reason: "plugins_reload")
    waitUntilTrue("first reload finished") {
      fixture.spawnCount() == 2 && process.runtimeStateSnapshot() == .running
    }
    XCTAssertEqual(graceDue(), [10_000])

    now.withLock { $0 = 6_000 }
    process.reload(reason: "plugins_reload")
    waitUntilTrue("second reload finished") {
      fixture.spawnCount() == 3 && process.runtimeStateSnapshot() == .running
    }
    XCTAssertEqual(graceDue(), [16_000], "measured from the newest replacement")
    XCTAssertEqual(process.statusBarInfo().statusSegments["alpha"], .text("CPU 12%"))

    now.withLock { $0 = 16_001 }
    scheduler.setSuspended(false, reason: .session)
    waitUntilTrue("expires after the grace the second reload armed") {
      process.statusBarInfo().statusSegments["alpha"] == nil
    }
    XCTAssertEqual(graceDue(), [])
  }

  func testRejectedReloadClearsRetainedStatusImmediately() throws {
    let fixture = try PluginFixtureKit.make(
      id: "statusfailed",
      manifest: PluginFixtureKit.manifest(id: "statusfailed"),
      script: PluginFixtureKit.script(
        onHandshake: """
          spawns = len(open(os.path.join(D, "spawns")).read().splitlines())
          if spawns == 1:
            \(PluginFixtureKit.handshakeOK)
          else:
            reply_err(req_id, "unavailable")
          """))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait() }
    process.start()
    waitUntilTrue("initial startup") { process.runtimeStateSnapshot() == .running }
    process.applyStatusSegments(["state": .text(value: "ready")])
    process.reload(reason: "plugins_reload")
    waitUntilTrue("reload failed") { process.runtimeStateSnapshot() == .failed }
    XCTAssertEqual(process.statusBarInfo().statusSegments, [:])
  }

  // MARK: 8. Socket EOF shutdown & escalation

  func testSocketEOFShutdownIsCleanWithoutSignalEscalation() throws {
    let fixture = try PluginFixtureKit.make(
      id: "eofclean",
      manifest: PluginFixtureKit.manifest(id: "eofclean"),
      script: PluginFixtureKit.script())
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    process.start()
    waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }
    let pid = try XCTUnwrap(process.statusSnapshot().pid)
    let started = CFAbsoluteTimeGetCurrent()
    process.stopAndWait(reason: "test")
    XCTAssertLessThan(
      CFAbsoluteTimeGetCurrent() - started, 1.0, "clean EOF exit avoids SIGTERM wait")
    XCTAssertNotEqual(kill(pid_t(pid), 0), 0)
  }

  func testLingeringPluginIsKilledByEscalationWithinTwoSeconds() throws {
    let fixture = try PluginFixtureKit.make(
      id: "linger",
      manifest: PluginFixtureKit.manifest(id: "linger"),
      script: PluginFixtureKit.script(
        prologue: "import signal\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)",
        epilogue: "while True:\n  time.sleep(0.05)"))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    process.start()
    waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }
    let pid = try XCTUnwrap(process.statusSnapshot().pid)
    let started = CFAbsoluteTimeGetCurrent()
    process.stopAndWait(reason: "test")
    let elapsed = CFAbsoluteTimeGetCurrent() - started
    XCTAssertLessThan(elapsed, 2.5, "escalation must kill within ~1.5s: \(elapsed)s")
    waitUntilTrue("lingering pid dead") { kill(pid_t(pid), 0) != 0 }
  }

  // MARK: 8b. Publish then exit

  func testPublishThenExitPluginRestsOnceItsCatalogLandedWithoutARestart() throws {
    let fixture = try PluginFixtureKit.make(
      id: "catalogexit",
      manifest: PluginFixtureKit.manifest(id: "catalogexit", extra: Self.catalogManifestExtra),
      script: Self.publishThenExitScript())
    defer { fixture.cleanup() }
    let store = PluginCatalogStore()
    try withSeams(restartDelay: immediateRestartDelay) {
      let process = try makeProcess(fixture, store: store)
      XCTAssertEqual(process.manifest.activation, .publishThenExit)
      process.start()
      waitUntilTrue("published") { process.runtimeStateSnapshot() == .published }
      waitUntilTrue("catalog landed") { store.rows(for: "catalogexit").count == 2_000 }
      let status = process.statusSnapshot()
      XCTAssertEqual(status.state, "published")
      XCTAssertEqual(status.activation, "publish_then_exit")
      XCTAssertNil(status.pid)
      XCTAssertNil(status.lastError)
      XCTAssertEqual(status.restartCount, 0)
      nonisolated(unsafe) var outcome: PluginPerformOutcome?
      process.perform(
        .resolve(
          item: ProtocolV1.Item(id: "r1", source: "fix.items", title: "Row 1"), confirmed: nil,
          variant: nil, targetPID: nil)
      ) { outcome = $0 }
      waitUntilTrue("perform settles") { outcome != nil }
      XCTAssertEqual(outcome, .unhandled)
      settleRunLoop(0.3)
      XCTAssertEqual(fixture.spawnCount(), 1)
      process.stopAndWait(reason: "test")
      XCTAssertEqual(store.rows(for: "catalogexit").count, 2_000)
    }
  }

  func testPublishThenExitRunsAgainOnReloadAndOnAWatchedFileChange() throws {
    let fixture = try PluginFixtureKit.make(
      id: "catalogwatch",
      manifest: PluginFixtureKit.manifest(
        id: "catalogwatch",
        extra: Self.catalogManifestExtra + #", "watch_settings": ["file"]"#
          + #", "settings": {"file": {"type": "string", "description": "The file."}}"#),
      script: Self.publishThenExitScript(rows: 3))
    defer { fixture.cleanup() }
    let watched = fixture.baseDataDir.appendingPathComponent("snippets.toml")
    let process = PluginProcess(
      root: fixture.root,
      manifest: try PluginManifest.load(from: fixture.root),
      origin: .official,
      baseDataDir: fixture.baseDataDir,
      watchFiles: false,
      settings: ["file": .string(watched.path)],
      installLogDirectory: fixture.baseDataDir.appendingPathComponent("install-logs"))
    defer { process.stopAndWait(reason: "test") }
    process.start()
    waitUntilTrue("published") { process.runtimeStateSnapshot() == .published }
    XCTAssertEqual(fixture.spawnCount(), 1)
    try "unrelated".write(
      to: fixture.baseDataDir.appendingPathComponent("other.txt"), atomically: true, encoding: .utf8
    )
    settleRunLoop(0.3)
    XCTAssertEqual(fixture.spawnCount(), 1)

    process.reload(reason: "test_reload")
    waitUntilTrue("ran again on reload") { fixture.spawnCount() == 2 }
    waitUntilTrue("published again") { process.runtimeStateSnapshot() == .published }

    try "shrug = \"s\"\n".write(to: watched, atomically: false, encoding: .utf8)
    waitUntilTrue("ran again once the watched file appeared") { fixture.spawnCount() == 3 }
    waitUntilTrue("published after the file appeared") {
      process.runtimeStateSnapshot() == .published
    }

    try "shrug = \"t\"\n".write(to: watched, atomically: true, encoding: .utf8)
    waitUntilTrue("ran again on the replaced file") { fixture.spawnCount() == 4 }
    waitUntilTrue("published after the replacement") {
      process.runtimeStateSnapshot() == .published
    }
  }

  func testPublishThenExitCrashStillBacksOffAndParks() throws {
    let fixture = try PluginFixtureKit.make(
      id: "catalogcrash",
      manifest: PluginFixtureKit.manifest(id: "catalogcrash", extra: Self.catalogManifestExtra),
      script: Self.publishThenExitScript(rows: 1, epilogue: "sys.exit(7)"))
    defer { fixture.cleanup() }
    let store = PluginCatalogStore()
    try withSeams(attempts: 1, windowSeconds: 60, restartDelay: immediateRestartDelay) {
      let process = try makeProcess(fixture, store: store)
      defer { process.stopAndWait(reason: "test") }
      process.start()
      waitUntilTrue("parks in failed") { process.runtimeStateSnapshot() == .failed }
      XCTAssertEqual(fixture.spawnCount(), 2)
      XCTAssertTrue(
        process.statusSnapshot().lastError?.contains("restart loop exhausted") == true)
      XCTAssertTrue(store.rows(for: "catalogcrash").isEmpty)
    }
  }

  func testPublishThenExitExitingZeroWithoutHandshakeInterruptsOnEOF() throws {
    let fixture = try PluginFixtureKit.make(
      id: "catalognoinit",
      manifest: PluginFixtureKit.manifest(id: "catalognoinit", extra: Self.catalogManifestExtra),
      script: PluginFixtureKit.script(prologue: "sys.exit(0)"))
    defer { fixture.cleanup() }
    let store = PluginCatalogStore()
    try withSeams(attempts: 0, windowSeconds: 60, restartDelay: immediateRestartDelay) {
      let process = try makeProcess(fixture, store: store)
      defer { process.stopAndWait(reason: "test") }
      process.start()
      waitUntilTrue("fails on EOF without handshake") { process.runtimeStateSnapshot() == .failed }
      XCTAssertTrue(store.rows(for: "catalognoinit").isEmpty)
      XCTAssertEqual(fixture.spawnCount(), 1)
    }
  }

  func testClosingStderrEarlyKeepsPluginHealthy() throws {
    let fixture = try PluginFixtureKit.make(
      id: "stderreof",
      manifest: PluginFixtureKit.manifest(id: "stderreof"),
      script: PluginFixtureKit.script(prologue: "os.close(2)"))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }
    let settled = expectation(description: "perform succeeds after stderr EOF")
    process.perform(
      .command(
        command: "stderreof", subcommand: "go", args: [], context: nil, count: nil, confirmed: nil,
        variant: nil, targetPID: nil)
    ) {
      outcome in
      if case .performed = outcome {
        settled.fulfill()
      } else {
        XCTFail("expected performed, got \(outcome)")
      }
    }
    wait(for: [settled], timeout: 5)
  }

  func testWatchedSettingPathsResolveTildeAndRelativePaths() {
    let root = URL(fileURLWithPath: "/plugins/snippets")
    let paths = PluginProcess.watchedSettingPaths(
      names: ["file", "extra", "blank", "count", "missing"],
      settings: [
        "file": .string("~/snips.toml"), "extra": .string("data/more.json"),
        "blank": .string("  "), "count": .int(3), "other": .string("/never/watched"),
      ],
      root: root, home: "/Users/me")
    XCTAssertEqual(paths.map(\.path), ["/Users/me/snips.toml", "/plugins/snippets/data/more.json"])
    XCTAssertEqual(
      PluginProcess.watchedSettingPaths(
        names: ["file"], settings: ["file": .string("~")], root: root, home: "/Users/me"
      ).map(\.path), ["/Users/me"])
  }

  // MARK: 9. Lazy activation & Live sources

  func testOnDemandPluginSpawnsOnFirstPerformAndReusesTheProcess() throws {
    let fixture = try PluginFixtureKit.make(
      id: "ondemand",
      manifest: PluginFixtureKit.manifest(
        id: "ondemand",
        extra: #""commands": [{ "command": "ondemand", "subcommand": "run", "description": "x" }]"#),
      script: PluginFixtureKit.script())
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    settleRunLoop(0.25)
    XCTAssertEqual(fixture.spawnCount(), 0)

    for _ in 0..<2 {
      let done = expectation(description: "perform")
      process.perform(
        .command(
          command: "ondemand", subcommand: "run", args: [], context: nil, count: nil,
          confirmed: nil, variant: nil, targetPID: nil)
      ) { outcome in
        if case .performed = outcome { done.fulfill() } else { XCTFail("got \(outcome)") }
      }
      wait(for: [done], timeout: 8)
    }
    XCTAssertEqual(fixture.spawnCount(), 1, "reuses the spawned process")
  }

  func testAFirstSearchSpawnsAColdLivePluginAndAnswersItsRows() throws {
    let fixture = try PluginFixtureKit.make(
      id: "coldlive",
      manifest: PluginFixtureKit.manifest(
        id: "coldlive",
        extra: #""sources": [{ "name": "coldlive.items", "type": "items", "live": "per_scope" }]"#),
      script: PluginFixtureKit.script(
        onQuery: """
          reply_ok(req_id, {"items": [{"id": "live-1", "source": "coldlive.items", "title": "Live Row"}]})
          """))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    settleRunLoop(0.2)
    XCTAssertEqual(fixture.spawnCount(), 0)

    let done = expectation(description: "search answered")
    nonisolated(unsafe) var titles: [String] = []
    process.search(source: "coldlive.items", query: "", scoped: true) { rows in
      titles = rows.map(\.title)
      done.fulfill()
    }
    wait(for: [done], timeout: 8)
    XCTAssertEqual(titles, ["Live Row"])
    XCTAssertEqual(fixture.spawnCount(), 1)
  }

  // MARK: 10. Confirmed performs

  func testConfirmedPerformsHandEachConsentOutOnceWhileInFlight() {
    var performs = ConfirmedPerforms()
    XCTAssertFalse(performs.claim())
    let first = performs.begin()
    XCTAssertTrue(performs.claim())
    XCTAssertFalse(performs.claim())
    performs.end(first)
    XCTAssertFalse(performs.claim())

    let second = performs.begin()
    let third = performs.begin()
    XCTAssertTrue(performs.claim())
    performs.end(second)
    XCTAssertTrue(performs.claim())
    XCTAssertFalse(performs.claim())
    performs.end(third)
    XCTAssertFalse(performs.claim())
  }

  func testOnlyAConfirmedPerformInFlightGrantsItsConsentToAHostCall() throws {
    let fixture = try PluginFixtureKit.make(
      id: "consent",
      manifest: PluginFixtureKit.manifest(
        id: "consent",
        extra: #""commands": [{ "command": "consent", "subcommand": "go", "description": "x" }]"#),
      script: PluginFixtureKit.script(
        onPerform: """
          record("performs", raw_json)
          if "late" in (params.get("args") or []):
            time.sleep(0.4)
            send({"kind": "call", "id": 77, "method": "host.app", "params_bytes": bytes([1])})
          else:
            send({"kind": "call", "id": 77, "method": "host.app", "params_bytes": bytes([1])})
            while True:
              nxt = read_frame()
              if nxt is None: break
              if nxt[1].get("kind") == "reply" and nxt[1].get("id") == 77:
                break
            reply_ok(req_id, {})
          """))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    let lock = NSLock()
    nonisolated(unsafe) var claims: [[Bool]] = []
    process.onHostRequest = { _, _, _, scope, reply in
      let asked = [scope.claimConfirmedPerform(), scope.claimConfirmedPerform()]
      lock.lock()
      claims.append(asked)
      lock.unlock()
      reply(.ok(ProtocolV1.OkReply(ok: true).encodeBinary()))
    }
    func claimed() -> [[Bool]] {
      lock.lock()
      defer { lock.unlock() }
      return claims
    }
    func perform(confirmed: Bool, args: [String] = [], timeoutMs: Int? = nil)
      -> PluginPerformOutcome?
    {
      let done = expectation(description: "perform")
      nonisolated(unsafe) var outcome: PluginPerformOutcome?
      process.perform(
        .command(
          command: "consent", subcommand: "go", args: args, context: nil, count: nil,
          confirmed: confirmed ? true : nil, variant: nil, targetPID: nil),
        timeoutMs: timeoutMs
      ) {
        outcome = $0
        done.fulfill()
      }
      wait(for: [done], timeout: 8)
      return outcome
    }
    process.start()

    XCTAssertEqual(
      perform(confirmed: false), .performed(pid: nil, navigationURL: nil, message: nil))
    XCTAssertEqual(claimed(), [[false, false]])
    XCTAssertEqual(
      perform(confirmed: true), .performed(pid: nil, navigationURL: nil, message: nil))
    XCTAssertEqual(claimed().last, [true, false])
    XCTAssertEqual(
      perform(confirmed: false), .performed(pid: nil, navigationURL: nil, message: nil))
    XCTAssertEqual(claimed().last, [false, false])

    XCTAssertEqual(
      perform(confirmed: true, args: ["late"], timeoutMs: 150),
      .failed("no reply within the perform deadline"))
    waitUntilTrue("the late host call arrived") { claimed().count == 4 }
    XCTAssertEqual(claimed().last, [false, false])
  }

  func testRequestsCarryWhatIsLeftOfTheirDeadline() throws {
    let fixture = try PluginFixtureKit.make(
      id: "deadline",
      manifest: PluginFixtureKit.manifest(
        id: "deadline",
        extra: #""commands": [{ "command": "deadline", "subcommand": "run", "description": "x" }]"#),
      script: PluginFixtureKit.script(
        onPerform: "record(\"perform\", raw_json)\n" + PluginFixtureKit.performOK))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    let done = expectation(description: "perform")
    process.perform(
      .command(
        command: "deadline", subcommand: "run", args: [], context: nil, count: nil, confirmed: nil,
        variant: nil, targetPID: nil),
      timeoutMs: 3_000
    ) { _ in done.fulfill() }
    wait(for: [done], timeout: 8)
    let line = try String(
      contentsOf: fixture.dataDir.appendingPathComponent("perform"), encoding: .utf8)
    let frame = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    let deadline = try XCTUnwrap(frame["deadline_ms"] as? Int)
    XCTAssertTrue((1...3_000).contains(deadline), "\(deadline)")

    let now = DispatchTime.now()
    XCTAssertEqual(
      PluginProcess.remainingMilliseconds(until: now + .milliseconds(250), now: now), 250)
    XCTAssertEqual(
      PluginProcess.remainingMilliseconds(until: now, now: now + .seconds(1)), 1)
  }

  // MARK: 11. Status-bound activation & Parked perform

  func testStatusBoundPluginSpawnsOnceObservedAndStopsWhenNothingShowsIt() throws {
    let fixture = try PluginFixtureKit.make(
      id: "statusbound",
      manifest: PluginFixtureKit.manifest(id: "statusbound"),
      script: PluginFixtureKit.script())
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture, statusObserved: false)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    settleRunLoop(0.25)
    XCTAssertEqual(fixture.spawnCount(), 0)
    process.setStatusObserved(true)
    waitUntilTrue("running when observed") { process.runtimeStateSnapshot() == .running }
    XCTAssertEqual(fixture.spawnCount(), 1)
    process.setStatusObserved(false)
    waitUntilTrue("stops when unobserved") { process.runtimeStateSnapshot() == .stopped }
  }

  func testPerformAgainstParkedPluginSettlesUnhandledImmediately() throws {
    let fixture = try PluginFixtureKit.make(
      id: "parked",
      manifest: PluginFixtureKit.manifest(id: "parked"),
      script: PluginFixtureKit.script(onHandshake: #"reply_err(req_id, "disabled")"#))
    defer { fixture.cleanup() }
    let process = try makeProcess(fixture)
    defer { process.stopAndWait(reason: "test") }
    process.start()
    waitUntilTrue("parked") { process.runtimeStateSnapshot() == .failed }
    let done = expectation(description: "unhandled")
    process.perform(
      .command(
        command: "parked", subcommand: "go", args: [], context: nil, count: nil, confirmed: nil,
        variant: nil, targetPID: nil)
    ) {
      outcome in
      XCTAssertEqual(outcome, .unhandled)
      done.fulfill()
    }
    wait(for: [done], timeout: 5)
  }
}
