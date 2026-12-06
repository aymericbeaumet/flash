#!/usr/bin/env python3
"""Multi-language code generator for Flash Plugin Protocol v1.

Reads protocol/v1.json (single source of truth), validates its schema, emits a
normalized language-neutral IR (protocol/ir.json), and generates idiomatic safe
Swift and zero-unsafe Rust direct binary cursor codecs (no CBOR, no JSON wire,
no intermediate AST on typed messages). Uses Python 3 stdlib only.
"""

from __future__ import annotations

import argparse
import difflib
import hashlib
import json
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Any

PRIMITIVE_TYPES = frozenset(
    {"bool", "i32", "i64", "u16", "u32", "u64", "f64", "string", "bytes", "any"}
)

SWIFT_KEYWORDS = frozenset(
    {
        "associatedtype",
        "class",
        "deinit",
        "enum",
        "extension",
        "fileprivate",
        "func",
        "import",
        "init",
        "inout",
        "internal",
        "let",
        "open",
        "operator",
        "private",
        "precedencegroup",
        "protocol",
        "public",
        "rethrows",
        "static",
        "struct",
        "subscript",
        "typealias",
        "var",
        "break",
        "case",
        "catch",
        "continue",
        "default",
        "defer",
        "do",
        "else",
        "fallthrough",
        "for",
        "guard",
        "if",
        "in",
        "repeat",
        "return",
        "throw",
        "switch",
        "where",
        "while",
        "as",
        "false",
        "is",
        "nil",
        "self",
        "Self",
        "super",
        "throws",
        "true",
        "try",
    }
)

RUST_KEYWORDS = frozenset(
    {
        "as",
        "async",
        "await",
        "break",
        "const",
        "continue",
        "crate",
        "dyn",
        "else",
        "enum",
        "extern",
        "false",
        "fn",
        "for",
        "if",
        "impl",
        "in",
        "let",
        "loop",
        "match",
        "mod",
        "move",
        "mut",
        "pub",
        "ref",
        "return",
        "self",
        "Self",
        "static",
        "struct",
        "super",
        "trait",
        "true",
        "type",
        "unsafe",
        "use",
        "where",
        "while",
    }
)

ACRONYMS = {"id": "ID", "pid": "PID", "url": "URL", "ax": "AX", "ae": "AE", "fd": "FD"}


def to_camel(name: str) -> str:
    parts = re.split(r"[_.\-:]", name)
    parts = [p for p in parts if p]
    if not parts:
        return name
    head = parts[0].lower()
    tail = [ACRONYMS.get(p.lower(), p.capitalize()) for p in parts[1:]]
    return head + "".join(tail)


def to_pascal(name: str) -> str:
    parts = re.split(r"[_.\-:]", name)
    parts = [p for p in parts if p]
    return "".join(ACRONYMS.get(p.lower(), p.capitalize()) for p in parts)


def to_rust_pascal(name: str) -> str:
    parts = re.split(r"[_.\-:]", name)
    parts = [p for p in parts if p]
    return "".join(p.capitalize() for p in parts)


def to_snake(name: str) -> str:
    s1 = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1_\2", name)
    s2 = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", s1)
    return re.sub(r"[.\-:]+", "_", s2).lower()


def to_screaming_snake(name: str) -> str:
    return to_snake(name).upper()


def swift_ident(name: str) -> str:
    return f"`{name}`" if name in SWIFT_KEYWORDS else name


def rust_ident(name: str) -> str:
    return f"r#{name}" if name in RUST_KEYWORDS else name


def swift_string(value: str) -> str:
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def rust_string(value: str) -> str:
    return swift_string(value)


def normalize_type_ref(ref: Any, defined_types: set[str], ctx: str) -> dict[str, Any]:
    if isinstance(ref, str):
        if ref in PRIMITIVE_TYPES:
            return {"kind": "primitive", "name": ref}
        if ref in defined_types:
            return {"kind": "ref", "name": ref}
        raise ValueError(f"{ctx}: unknown type reference {ref!r}")
    if isinstance(ref, dict):
        if "array" in ref and len(ref) == 1:
            return {
                "kind": "array",
                "element": normalize_type_ref(ref["array"], defined_types, f"{ctx}[]"),
            }
        if "optional" in ref and len(ref) == 1:
            return {
                "kind": "optional",
                "inner": normalize_type_ref(ref["optional"], defined_types, f"{ctx}?"),
            }
        if "map" in ref and len(ref) == 1:
            mapping = ref["map"]
            if mapping.get("key") != "string":
                raise ValueError(f"{ctx}: map keys must be 'string', got {mapping.get('key')!r}")
            return {
                "kind": "map",
                "key": {"kind": "primitive", "name": "string"},
                "value": normalize_type_ref(mapping["value"], defined_types, f"{ctx}{{}}"),
            }
    raise ValueError(f"{ctx}: malformed type reference {ref!r}")


def normalize_fields(
    fields: list[dict[str, Any]], defined_types: set[str], ctx: str
) -> list[dict[str, Any]]:
    seen: set[str] = set()
    out: list[dict[str, Any]] = []
    for field in fields:
        wire = field["name"]
        if wire in seen:
            raise ValueError(f"{ctx}: duplicate field {wire!r}")
        seen.add(wire)
        required = bool(field.get("required", True))
        tref = normalize_type_ref(field["type"], defined_types, f"{ctx}.{wire}")
        out.append(
            {
                "wire": wire,
                "camel": to_camel(wire),
                "snake": to_snake(wire),
                "type": tref,
                "required": required,
                "doc": field.get("doc", ""),
            }
        )
    return out


def build_ir(spec: dict[str, Any], spec_bytes: bytes) -> dict[str, Any]:
    if spec.get("protocol_version") != 1:
        raise ValueError(f"expected protocol_version 1, got {spec.get('protocol_version')!r}")

    transport = spec["transport"]
    if transport.get("header_bytes") != 16:
        raise ValueError(f"expected 16-byte header, got {transport.get('header_bytes')!r}")

    frame_kinds = transport.get("frame_kinds", {})
    seen_fk: set[int] = set()
    for fk_name, fk_val in frame_kinds.items():
        if not isinstance(fk_val, int) or not (1 <= fk_val <= 255):
            raise ValueError(f"frame_kind {fk_name}: tag must be 1..=255, got {fk_val!r}")
        if fk_val in seen_fk:
            raise ValueError(f"frame_kind {fk_name}: duplicate tag {fk_val}")
        seen_fk.add(fk_val)

    raw_types: dict[str, Any] = spec["types"]
    defined_types = set(raw_types.keys())

    seen_method_tags: set[int] = set()
    for direction, lo, hi in (("host_to_plugin", 1, 63), ("plugin_to_host", 64, 127)):
        for method_name, method in spec["methods"][direction].items():
            tag = method.get("tag")
            if not isinstance(tag, int) or not (lo <= tag <= hi):
                raise ValueError(f"method {method_name}: tag must be {lo}..={hi}, got {tag!r}")
            if tag in seen_method_tags:
                raise ValueError(f"method {method_name}: duplicate tag {tag}")
            seen_method_tags.add(tag)
            for role in ("params", "reply"):
                target = method[role]
                if target != "any" and target not in defined_types:
                    raise ValueError(f"method {method_name}.{role}: unknown type {target!r}")

    event_names = set(spec["host_events"]["names"])
    for rep in spec["host_events"]["replacement"]:
        if rep not in event_names:
            raise ValueError(f"replacement event {rep!r} is not in host_events.names")

    caps = set(spec["capabilities"])
    for method_name, method in spec["methods"]["plugin_to_host"].items():
        cap = method.get("capability")
        if cap is not None and cap not in caps:
            raise ValueError(f"method {method_name}: unknown capability {cap!r}")

    ir_types: list[dict[str, Any]] = []
    for type_name, decl in raw_types.items():
        kind = decl["kind"]
        doc = decl.get("doc", "")
        if kind == "struct":
            ir_types.append(
                {
                    "name": type_name,
                    "kind": "struct",
                    "doc": doc,
                    "fields": normalize_fields(decl["fields"], defined_types, type_name),
                }
            )
        elif kind == "string_enum":
            seen_wires: set[str] = set()
            values = []
            for idx, item in enumerate(decl["values"]):
                wire = item["wire"]
                if wire in seen_wires:
                    raise ValueError(f"{type_name}: duplicate wire value {wire!r}")
                seen_wires.add(wire)
                values.append(
                    {
                        "tag": idx,
                        "pascal": item["name"],
                        "camel": to_camel(wire),
                        "wire": wire,
                        "doc": item.get("doc", ""),
                    }
                )
            ir_types.append(
                {
                    "name": type_name,
                    "kind": "string_enum",
                    "doc": doc,
                    "values": values,
                }
            )
        elif kind == "tagged_enum":
            tag = decl["tag"]
            seen_wires = set()
            variants = []
            for idx, var in enumerate(decl["variants"]):
                wire = var["wire"]
                if wire in seen_wires:
                    raise ValueError(f"{type_name}: duplicate variant wire {wire!r}")
                seen_wires.add(wire)
                vfields = normalize_fields(
                    var.get("fields", []), defined_types, f"{type_name}.{var['name']}"
                )
                for vf in vfields:
                    if vf["wire"] == tag:
                        raise ValueError(
                            f"{type_name}.{var['name']}: field {tag!r} collides with enum tag"
                        )
                variants.append(
                    {
                        "tag": idx,
                        "pascal": var["name"],
                        "camel": to_camel(wire),
                        "wire": wire,
                        "doc": var.get("doc", ""),
                        "fields": vfields,
                    }
                )
            ir_types.append(
                {
                    "name": type_name,
                    "kind": "tagged_enum",
                    "doc": doc,
                    "tag": tag,
                    "variants": variants,
                }
            )
        else:
            raise ValueError(f"{type_name}: unsupported type kind {kind!r}")

    return {
        "generator": "generate-protocol.py",
        "schema_version": spec["schema_version"],
        "protocol_version": spec["protocol_version"],
        "spec_sha256": hashlib.sha256(spec_bytes).hexdigest(),
        "transport": transport,
        "deadlines_ms": spec["deadlines_ms"],
        "quotas": spec["quotas"],
        "transport_limits": spec["transport_limits"],
        "timers": spec["timers"],
        "ax_snapshot": spec["ax_snapshot"],
        "apple_events": spec["apple_events"],
        "perform_command": spec["perform_command"],
        "command_args": spec["command_args"],
        "capabilities": spec["capabilities"],
        "host_events": spec["host_events"],
        "log_levels": spec["log_levels"],
        "trace": spec["trace"],
        "errors": spec["errors"],
        "methods": spec["methods"],
        "types": ir_types,
    }


# ---------------------------------------------------------------------------
# Swift code generation (100% safe, zero Unsafe*, zero Codable on wire)
# ---------------------------------------------------------------------------


def swift_type(tref: dict[str, Any]) -> str:
    kind = tref["kind"]
    if kind == "primitive":
        return {
            "bool": "Bool",
            "i32": "Int32",
            "i64": "Int64",
            "u16": "UInt16",
            "u32": "UInt32",
            "u64": "UInt64",
            "f64": "Double",
            "string": "String",
            "bytes": "Data",
            "any": "ProtocolV1Value",
        }[tref["name"]]
    if kind == "ref":
        return f"ProtocolV1.{tref['name']}"
    if kind == "array":
        return f"[{swift_type(tref['element'])}]"
    if kind == "optional":
        return f"{swift_type(tref['inner'])}?"
    if kind == "map":
        return f"[String: {swift_type(tref['value'])}]"
    raise ValueError(f"unsupported IR type kind {kind!r}")


def swift_int(val: int) -> str:
    return f"{val:_}" if abs(val) >= 10_000 else str(val)


def emit_swift_doc(lines: list[str], doc: str, indent: str) -> None:
    if not doc:
        return
    width = 98 - len(indent) - 4
    for raw in doc.splitlines():
        words = raw.split()
        if not words:
            lines.append(f"{indent}///")
            continue
        cur = words[0]
        for w in words[1:]:
            if len(cur) + 1 + len(w) <= width:
                cur += " " + w
            else:
                lines.append(f"{indent}/// {cur}")
                cur = w
        lines.append(f"{indent}/// {cur}")


def emit_swift_constants_block(
    lines: list[str], enum_name: str, mapping: dict[str, Any], indent: str
) -> None:
    lines.append(f"{indent}enum {enum_name} {{")
    inner = indent + "  "
    for key, val in mapping.items():
        cname = swift_ident(to_camel(key))
        if isinstance(val, bool):
            lines.append(f"{inner}static let {cname}: Bool = {'true' if val else 'false'}")
        elif isinstance(val, int):
            lines.append(f"{inner}static let {cname}: Int = {swift_int(val)}")
        elif isinstance(val, str):
            line = f"{inner}static let {cname}: String = {swift_string(val)}"
            if len(line) <= 100:
                lines.append(line)
            else:
                lines.append(f"{inner}static let {cname}: String =")
                lines.append(f"{inner}  {swift_string(val)}")
        elif isinstance(val, list) and all(isinstance(x, str) for x in val):
            lines.append(f"{inner}static let {cname}: [String] = [")
            for item in val:
                lines.append(f"{inner}  {swift_string(item)},")
            lines.append(f"{inner}]")
    lines.append(f"{indent}}}")
    lines.append("")


def emit_swift_write_expr(
    lines: list[str], tref: dict[str, Any], expr: str, indent: str, tag: str = "0"
) -> None:
    kind = tref["kind"]
    if kind == "primitive":
        fn = {
            "bool": "writeBool",
            "i32": "writeI32",
            "i64": "writeI64",
            "u16": "writeU16",
            "u32": "writeU32",
            "u64": "writeU64",
            "f64": "writeF64",
            "string": "writeString",
            "bytes": "writeBytes",
        }.get(tref["name"])
        if fn:
            lines.append(f"{indent}writer.{fn}({expr})")
        else:
            lines.append(f"{indent}{expr}.writeBinary(to: &writer)")
    elif kind == "ref":
        lines.append(f"{indent}{expr}.writeBinary(to: &writer)")
    elif kind == "optional":
        v = f"optVal{tag}"
        lines.append(f"{indent}if let {v} = {expr} {{")
        lines.append(f"{indent}  writer.writeU8(1)")
        emit_swift_write_expr(lines, tref["inner"], v, indent + "  ", f"{tag}O")
        lines.append(f"{indent}}} else {{")
        lines.append(f"{indent}  writer.writeU8(0)")
        lines.append(f"{indent}}}")
    elif kind == "array":
        v = f"elem{tag}"
        lines.append(f"{indent}writer.writeU32(UInt32({expr}.count))")
        lines.append(f"{indent}for {v} in {expr} {{")
        emit_swift_write_expr(lines, tref["element"], v, indent + "  ", f"{tag}A")
        lines.append(f"{indent}}}")
    elif kind == "map":
        k = f"mapKey{tag}"
        lines.append(f"{indent}writer.writeU32(UInt32({expr}.count))")
        lines.append(f"{indent}for {k} in {expr}.keys.sorted() {{")
        lines.append(f"{indent}  writer.writeString({k})")
        emit_swift_write_expr(lines, tref["value"], f"{expr}[{k}]!", indent + "  ", f"{tag}M")
        lines.append(f"{indent}}}")
    else:
        raise ValueError(f"unsupported IR type kind {kind!r}")


def emit_swift_read_binding(
    lines: list[str], tref: dict[str, Any], target: str, indent: str, tag: str = "0"
) -> None:
    kind = tref["kind"]
    if kind == "primitive":
        fn = {
            "bool": "readBool",
            "i32": "readI32",
            "i64": "readI64",
            "u16": "readU16",
            "u32": "readU32",
            "u64": "readU64",
            "f64": "readF64",
            "string": "readString",
            "bytes": "readBytes",
        }.get(tref["name"])
        if fn:
            lines.append(f"{indent}let {target} = try reader.{fn}()")
        else:
            lines.append(f"{indent}let {target} = try ProtocolV1Value(binaryReader: &reader)")
    elif kind == "ref":
        lines.append(f"{indent}let {target} = try ProtocolV1.{tref['name']}(binaryReader: &reader)")
    elif kind == "optional":
        inner_ty = swift_type(tref["inner"])
        lines.append(f"{indent}let {target}: {inner_ty}?")
        lines.append(f"{indent}if try reader.readOptionPresent() {{")
        v = f"optVal{tag}"
        emit_swift_read_binding(lines, tref["inner"], v, indent + "  ", f"{tag}O")
        lines.append(f"{indent}  {target} = {v}")
        lines.append(f"{indent}}} else {{")
        lines.append(f"{indent}  {target} = nil")
        lines.append(f"{indent}}}")
    elif kind == "array":
        elem_ty = swift_type(tref["element"])
        cnt = f"arrCount{tag}"
        arr = f"arrBuf{tag}"
        item = f"arrItem{tag}"
        lines.append(f"{indent}let {cnt} = try reader.readCount(minElementBytes: 1)")
        lines.append(f"{indent}var {arr}: [{elem_ty}] = []")
        lines.append(f"{indent}{arr}.reserveCapacity({cnt})")
        lines.append(f"{indent}for _ in 0..<{cnt} {{")
        emit_swift_read_binding(lines, tref["element"], item, indent + "  ", f"{tag}A")
        lines.append(f"{indent}  {arr}.append({item})")
        lines.append(f"{indent}}}")
        lines.append(f"{indent}let {target} = {arr}")
    elif kind == "map":
        val_ty = swift_type(tref["value"])
        cnt = f"mapCount{tag}"
        mp = f"mapBuf{tag}"
        mk = f"mapKey{tag}"
        mv = f"mapVal{tag}"
        lines.append(f"{indent}let {cnt} = try reader.readCount(minElementBytes: 4)")
        lines.append(f"{indent}var {mp}: [String: {val_ty}] = [:]")
        lines.append(f"{indent}{mp}.reserveCapacity({cnt})")
        lines.append(f"{indent}for _ in 0..<{cnt} {{")
        lines.append(f"{indent}  let {mk} = try reader.readString()")
        emit_swift_read_binding(lines, tref["value"], mv, indent + "  ", f"{tag}M")
        lines.append(f"{indent}  guard {mp}.updateValue({mv}, forKey: {mk}) == nil else {{")
        lines.append(f"{indent}    throw ProtocolV1BinaryError.duplicateMapKey({mk})")
        lines.append(f"{indent}  }}")
        lines.append(f"{indent}}}")
        lines.append(f"{indent}let {target} = {mp}")
    else:
        raise ValueError(f"unsupported IR type kind {kind!r}")


SWIFT_BINARY_PREAMBLE = """
/// Error thrown when decoding a Protocol v1 binary payload or 16-byte header.
enum ProtocolV1BinaryError: Error, Equatable, Sendable {
  case truncated
  case invalidBool(UInt8)
  case invalidOptionTag(UInt8)
  case invalidEnumTag(UInt8)
  case invalidValueTag(UInt8)
  case invalidUTF8
  case duplicateMapKey(String)
  case nestingTooDeep
  case lengthOverflow
  case trailingBytes(Int)
  case invalidHeader(String)
}

/// Direct zero-AST binary encoding/decoding protocol for Protocol v1 wire types.
protocol ProtocolV1BinaryCodable: Sendable {
  func writeBinary(to writer: inout ProtocolV1.BinaryWriter)
  init(binaryReader reader: inout ProtocolV1.BinaryReader) throws
}

extension ProtocolV1BinaryCodable {
  func encodeBinary() -> Data {
    var writer = ProtocolV1.BinaryWriter()
    writeBinary(to: &writer)
    return writer.finish()
  }

  static func decodeBinary(_ data: Data) throws -> Self {
    var reader = ProtocolV1.BinaryReader(data)
    let value = try Self(binaryReader: &reader)
    guard reader.remaining == 0 else {
      throw ProtocolV1BinaryError.trailingBytes(reader.remaining)
    }
    return value
  }

  static func decodeBinary(_ bytes: [UInt8]) throws -> Self {
    var reader = ProtocolV1.BinaryReader(bytes)
    let value = try Self(binaryReader: &reader)
    guard reader.remaining == 0 else {
      throw ProtocolV1BinaryError.trailingBytes(reader.remaining)
    }
    return value
  }
}

/// Dynamic value for untyped Protocol v1 slots (`any`: config maps, host event
/// payloads, and AX extra attributes). Encodes directly with a 1-byte type tag
/// and zero `Unsafe*` pointer operations.
enum ProtocolV1Value: Sendable, Equatable, Hashable, ProtocolV1BinaryCodable {
  case null
  case bool(Bool)
  case int(Int64)
  case uint(UInt64)
  case double(Double)
  case string(String)
  case bytes(Data)
  case array([ProtocolV1Value])
  case object([String: ProtocolV1Value])

  func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
    switch self {
    case .null:
      writer.writeU8(0)
    case .bool(let value):
      writer.writeU8(1)
      writer.writeBool(value)
    case .int(let value):
      writer.writeU8(2)
      writer.writeI64(value)
    case .uint(let value):
      writer.writeU8(3)
      writer.writeU64(value)
    case .double(let value):
      writer.writeU8(4)
      writer.writeF64(value)
    case .string(let value):
      writer.writeU8(5)
      writer.writeString(value)
    case .bytes(let value):
      writer.writeU8(6)
      writer.writeBytes(value)
    case .array(let list):
      writer.writeU8(7)
      writer.writeU32(UInt32(list.count))
      for item in list {
        item.writeBinary(to: &writer)
      }
    case .object(let map):
      writer.writeU8(8)
      writer.writeU32(UInt32(map.count))
      for key in map.keys.sorted() {
        writer.writeString(key)
        map[key]!.writeBinary(to: &writer)
      }
    }
  }

  init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
    let tag = try reader.readU8()
    switch tag {
    case 0:
      self = .null
    case 1:
      self = .bool(try reader.readBool())
    case 2:
      self = .int(try reader.readI64())
    case 3:
      self = .uint(try reader.readU64())
    case 4:
      self = .double(try reader.readF64())
    case 5:
      self = .string(try reader.readString())
    case 6:
      self = .bytes(try reader.readBytes())
    case 7:
      try reader.enterContainer()
      defer { reader.leaveContainer() }
      let count = try reader.readCount(minElementBytes: 1)
      var list: [ProtocolV1Value] = []
      list.reserveCapacity(count)
      for _ in 0..<count {
        list.append(try ProtocolV1Value(binaryReader: &reader))
      }
      self = .array(list)
    case 8:
      try reader.enterContainer()
      defer { reader.leaveContainer() }
      let count = try reader.readCount(minElementBytes: 5)
      var map: [String: ProtocolV1Value] = [:]
      map.reserveCapacity(count)
      for _ in 0..<count {
        let key = try reader.readString()
        let val = try ProtocolV1Value(binaryReader: &reader)
        guard map.updateValue(val, forKey: key) == nil else {
          throw ProtocolV1BinaryError.duplicateMapKey(key)
        }
      }
      self = .object(map)
    default:
      throw ProtocolV1BinaryError.invalidValueTag(tag)
    }
  }
}
"""


SWIFT_CURSOR_BODY = """
  /// Safe zero-Unsafe* little-endian binary writer.
  struct BinaryWriter: Sendable {
    private(set) var bytes: [UInt8]

    init(capacity: Int = 64) {
      self.bytes = []
      self.bytes.reserveCapacity(capacity)
    }

    mutating func writeU8(_ value: UInt8) {
      bytes.append(value)
    }

    mutating func writeBool(_ value: Bool) {
      bytes.append(value ? 1 : 0)
    }

    mutating func writeU16(_ value: UInt16) {
      bytes.append(UInt8(truncatingIfNeeded: value))
      bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func writeU32(_ value: UInt32) {
      bytes.append(UInt8(truncatingIfNeeded: value))
      bytes.append(UInt8(truncatingIfNeeded: value >> 8))
      bytes.append(UInt8(truncatingIfNeeded: value >> 16))
      bytes.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    mutating func writeU64(_ value: UInt64) {
      bytes.append(UInt8(truncatingIfNeeded: value))
      bytes.append(UInt8(truncatingIfNeeded: value >> 8))
      bytes.append(UInt8(truncatingIfNeeded: value >> 16))
      bytes.append(UInt8(truncatingIfNeeded: value >> 24))
      bytes.append(UInt8(truncatingIfNeeded: value >> 32))
      bytes.append(UInt8(truncatingIfNeeded: value >> 40))
      bytes.append(UInt8(truncatingIfNeeded: value >> 48))
      bytes.append(UInt8(truncatingIfNeeded: value >> 56))
    }

    mutating func writeI32(_ value: Int32) {
      writeU32(UInt32(bitPattern: value))
    }

    mutating func writeI64(_ value: Int64) {
      writeU64(UInt64(bitPattern: value))
    }

    mutating func writeF64(_ value: Double) {
      writeU64(value.bitPattern)
    }

    mutating func writeString(_ value: String) {
      let utf8 = value.utf8
      writeU32(UInt32(utf8.count))
      bytes.append(contentsOf: utf8)
    }

    mutating func writeBytes(_ value: Data) {
      writeU32(UInt32(value.count))
      bytes.append(contentsOf: value)
    }

    func finish() -> Data {
      Data(bytes)
    }
  }

  /// Safe zero-Unsafe* little-endian binary reader with strict bounds, UTF-8,
  /// duplicate-key, and nesting-depth enforcement.
  struct BinaryReader: Sendable {
    private let bytes: [UInt8]
    private(set) var offset: Int = 0
    private var depth: Int = 0

    init(_ data: Data) {
      self.bytes = Array(data)
    }

    init(_ bytes: [UInt8]) {
      self.bytes = bytes
    }

    var remaining: Int { bytes.count - offset }

    mutating func enterContainer() throws {
      guard depth < Transport.maxNestingDepth else {
        throw ProtocolV1BinaryError.nestingTooDeep
      }
      depth += 1
    }

    mutating func leaveContainer() {
      depth = max(0, depth - 1)
    }

    mutating func readU8() throws -> UInt8 {
      guard offset < bytes.count else { throw ProtocolV1BinaryError.truncated }
      let value = bytes[offset]
      offset += 1
      return value
    }

    mutating func readBool() throws -> Bool {
      let byte = try readU8()
      switch byte {
      case 0: return false
      case 1: return true
      default: throw ProtocolV1BinaryError.invalidBool(byte)
      }
    }

    mutating func readOptionPresent() throws -> Bool {
      let byte = try readU8()
      switch byte {
      case 0: return false
      case 1: return true
      default: throw ProtocolV1BinaryError.invalidOptionTag(byte)
      }
    }

    mutating func readU16() throws -> UInt16 {
      guard remaining >= 2 else { throw ProtocolV1BinaryError.truncated }
      let value = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
      offset += 2
      return value
    }

    mutating func readU32() throws -> UInt32 {
      guard remaining >= 4 else { throw ProtocolV1BinaryError.truncated }
      let value =
        UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
      offset += 4
      return value
    }

    mutating func readU64() throws -> UInt64 {
      guard remaining >= 8 else { throw ProtocolV1BinaryError.truncated }
      let lo =
        UInt64(bytes[offset])
        | (UInt64(bytes[offset + 1]) << 8)
        | (UInt64(bytes[offset + 2]) << 16)
        | (UInt64(bytes[offset + 3]) << 24)
      let hi =
        UInt64(bytes[offset + 4])
        | (UInt64(bytes[offset + 5]) << 8)
        | (UInt64(bytes[offset + 6]) << 16)
        | (UInt64(bytes[offset + 7]) << 24)
      offset += 8
      return lo | (hi << 32)
    }

    mutating func readI32() throws -> Int32 {
      Int32(bitPattern: try readU32())
    }

    mutating func readI64() throws -> Int64 {
      Int64(bitPattern: try readU64())
    }

    mutating func readF64() throws -> Double {
      Double(bitPattern: try readU64())
    }

    mutating func readCount(minElementBytes: Int = 1) throws -> Int {
      let raw = try readU32()
      guard let count = Int(exactly: raw) else {
        throw ProtocolV1BinaryError.lengthOverflow
      }
      if minElementBytes > 0 {
        guard count <= remaining / minElementBytes else {
          throw ProtocolV1BinaryError.truncated
        }
      }
      return count
    }

    mutating func readString() throws -> String {
      let length = try readCount(minElementBytes: 1)
      let end = offset + length
      let slice = bytes[offset..<end]
      offset = end
      guard let string = String(bytes: slice, encoding: .utf8) else {
        throw ProtocolV1BinaryError.invalidUTF8
      }
      return string
    }

    mutating func readBytes() throws -> Data {
      let length = try readCount(minElementBytes: 1)
      let end = offset + length
      let data = Data(bytes[offset..<end])
      offset = end
      return data
    }
  }

  /// Universal RPC reply trichotomy carrying zero-AST binary reply bytes.
  enum ReplyOutcome: Sendable, Equatable {
    case ok(Data)
    case unhandled
    case error(String)
  }

  /// Fixed 16-byte Protocol v1 wire header:
  /// `[u32 LE payload_len][u16 LE flags][u8 frame_kind][u8 method_tag][u64 LE call_id]`.
  struct FrameHeader: Sendable, Equatable {
    static let byteCount = Transport.headerBytes

    var payloadLength: UInt32
    var flags: UInt16
    var kind: FrameKind
    var methodTag: UInt8
    var callID: UInt64

    func encodeBytes() -> [UInt8] {
      var writer = BinaryWriter(capacity: Self.byteCount)
      writer.writeU32(payloadLength)
      writer.writeU16(flags)
      writer.writeU8(kind.rawValue)
      writer.writeU8(methodTag)
      writer.writeU64(callID)
      return writer.bytes
    }

    static func decodeBytes(
      _ bytes: [UInt8],
      offset: Int = 0,
      maxFrameBytes: Int = Transport.frameBytes
    ) throws -> FrameHeader {
      guard bytes.count - offset >= Self.byteCount else {
        throw ProtocolV1BinaryError.truncated
      }
      let payloadLength =
        UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
      let flags = UInt16(bytes[offset + 4]) | (UInt16(bytes[offset + 5]) << 8)
      let rawKind = bytes[offset + 6]
      let methodTag = bytes[offset + 7]
      let idLo =
        UInt64(bytes[offset + 8])
        | (UInt64(bytes[offset + 9]) << 8)
        | (UInt64(bytes[offset + 10]) << 16)
        | (UInt64(bytes[offset + 11]) << 24)
      let idHi =
        UInt64(bytes[offset + 12])
        | (UInt64(bytes[offset + 13]) << 8)
        | (UInt64(bytes[offset + 14]) << 16)
        | (UInt64(bytes[offset + 15]) << 24)
      let callID = idLo | (idHi << 32)

      guard payloadLength <= UInt32(maxFrameBytes) else {
        throw ProtocolV1BinaryError.invalidHeader("oversized frame")
      }
      guard flags == 0 else {
        throw ProtocolV1BinaryError.invalidHeader("unknown flags \\(flags)")
      }
      guard let kind = FrameKind(rawValue: rawKind) else {
        throw ProtocolV1BinaryError.invalidHeader("unknown frame kind \\(rawKind)")
      }

      switch kind {
      case .call, .replyOk, .replyError:
        guard callID >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("call_id must be >= 1")
        }
        guard MethodTag(rawValue: methodTag) != nil else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \\(methodTag)")
        }
      case .replyUnhandled:
        guard callID >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("call_id must be >= 1")
        }
        guard MethodTag(rawValue: methodTag) != nil else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \\(methodTag)")
        }
        guard payloadLength == 0 else {
          throw ProtocolV1BinaryError.invalidHeader("reply_unhandled must have empty payload")
        }
      case .cancel:
        guard callID >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("cancel call_id must be >= 1")
        }
        guard methodTag == 0 else {
          throw ProtocolV1BinaryError.invalidHeader("cancel method_tag must be 0")
        }
        guard payloadLength == 0 else {
          throw ProtocolV1BinaryError.invalidHeader("cancel must have empty payload")
        }
      case .stateSet, .statePatch, .sub, .event, .log:
        guard callID == 0 else {
          throw ProtocolV1BinaryError.invalidHeader("non-RPC frame call_id must be 0")
        }
        guard methodTag == 0 else {
          throw ProtocolV1BinaryError.invalidHeader("non-RPC frame method_tag must be 0")
        }
      }

      return FrameHeader(
        payloadLength: payloadLength,
        flags: flags,
        kind: kind,
        methodTag: methodTag,
        callID: callID)
    }
  }

  /// Top-level Protocol v1 wire frame covering RPC, typed state, events, and diagnostics.
  enum Frame: Sendable, Equatable {
    case call(id: UInt64, method: MethodTag, deadlineMs: UInt64?, trace: String?, params: Data)
    case replyOk(id: UInt64, method: MethodTag, payload: Data)
    case replyUnhandled(id: UInt64, method: MethodTag)
    case replyError(id: UInt64, method: MethodTag, message: String)
    case cancel(id: UInt64)
    case stateSet(StateSetPayload)
    case statePatch(StatePatchPayload)
    case sub(rules: [EventRule])
    case event(name: String, payload: ProtocolV1Value)
    case log(level: LogLevel, msg: String, fields: [String: String], trace: String?)

    func encodeParts() throws -> (header: FrameHeader, payload: Data) {
      let kind: FrameKind
      let methodTag: UInt8
      let callID: UInt64
      let payload: Data

      switch self {
      case .call(let id, let method, let deadlineMs, let trace, let params):
        guard id >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("call id must be >= 1")
        }
        kind = .call
        methodTag = method.rawValue
        callID = id
        payload = CallPayload(deadlineMs: deadlineMs, trace: trace, params: params).encodeBinary()
      case .replyOk(let id, let method, let body):
        guard id >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("reply id must be >= 1")
        }
        kind = .replyOk
        methodTag = method.rawValue
        callID = id
        payload = body
      case .replyUnhandled(let id, let method):
        guard id >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("reply id must be >= 1")
        }
        kind = .replyUnhandled
        methodTag = method.rawValue
        callID = id
        payload = Data()
      case .replyError(let id, let method, let message):
        guard id >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("reply id must be >= 1")
        }
        kind = .replyError
        methodTag = method.rawValue
        callID = id
        payload = ReplyErrorPayload(message: message).encodeBinary()
      case .cancel(let id):
        guard id >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("cancel id must be >= 1")
        }
        kind = .cancel
        methodTag = 0
        callID = id
        payload = Data()
      case .stateSet(let state):
        kind = .stateSet
        methodTag = 0
        callID = 0
        payload = state.encodeBinary()
      case .statePatch(let patch):
        kind = .statePatch
        methodTag = 0
        callID = 0
        payload = patch.encodeBinary()
      case .sub(let rules):
        kind = .sub
        methodTag = 0
        callID = 0
        payload = SubPayload(rules: rules).encodeBinary()
      case .event(let name, let body):
        kind = .event
        methodTag = 0
        callID = 0
        payload = EventPayload(name: name, payload: body).encodeBinary()
      case .log(let level, let msg, let fields, let trace):
        kind = .log
        methodTag = 0
        callID = 0
        payload = LogPayload(level: level, msg: msg, fields: fields, trace: trace).encodeBinary()
      }

      guard payload.count <= Transport.frameBytes else {
        throw ProtocolV1BinaryError.invalidHeader("oversized frame")
      }
      let header = FrameHeader(
        payloadLength: UInt32(payload.count),
        flags: 0,
        kind: kind,
        methodTag: methodTag,
        callID: callID)
      return (header, payload)
    }

    static func decode(header: FrameHeader, payload: Data) throws -> Frame {
      guard payload.count == Int(header.payloadLength) else {
        throw ProtocolV1BinaryError.truncated
      }
      switch header.kind {
      case .call:
        guard let method = MethodTag(rawValue: header.methodTag) else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \\(header.methodTag)")
        }
        let body = try CallPayload.decodeBinary(payload)
        return .call(
          id: header.callID,
          method: method,
          deadlineMs: body.deadlineMs,
          trace: body.trace,
          params: body.params)
      case .replyOk:
        guard let method = MethodTag(rawValue: header.methodTag) else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \\(header.methodTag)")
        }
        return .replyOk(id: header.callID, method: method, payload: payload)
      case .replyUnhandled:
        guard let method = MethodTag(rawValue: header.methodTag) else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \\(header.methodTag)")
        }
        return .replyUnhandled(id: header.callID, method: method)
      case .replyError:
        guard let method = MethodTag(rawValue: header.methodTag) else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \\(header.methodTag)")
        }
        let body = try ReplyErrorPayload.decodeBinary(payload)
        return .replyError(id: header.callID, method: method, message: body.message)
      case .cancel:
        return .cancel(id: header.callID)
      case .stateSet:
        return .stateSet(try StateSetPayload.decodeBinary(payload))
      case .statePatch:
        return .statePatch(try StatePatchPayload.decodeBinary(payload))
      case .sub:
        let body = try SubPayload.decodeBinary(payload)
        return .sub(rules: body.rules)
      case .event:
        let body = try EventPayload.decodeBinary(payload)
        return .event(name: body.name, payload: body.payload)
      case .log:
        let body = try LogPayload.decodeBinary(payload)
        return .log(level: body.level, msg: body.msg, fields: body.fields, trace: body.trace)
      }
    }
  }
"""


def generate_swift(ir: dict[str, Any]) -> str:
    lines: list[str] = [
        "// Generated from protocol/v1.json by generate-protocol.py — do not edit by hand.",
        f"// Spec SHA-256: {ir['spec_sha256']}",
        "",
        "import Foundation",
        "",
        SWIFT_BINARY_PREAMBLE.strip(),
        "",
        "/// Flash Plugin Protocol v1 constants, binary codecs, and generated wire types.",
        "enum ProtocolV1 {",
        f"  static let version: Int = {ir['protocol_version']}",
        f"  static let specSHA256: String = {swift_string(ir['spec_sha256'])}",
        "",
    ]

    transport_consts = {
        "env_sock_var": ir["transport"]["env_sock_var"],
        "header_bytes": ir["transport"]["header_bytes"],
        "min_payload_bytes": ir["transport"]["min_payload_bytes"],
        "frame_bytes": ir["transport"]["frame_bytes"],
        "max_nesting_depth": ir["transport"]["max_nesting_depth"],
    }
    emit_swift_constants_block(lines, "Transport", transport_consts, "  ")
    emit_swift_constants_block(lines, "DeadlinesMs", ir["deadlines_ms"], "  ")
    emit_swift_constants_block(lines, "Quotas", ir["quotas"], "  ")
    emit_swift_constants_block(lines, "TransportLimits", ir["transport_limits"], "  ")
    emit_swift_constants_block(lines, "Timers", ir["timers"], "  ")
    emit_swift_constants_block(lines, "AxSnapshot", ir["ax_snapshot"], "  ")
    emit_swift_constants_block(lines, "AppleEvents", ir["apple_events"], "  ")
    emit_swift_constants_block(lines, "Errors", ir["errors"], "  ")

    # FrameKind enum
    lines.append("  /// 1-byte wire frame kind stored in byte 6 of the 16-byte header.")
    lines.append("  enum FrameKind: UInt8, Sendable, Equatable, Hashable, CaseIterable {")
    for fk_name, fk_val in ir["transport"]["frame_kinds"].items():
        lines.append(f"    case {swift_ident(to_camel(fk_name))} = {fk_val}")
    lines.append("  }")
    lines.append("")

    # MethodTag enum
    lines.append("  /// 1-byte RPC method tag stored in byte 7 of the 16-byte header.")
    lines.append("  enum MethodTag: UInt8, Sendable, Equatable, Hashable, CaseIterable {")
    all_methods: list[tuple[str, str, int, str]] = []
    for direction in ("host_to_plugin", "plugin_to_host"):
        for method_name, meta in ir["methods"][direction].items():
            cname = swift_ident(to_camel(method_name))
            lines.append(f"    case {cname} = {meta['tag']}")
            all_methods.append((direction, method_name, meta["tag"], cname))
    lines.append("")
    lines.append("    var wireName: String {")
    lines.append("      switch self {")
    for _, method_name, _, cname in all_methods:
        lines.append(f"      case .{cname}: return {swift_string(method_name)}")
    lines.append("      }")
    lines.append("    }")
    lines.append("")
    lines.append("    init?(wireName: String) {")
    lines.append("      switch wireName {")
    for _, method_name, _, cname in all_methods:
        lines.append(f"      case {swift_string(method_name)}: self = .{cname}")
    lines.append("      default: return nil")
    lines.append("      }")
    lines.append("    }")
    lines.append("")
    lines.append("    var isHostToPlugin: Bool { rawValue >= 1 && rawValue <= 63 }")
    lines.append("    var isPluginToHost: Bool { rawValue >= 64 && rawValue <= 127 }")
    lines.append("  }")
    lines.append("")

    lines.append("  enum Methods {")
    for direction, sub_name in (
        ("host_to_plugin", "HostToPlugin"),
        ("plugin_to_host", "PluginToHost"),
    ):
        lines.append(f"    enum {sub_name} {{")
        for method_name in ir["methods"][direction]:
            cname = swift_ident(to_camel(method_name))
            lines.append(f"      static let {cname}: String = {swift_string(method_name)}")
        lines.append("    }")
    lines.append("  }")
    lines.append("")

    lines.append("  static let capabilities: [String] = [")
    for cap in ir["capabilities"]:
        lines.append(f"    {swift_string(cap)},")
    lines.append("  ]")
    lines.append("")

    lines.append("  enum HostEvents {")
    lines.append(
        f"    static let pollPrefix: String = {swift_string(ir['host_events']['poll_prefix'])}"
    )
    lines.append("    static let names: [String] = [")
    for ev in ir["host_events"]["names"]:
        lines.append(f"      {swift_string(ev)},")
    lines.append("    ]")
    lines.append("    static let replacement: [String] = [")
    for ev in ir["host_events"]["replacement"]:
        lines.append(f"      {swift_string(ev)},")
    lines.append("    ]")
    lines.append("    static let axNotifications: [String] = [")
    for notif in ir["host_events"]["ax_notifications"]:
        lines.append(f"      {swift_string(notif)},")
    lines.append("    ]")
    lines.append("  }")
    lines.append("")

    lines.append(SWIFT_CURSOR_BODY.strip("\n"))
    lines.append("")

    # Generated domain types with direct binary encoders/decoders
    for decl in ir["types"]:
        tname = decl["name"]
        tkind = decl["kind"]
        emit_swift_doc(lines, decl.get("doc", ""), "  ")

        if tkind == "string_enum":
            lines.append(
                f"  enum {tname}: String, Sendable, Equatable, Hashable, CaseIterable, ProtocolV1BinaryCodable {{"
            )
            for val in decl["values"]:
                case_name = swift_ident(val["camel"])
                lines.append(f"    case {case_name} = {swift_string(val['wire'])}")
            lines.append("")
            lines.append("    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {")
            lines.append("      switch self {")
            for val in decl["values"]:
                case_name = swift_ident(val["camel"])
                lines.append(f"      case .{case_name}: writer.writeU8({val['tag']})")
            lines.append("      }")
            lines.append("    }")
            lines.append("")
            lines.append("    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {")
            lines.append("      let tag = try reader.readU8()")
            lines.append("      switch tag {")
            for val in decl["values"]:
                case_name = swift_ident(val["camel"])
                lines.append(f"      case {val['tag']}: self = .{case_name}")
            lines.append("      default: throw ProtocolV1BinaryError.invalidEnumTag(tag)")
            lines.append("      }")
            lines.append("    }")
            lines.append("  }")
            lines.append("")

        elif tkind == "struct":
            lines.append(f"  struct {tname}: Sendable, Equatable, ProtocolV1BinaryCodable {{")
            fields = decl["fields"]
            for field in fields:
                emit_swift_doc(lines, field.get("doc", ""), "    ")
                ftype = swift_type(field["type"])
                if not field["required"] and not ftype.endswith("?"):
                    ftype += "?"
                fname = swift_ident(field["camel"])
                default = " = nil" if not field["required"] else ""
                lines.append(f"    var {fname}: {ftype}{default}")

            if fields:
                lines.append("")
                init_params = []
                for field in fields:
                    ftype = swift_type(field["type"])
                    if not field["required"] and not ftype.endswith("?"):
                        ftype += "?"
                    fname = swift_ident(field["camel"])
                    default = " = nil" if not field["required"] else ""
                    init_params.append(f"{fname}: {ftype}{default}")
                if len(", ".join(init_params)) <= 76:
                    lines.append(f"    init({', '.join(init_params)}) {{")
                else:
                    lines.append("    init(")
                    for idx, p in enumerate(init_params):
                        comma = "," if idx + 1 < len(init_params) else ""
                        lines.append(f"      {p}{comma}")
                    lines.append("    ) {")
                for field in fields:
                    fname = swift_ident(field["camel"])
                    lines.append(f"      self.{fname} = {fname}")
                lines.append("    }")
            else:
                lines.append("    init() {}")

            lines.append("")
            lines.append("    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {")
            for fidx, field in enumerate(fields):
                fname = swift_ident(field["camel"])
                tref = (
                    field["type"]
                    if field["required"] or field["type"]["kind"] == "optional"
                    else {"kind": "optional", "inner": field["type"]}
                )
                emit_swift_write_expr(lines, tref, f"self.{fname}", "      ", str(fidx))
            lines.append("    }")

            lines.append("")
            lines.append("    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {")
            for fidx, field in enumerate(fields):
                fname = swift_ident(field["camel"])
                local_name = f"decoded{fidx}"
                tref = (
                    field["type"]
                    if field["required"] or field["type"]["kind"] == "optional"
                    else {"kind": "optional", "inner": field["type"]}
                )
                emit_swift_read_binding(lines, tref, local_name, "      ", str(fidx))
                lines.append(f"      self.{fname} = {local_name}")
            lines.append("    }")
            lines.append("  }")
            lines.append("")

        elif tkind == "tagged_enum":
            variants = decl["variants"]
            lines.append(f"  enum {tname}: Sendable, Equatable, ProtocolV1BinaryCodable {{")
            for var in variants:
                vname = swift_ident(var["camel"])
                vfields = var["fields"]
                if not vfields:
                    lines.append(f"    case {vname}")
                else:
                    parts = []
                    for f in vfields:
                        ft = swift_type(f["type"])
                        if not f["required"] and not ft.endswith("?"):
                            ft += "?"
                        parts.append(f"{swift_ident(f['camel'])}: {ft}")
                    single_line = f"    case {vname}({', '.join(parts)})"
                    if len(single_line) <= 100:
                        lines.append(single_line)
                    else:
                        lines.append(f"    case {vname}(")
                        for idx, p in enumerate(parts):
                            comma = "," if idx + 1 < len(parts) else ""
                            lines.append(f"      {p}{comma}")
                        lines.append("    )")

            # writeBinary
            lines.append("")
            lines.append("    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {")
            lines.append("      switch self {")
            for var in variants:
                vname = swift_ident(var["camel"])
                vfields = var["fields"]
                if not vfields:
                    lines.append(f"      case .{vname}:")
                    lines.append(f"        writer.writeU8({var['tag']})")
                else:
                    binds = [f"let {swift_ident(f['camel'])}" for f in vfields]
                    case_line = f"      case .{vname}({', '.join(binds)}):"
                    if len(case_line) <= 100:
                        lines.append(case_line)
                    else:
                        lines.append(f"      case .{vname}(")
                        for idx, b in enumerate(binds):
                            comma = "," if idx + 1 < len(binds) else ""
                            lines.append(f"        {b}{comma}")
                        lines.append("      ):")
                    lines.append(f"        writer.writeU8({var['tag']})")
                    for fidx, f in enumerate(vfields):
                        fc = swift_ident(f["camel"])
                        tref = (
                            f["type"]
                            if f["required"] or f["type"]["kind"] == "optional"
                            else {"kind": "optional", "inner": f["type"]}
                        )
                        emit_swift_write_expr(lines, tref, fc, "        ", f"V{var['tag']}F{fidx}")
            lines.append("      }")
            lines.append("    }")

            # init(binaryReader:)
            lines.append("")
            lines.append("    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {")
            lines.append("      let tag = try reader.readU8()")
            lines.append("      switch tag {")
            for var in variants:
                vname = swift_ident(var["camel"])
                vfields = var["fields"]
                lines.append(f"      case {var['tag']}:")
                if not vfields:
                    lines.append(f"        self = .{vname}")
                else:
                    args = []
                    for fidx, f in enumerate(vfields):
                        fc = swift_ident(f["camel"])
                        local_name = f"valV{var['tag']}F{fidx}"
                        tref = (
                            f["type"]
                            if f["required"] or f["type"]["kind"] == "optional"
                            else {"kind": "optional", "inner": f["type"]}
                        )
                        emit_swift_read_binding(
                            lines, tref, local_name, "        ", f"V{var['tag']}F{fidx}"
                        )
                        args.append(f"{fc}: {local_name}")
                    assign = f"        self = .{vname}({', '.join(args)})"
                    if len(assign) <= 100:
                        lines.append(assign)
                    else:
                        lines.append(f"        self = .{vname}(")
                        for idx, a in enumerate(args):
                            comma = "," if idx + 1 < len(args) else ""
                            lines.append(f"          {a}{comma}")
                        lines.append("        )")
            lines.append("      default:")
            lines.append("        throw ProtocolV1BinaryError.invalidEnumTag(tag)")
            lines.append("      }")
            lines.append("    }")
            lines.append("  }")
            lines.append("")

    lines.append("}")
    lines.append("")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Rust code generation (100% safe, zero unsafe, zero serde on wire)
# ---------------------------------------------------------------------------


def rust_type(tref: dict[str, Any]) -> str:
    kind = tref["kind"]
    if kind == "primitive":
        return {
            "bool": "bool",
            "i32": "i32",
            "i64": "i64",
            "u16": "u16",
            "u32": "u32",
            "u64": "u64",
            "f64": "f64",
            "string": "String",
            "bytes": "Vec<u8>",
            "any": "BinaryValue",
        }[tref["name"]]
    if kind == "ref":
        return tref["name"]
    if kind == "array":
        return f"Vec<{rust_type(tref['element'])}>"
    if kind == "optional":
        return f"Option<{rust_type(tref['inner'])}>"
    if kind == "map":
        return f"BTreeMap<String, {rust_type(tref['value'])}>"
    raise ValueError(f"unsupported IR type kind {kind!r}")


def emit_rust_doc(lines: list[str], doc: str, indent: str) -> None:
    if not doc:
        return
    for raw in doc.splitlines():
        lines.append(f"{indent}/// {raw}")


def emit_rust_constants_mod(
    lines: list[str], mod_name: str, mapping: dict[str, Any], indent: str
) -> None:
    lines.append(f"{indent}pub mod {mod_name} {{")
    inner = indent + "    "
    for key, val in mapping.items():
        cname = to_screaming_snake(key)
        if isinstance(val, bool):
            lines.append(f"{inner}pub const {cname}: bool = {'true' if val else 'false'};")
        elif isinstance(val, int):
            lines.append(f"{inner}pub const {cname}: usize = {val};")
        elif isinstance(val, str):
            line = f"{inner}pub const {cname}: &str = {rust_string(val)};"
            if len(line) <= 100:
                lines.append(line)
            else:
                lines.append(f"{inner}pub const {cname}: &str =")
                lines.append(f"{inner}    {rust_string(val)};")
        elif isinstance(val, list) and all(isinstance(x, str) for x in val):
            inline = f"{inner}pub const {cname}: &[&str] = &[{', '.join(rust_string(x) for x in val)}];"
            wrapped = f"{inner}    &[{', '.join(rust_string(x) for x in val)}];"
            if len(inline) <= 100:
                lines.append(inline)
            elif len(wrapped) <= 100:
                lines.append(f"{inner}pub const {cname}: &[&str] =")
                lines.append(wrapped)
            else:
                lines.append(f"{inner}pub const {cname}: &[&str] = &[")
                for item in val:
                    lines.append(f"{inner}    {rust_string(item)},")
                lines.append(f"{inner}];")
    lines.append(f"{indent}}}")
    lines.append("")


def emit_rust_write_expr(
    lines: list[str], tref: dict[str, Any], expr: str, indent: str, depth: int = 0
) -> None:
    kind = tref["kind"]
    if kind == "primitive":
        name = tref["name"]
        if name in ("bool", "i32", "i64", "u16", "u32", "u64", "f64"):
            lines.append(f"{indent}w.write_{name}(*{expr});")
        elif name == "string":
            lines.append(f"{indent}w.write_str({expr});")
        elif name == "bytes":
            lines.append(f"{indent}w.write_bytes({expr});")
        else:
            lines.append(f"{indent}({expr}).encode_to(w);")
    elif kind == "ref":
        lines.append(f"{indent}({expr}).encode_to(w);")
    elif kind == "optional":
        v = f"opt_{depth}"
        lines.append(f"{indent}match {expr} {{")
        lines.append(f"{indent}    Some({v}) => {{")
        lines.append(f"{indent}        w.write_u8(1);")
        emit_rust_write_expr(lines, tref["inner"], v, indent + "        ", depth + 1)
        lines.append(f"{indent}    }}")
        lines.append(f"{indent}    None => w.write_u8(0),")
        lines.append(f"{indent}}}")
    elif kind == "array":
        v = f"elem_{depth}"
        lines.append(f"{indent}w.write_u32(({expr}).len() as u32);")
        lines.append(f"{indent}for {v} in {expr} {{")
        emit_rust_write_expr(lines, tref["element"], v, indent + "    ", depth + 1)
        lines.append(f"{indent}}}")
    elif kind == "map":
        k = f"mk_{depth}"
        v = f"mv_{depth}"
        lines.append(f"{indent}w.write_u32(({expr}).len() as u32);")
        lines.append(f"{indent}for ({k}, {v}) in {expr} {{")
        lines.append(f"{indent}    w.write_str({k});")
        emit_rust_write_expr(lines, tref["value"], v, indent + "    ", depth + 1)
        lines.append(f"{indent}}}")
    else:
        raise ValueError(f"unsupported IR type kind {kind!r}")


def emit_rust_read_expr(
    lines: list[str], tref: dict[str, Any], target: str, indent: str, depth: int = 0
) -> None:
    kind = tref["kind"]
    if kind == "primitive":
        name = tref["name"]
        if name in ("bool", "i32", "i64", "u16", "u32", "u64", "f64"):
            lines.append(f"{indent}let {target} = r.read_{name}()?;")
        elif name == "string":
            lines.append(f"{indent}let {target} = r.read_string()?;")
        elif name == "bytes":
            lines.append(f"{indent}let {target} = r.read_bytes()?;")
        else:
            lines.append(f"{indent}let {target} = BinaryValue::decode_from(r)?;")
    elif kind == "ref":
        lines.append(f"{indent}let {target} = {tref['name']}::decode_from(r)?;")
    elif kind == "optional":
        v = f"opt_{depth}"
        lines.append(f"{indent}let {target} = if r.read_option_present()? {{")
        emit_rust_read_expr(lines, tref["inner"], v, indent + "    ", depth + 1)
        lines.append(f"{indent}    Some({v})")
        lines.append(f"{indent}}} else {{")
        lines.append(f"{indent}    None")
        lines.append(f"{indent}}};")
    elif kind == "array":
        cnt = f"cnt_{depth}"
        buf = f"vec_{depth}"
        item = f"item_{depth}"
        lines.append(f"{indent}let {cnt} = r.read_count(1)?;")
        lines.append(f"{indent}let mut {buf} = Vec::with_capacity({cnt});")
        lines.append(f"{indent}for _ in 0..{cnt} {{")
        emit_rust_read_expr(lines, tref["element"], item, indent + "    ", depth + 1)
        lines.append(f"{indent}    {buf}.push({item});")
        lines.append(f"{indent}}}")
        lines.append(f"{indent}let {target} = {buf};")
    elif kind == "map":
        cnt = f"cnt_{depth}"
        buf = f"map_{depth}"
        mk = f"mk_{depth}"
        mv = f"mv_{depth}"
        lines.append(f"{indent}let {cnt} = r.read_count(4)?;")
        lines.append(f"{indent}let mut {buf} = BTreeMap::new();")
        lines.append(f"{indent}for _ in 0..{cnt} {{")
        lines.append(f"{indent}    let {mk} = r.read_string()?;")
        emit_rust_read_expr(lines, tref["value"], mv, indent + "    ", depth + 1)
        lines.append(f"{indent}    if {buf}.insert({mk}.clone(), {mv}).is_some() {{")
        lines.append(f"{indent}        return Err(BinaryError::DuplicateMapKey({mk}));")
        lines.append(f"{indent}    }}")
        lines.append(f"{indent}}}")
        lines.append(f"{indent}let {target} = {buf};")
    else:
        raise ValueError(f"unsupported IR type kind {kind!r}")


RUST_BINARY_PREAMBLE = """
/// Error returned when encoding or decoding a Protocol v1 binary frame or value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BinaryError {
    Truncated,
    InvalidBool(u8),
    InvalidOptionTag(u8),
    InvalidEnumTag(u8),
    InvalidValueTag(u8),
    InvalidUtf8,
    DuplicateMapKey(String),
    NestingTooDeep,
    LengthOverflow,
    TrailingBytes(usize),
    InvalidHeader(String),
    FrameOverflow,
}

impl std::fmt::Display for BinaryError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            BinaryError::Truncated => f.write_str("truncated binary payload"),
            BinaryError::InvalidBool(b) => write!(f, "invalid bool byte {b}"),
            BinaryError::InvalidOptionTag(b) => write!(f, "invalid option tag {b}"),
            BinaryError::InvalidEnumTag(b) => write!(f, "invalid enum tag {b}"),
            BinaryError::InvalidValueTag(b) => write!(f, "invalid dynamic value tag {b}"),
            BinaryError::InvalidUtf8 => f.write_str("invalid UTF-8 string"),
            BinaryError::DuplicateMapKey(k) => write!(f, "duplicate map key {k}"),
            BinaryError::NestingTooDeep => f.write_str("binary nesting depth exceeded"),
            BinaryError::LengthOverflow => f.write_str("binary length overflow"),
            BinaryError::TrailingBytes(n) => write!(f, "{n} trailing bytes"),
            BinaryError::InvalidHeader(msg) => write!(f, "invalid frame header: {msg}"),
            BinaryError::FrameOverflow => f.write_str(constants::errors::FRAME_OVERFLOW),
        }
    }
}

impl std::error::Error for BinaryError {}

/// Safe zero-unsafe little-endian binary writer.
pub struct BinaryWriter {
    buf: Vec<u8>,
}

impl BinaryWriter {
    pub fn with_capacity(cap: usize) -> Self {
        Self {
            buf: Vec::with_capacity(cap),
        }
    }

    #[inline]
    pub fn write_u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    #[inline]
    pub fn write_bool(&mut self, v: bool) {
        self.buf.push(u8::from(v));
    }

    #[inline]
    pub fn write_u16(&mut self, v: u16) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn write_u32(&mut self, v: u32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn write_u64(&mut self, v: u64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn write_i32(&mut self, v: i32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn write_i64(&mut self, v: i64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn write_f64(&mut self, v: f64) {
        self.buf.extend_from_slice(&v.to_bits().to_le_bytes());
    }

    #[inline]
    pub fn write_str(&mut self, s: &str) {
        let bytes = s.as_bytes();
        self.write_u32(bytes.len() as u32);
        self.buf.extend_from_slice(bytes);
    }

    #[inline]
    pub fn write_bytes(&mut self, bytes: &[u8]) {
        self.write_u32(bytes.len() as u32);
        self.buf.extend_from_slice(bytes);
    }

    pub fn into_vec(self) -> Vec<u8> {
        self.buf
    }
}

/// Safe zero-unsafe little-endian binary reader with strict bounds, UTF-8,
/// duplicate-key, and nesting-depth enforcement.
pub struct BinaryReader<'a> {
    data: &'a [u8],
    offset: usize,
    depth: usize,
}

impl<'a> BinaryReader<'a> {
    pub fn new(data: &'a [u8]) -> Self {
        Self {
            data,
            offset: 0,
            depth: 0,
        }
    }

    #[inline]
    pub fn remaining(&self) -> usize {
        self.data.len().saturating_sub(self.offset)
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], BinaryError> {
        let end = self
            .offset
            .checked_add(n)
            .ok_or(BinaryError::LengthOverflow)?;
        if end > self.data.len() {
            return Err(BinaryError::Truncated);
        }
        let slice = &self.data[self.offset..end];
        self.offset = end;
        Ok(slice)
    }

    pub fn enter_container(&mut self) -> Result<(), BinaryError> {
        if self.depth >= constants::transport::MAX_NESTING_DEPTH {
            return Err(BinaryError::NestingTooDeep);
        }
        self.depth += 1;
        Ok(())
    }

    pub fn leave_container(&mut self) {
        self.depth = self.depth.saturating_sub(1);
    }

    #[inline]
    pub fn read_u8(&mut self) -> Result<u8, BinaryError> {
        Ok(self.take(1)?[0])
    }

    #[inline]
    pub fn read_bool(&mut self) -> Result<bool, BinaryError> {
        match self.read_u8()? {
            0 => Ok(false),
            1 => Ok(true),
            b => Err(BinaryError::InvalidBool(b)),
        }
    }

    #[inline]
    pub fn read_option_present(&mut self) -> Result<bool, BinaryError> {
        match self.read_u8()? {
            0 => Ok(false),
            1 => Ok(true),
            b => Err(BinaryError::InvalidOptionTag(b)),
        }
    }

    #[inline]
    pub fn read_u16(&mut self) -> Result<u16, BinaryError> {
        let b = self.take(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    #[inline]
    pub fn read_u32(&mut self) -> Result<u32, BinaryError> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    #[inline]
    pub fn read_u64(&mut self) -> Result<u64, BinaryError> {
        let b = self.take(8)?;
        Ok(u64::from_le_bytes([
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        ]))
    }

    #[inline]
    pub fn read_i32(&mut self) -> Result<i32, BinaryError> {
        Ok(self.read_u32()? as i32)
    }

    #[inline]
    pub fn read_i64(&mut self) -> Result<i64, BinaryError> {
        Ok(self.read_u64()? as i64)
    }

    #[inline]
    pub fn read_f64(&mut self) -> Result<f64, BinaryError> {
        Ok(f64::from_bits(self.read_u64()?))
    }

    #[inline]
    pub fn read_count(&mut self, min_elem_bytes: usize) -> Result<usize, BinaryError> {
        let count = usize::try_from(self.read_u32()?).map_err(|_| BinaryError::LengthOverflow)?;
        if min_elem_bytes > 0 && count > self.remaining() / min_elem_bytes {
            return Err(BinaryError::Truncated);
        }
        Ok(count)
    }

    pub fn read_string(&mut self) -> Result<String, BinaryError> {
        let len = self.read_count(1)?;
        let bytes = self.take(len)?;
        let text = std::str::from_utf8(bytes).map_err(|_| BinaryError::InvalidUtf8)?;
        Ok(text.to_owned())
    }

    pub fn read_bytes(&mut self) -> Result<Vec<u8>, BinaryError> {
        let len = self.read_count(1)?;
        Ok(self.take(len)?.to_vec())
    }
}

/// Direct zero-AST binary encoder trait for Protocol v1 wire types.
pub trait BinaryEncode {
    fn encode_to(&self, w: &mut BinaryWriter);

    fn encode_binary(&self) -> Vec<u8> {
        let mut w = BinaryWriter::with_capacity(64);
        self.encode_to(&mut w);
        w.into_vec()
    }
}

/// Direct zero-AST binary decoder trait for Protocol v1 wire types.
pub trait BinaryDecode: Sized {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError>;

    fn decode_binary(bytes: &[u8]) -> Result<Self, BinaryError> {
        let mut r = BinaryReader::new(bytes);
        let value = Self::decode_from(&mut r)?;
        if r.remaining() != 0 {
            return Err(BinaryError::TrailingBytes(r.remaining()));
        }
        Ok(value)
    }
}

/// Dynamic value for untyped Protocol v1 slots (`any`: config maps, host event
/// payloads, and AX extra attributes).
#[derive(Debug, Clone, PartialEq)]
pub enum BinaryValue {
    Null,
    Bool(bool),
    Int(i64),
    Uint(u64),
    Float(f64),
    String(String),
    Bytes(Vec<u8>),
    Array(Vec<BinaryValue>),
    Map(BTreeMap<String, BinaryValue>),
}

impl BinaryValue {
    pub fn empty_map() -> Self {
        Self::Map(BTreeMap::new())
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Self::String(s) => Some(s.as_str()),
            _ => None,
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Self::Bool(b) => Some(*b),
            _ => None,
        }
    }

    pub fn as_i64(&self) -> Option<i64> {
        match self {
            Self::Int(v) => Some(*v),
            Self::Uint(v) => i64::try_from(*v).ok(),
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        match self {
            Self::Uint(v) => Some(*v),
            Self::Int(v) if *v >= 0 => Some(*v as u64),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Self::Float(v) => Some(*v),
            Self::Int(v) => Some(*v as f64),
            Self::Uint(v) => Some(*v as f64),
            _ => None,
        }
    }

    pub fn as_bytes(&self) -> Option<&[u8]> {
        match self {
            Self::Bytes(b) => Some(b.as_slice()),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&[BinaryValue]> {
        match self {
            Self::Array(items) => Some(items.as_slice()),
            _ => None,
        }
    }

    pub fn as_map(&self) -> Option<&BTreeMap<String, BinaryValue>> {
        match self {
            Self::Map(entries) => Some(entries),
            _ => None,
        }
    }

    pub fn get(&self, key: &str) -> Option<&BinaryValue> {
        self.as_map()?.get(key)
    }

    pub fn from_json_value(value: serde_json::Value) -> Self {
        match value {
            serde_json::Value::Null => Self::Null,
            serde_json::Value::Bool(b) => Self::Bool(b),
            serde_json::Value::Number(n) => {
                if let Some(u) = n.as_u64() {
                    if let Ok(i) = i64::try_from(u) {
                        Self::Int(i)
                    } else {
                        Self::Uint(u)
                    }
                } else if let Some(i) = n.as_i64() {
                    Self::Int(i)
                } else {
                    Self::Float(n.as_f64().unwrap_or(0.0))
                }
            }
            serde_json::Value::String(s) => Self::String(s),
            serde_json::Value::Array(items) => {
                Self::Array(items.into_iter().map(Self::from_json_value).collect())
            }
            serde_json::Value::Object(map) => Self::Map(
                map.into_iter()
                    .map(|(k, v)| (k, Self::from_json_value(v)))
                    .collect(),
            ),
        }
    }

    pub fn to_json_value(&self) -> serde_json::Value {
        match self {
            Self::Null => serde_json::Value::Null,
            Self::Bool(b) => serde_json::Value::Bool(*b),
            Self::Int(v) => serde_json::Value::Number((*v).into()),
            Self::Uint(v) => serde_json::Value::Number((*v).into()),
            Self::Float(v) => serde_json::Number::from_f64(*v)
                .map_or(serde_json::Value::Null, serde_json::Value::Number),
            Self::String(s) => serde_json::Value::String(s.clone()),
            Self::Bytes(b) => serde_json::Value::Array(
                b.iter()
                    .map(|byte| serde_json::Value::Number(u64::from(*byte).into()))
                    .collect(),
            ),
            Self::Array(items) => {
                serde_json::Value::Array(items.iter().map(Self::to_json_value).collect())
            }
            Self::Map(entries) => serde_json::Value::Object(
                entries
                    .iter()
                    .map(|(k, v)| (k.clone(), v.to_json_value()))
                    .collect(),
            ),
        }
    }
}

impl BinaryEncode for BinaryValue {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            BinaryValue::Null => w.write_u8(0),
            BinaryValue::Bool(v) => {
                w.write_u8(1);
                w.write_bool(*v);
            }
            BinaryValue::Int(v) => {
                w.write_u8(2);
                w.write_i64(*v);
            }
            BinaryValue::Uint(v) => {
                w.write_u8(3);
                w.write_u64(*v);
            }
            BinaryValue::Float(v) => {
                w.write_u8(4);
                w.write_f64(*v);
            }
            BinaryValue::String(v) => {
                w.write_u8(5);
                w.write_str(v);
            }
            BinaryValue::Bytes(v) => {
                w.write_u8(6);
                w.write_bytes(v);
            }
            BinaryValue::Array(items) => {
                w.write_u8(7);
                w.write_u32(items.len() as u32);
                for item in items {
                    item.encode_to(w);
                }
            }
            BinaryValue::Map(entries) => {
                w.write_u8(8);
                w.write_u32(entries.len() as u32);
                for (k, v) in entries {
                    w.write_str(k);
                    v.encode_to(w);
                }
            }
        }
    }
}

impl BinaryDecode for BinaryValue {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(BinaryValue::Null),
            1 => Ok(BinaryValue::Bool(r.read_bool()?)),
            2 => Ok(BinaryValue::Int(r.read_i64()?)),
            3 => Ok(BinaryValue::Uint(r.read_u64()?)),
            4 => Ok(BinaryValue::Float(r.read_f64()?)),
            5 => Ok(BinaryValue::String(r.read_string()?)),
            6 => Ok(BinaryValue::Bytes(r.read_bytes()?)),
            7 => {
                r.enter_container()?;
                let cnt = r.read_count(1)?;
                let mut out = Vec::with_capacity(cnt);
                for _ in 0..cnt {
                    match BinaryValue::decode_from(r) {
                        Ok(item) => out.push(item),
                        Err(err) => {
                            r.leave_container();
                            return Err(err);
                        }
                    }
                }
                r.leave_container();
                Ok(BinaryValue::Array(out))
            }
            8 => {
                r.enter_container()?;
                let cnt = r.read_count(5)?;
                let mut out = BTreeMap::new();
                for _ in 0..cnt {
                    let k = match r.read_string() {
                        Ok(k) => k,
                        Err(err) => {
                            r.leave_container();
                            return Err(err);
                        }
                    };
                    let v = match BinaryValue::decode_from(r) {
                        Ok(v) => v,
                        Err(err) => {
                            r.leave_container();
                            return Err(err);
                        }
                    };
                    if out.insert(k.clone(), v).is_some() {
                        r.leave_container();
                        return Err(BinaryError::DuplicateMapKey(k));
                    }
                }
                r.leave_container();
                Ok(BinaryValue::Map(out))
            }
            tag => Err(BinaryError::InvalidValueTag(tag)),
        }
    }
}

/// Universal RPC reply trichotomy carrying zero-AST binary reply bytes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReplyOutcome {
    Ok(Vec<u8>),
    Unhandled,
    Error(String),
}
"""


RUST_FRAME_BODY = """
/// Fixed 16-byte Protocol v1 wire header:
/// `[u32 LE payload_len][u16 LE flags][u8 frame_kind][u8 method_tag][u64 LE call_id]`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameHeader {
    pub payload_len: u32,
    pub flags: u16,
    pub kind: FrameKind,
    pub method_tag: u8,
    pub call_id: u64,
}

impl FrameHeader {
    pub const BYTE_COUNT: usize = constants::transport::HEADER_BYTES;

    pub fn encode_bytes(&self) -> [u8; Self::BYTE_COUNT] {
        let mut out = [0u8; Self::BYTE_COUNT];
        out[0..4].copy_from_slice(&self.payload_len.to_le_bytes());
        out[4..6].copy_from_slice(&self.flags.to_le_bytes());
        out[6] = self.kind as u8;
        out[7] = self.method_tag;
        out[8..16].copy_from_slice(&self.call_id.to_le_bytes());
        out
    }

    pub fn decode_bytes(raw: [u8; Self::BYTE_COUNT]) -> Result<Self, BinaryError> {
        let payload_len = u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]);
        let flags = u16::from_le_bytes([raw[4], raw[5]]);
        let kind = FrameKind::from_byte(raw[6])
            .ok_or_else(|| BinaryError::InvalidHeader(format!("unknown frame kind {}", raw[6])))?;
        let method_tag = raw[7];
        let call_id = u64::from_le_bytes([
            raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15],
        ]);

        if payload_len as usize > constants::transport::FRAME_BYTES {
            return Err(BinaryError::FrameOverflow);
        }
        if flags != 0 {
            return Err(BinaryError::InvalidHeader(format!("unknown flags {flags}")));
        }

        match kind {
            FrameKind::Call | FrameKind::ReplyOk | FrameKind::ReplyError => {
                if call_id == 0 {
                    return Err(BinaryError::InvalidHeader("call_id must be >= 1".into()));
                }
                if MethodTag::from_byte(method_tag).is_none() {
                    return Err(BinaryError::InvalidHeader(format!(
                        "unknown method tag {method_tag}"
                    )));
                }
            }
            FrameKind::ReplyUnhandled => {
                if call_id == 0 {
                    return Err(BinaryError::InvalidHeader("call_id must be >= 1".into()));
                }
                if MethodTag::from_byte(method_tag).is_none() {
                    return Err(BinaryError::InvalidHeader(format!(
                        "unknown method tag {method_tag}"
                    )));
                }
                if payload_len != 0 {
                    return Err(BinaryError::InvalidHeader(
                        "reply_unhandled must have empty payload".into(),
                    ));
                }
            }
            FrameKind::Cancel => {
                if call_id == 0 {
                    return Err(BinaryError::InvalidHeader(
                        "cancel call_id must be >= 1".into(),
                    ));
                }
                if method_tag != 0 {
                    return Err(BinaryError::InvalidHeader(
                        "cancel method_tag must be 0".into(),
                    ));
                }
                if payload_len != 0 {
                    return Err(BinaryError::InvalidHeader(
                        "cancel must have empty payload".into(),
                    ));
                }
            }
            FrameKind::StateSet
            | FrameKind::StatePatch
            | FrameKind::Sub
            | FrameKind::Event
            | FrameKind::Log => {
                if call_id != 0 {
                    return Err(BinaryError::InvalidHeader(
                        "non-RPC frame call_id must be 0".into(),
                    ));
                }
                if method_tag != 0 {
                    return Err(BinaryError::InvalidHeader(
                        "non-RPC frame method_tag must be 0".into(),
                    ));
                }
            }
        }

        Ok(Self {
            payload_len,
            flags,
            kind,
            method_tag,
            call_id,
        })
    }
}

/// Top-level Protocol v1 wire frame covering RPC, typed state, events, and diagnostics.
#[derive(Debug, Clone, PartialEq)]
pub enum Frame {
    Call {
        id: u64,
        method: MethodTag,
        deadline_ms: Option<u64>,
        trace: Option<String>,
        params: Vec<u8>,
    },
    ReplyOk {
        id: u64,
        method: MethodTag,
        payload: Vec<u8>,
    },
    ReplyUnhandled {
        id: u64,
        method: MethodTag,
    },
    ReplyError {
        id: u64,
        method: MethodTag,
        message: String,
    },
    Cancel {
        id: u64,
    },
    StateSet(StateSetPayload),
    StatePatch(StatePatchPayload),
    Sub {
        rules: Vec<EventRule>,
    },
    Event {
        name: String,
        payload: BinaryValue,
    },
    Log {
        level: LogLevel,
        msg: String,
        fields: BTreeMap<String, String>,
        trace: Option<String>,
    },
}

impl Frame {
    pub fn encode_parts(&self) -> Result<([u8; FrameHeader::BYTE_COUNT], Vec<u8>), BinaryError> {
        let (kind, method_tag, call_id, payload) = match self {
            Frame::Call {
                id,
                method,
                deadline_ms,
                trace,
                params,
            } => {
                if *id == 0 {
                    return Err(BinaryError::InvalidHeader("call id must be >= 1".into()));
                }
                let mut w = BinaryWriter::with_capacity(16 + params.len());
                match deadline_ms {
                    Some(ms) => {
                        w.write_u8(1);
                        w.write_u64(*ms);
                    }
                    None => w.write_u8(0),
                }
                match trace {
                    Some(t) => {
                        w.write_u8(1);
                        w.write_str(t);
                    }
                    None => w.write_u8(0),
                }
                w.write_bytes(params);
                (FrameKind::Call, *method as u8, *id, w.into_vec())
            }
            Frame::ReplyOk {
                id,
                method,
                payload,
            } => {
                if *id == 0 {
                    return Err(BinaryError::InvalidHeader("reply id must be >= 1".into()));
                }
                (FrameKind::ReplyOk, *method as u8, *id, payload.clone())
            }
            Frame::ReplyUnhandled { id, method } => {
                if *id == 0 {
                    return Err(BinaryError::InvalidHeader("reply id must be >= 1".into()));
                }
                (FrameKind::ReplyUnhandled, *method as u8, *id, Vec::new())
            }
            Frame::ReplyError {
                id,
                method,
                message,
            } => {
                if *id == 0 {
                    return Err(BinaryError::InvalidHeader("reply id must be >= 1".into()));
                }
                let mut w = BinaryWriter::with_capacity(4 + message.len());
                w.write_str(message);
                (FrameKind::ReplyError, *method as u8, *id, w.into_vec())
            }
            Frame::Cancel { id } => {
                if *id == 0 {
                    return Err(BinaryError::InvalidHeader("cancel id must be >= 1".into()));
                }
                (FrameKind::Cancel, 0, *id, Vec::new())
            }
            Frame::StateSet(state) => (FrameKind::StateSet, 0, 0, state.encode_binary()),
            Frame::StatePatch(patch) => (FrameKind::StatePatch, 0, 0, patch.encode_binary()),
            Frame::Sub { rules } => {
                let mut w = BinaryWriter::with_capacity(64);
                w.write_u32(rules.len() as u32);
                for rule in rules {
                    rule.encode_to(&mut w);
                }
                (FrameKind::Sub, 0, 0, w.into_vec())
            }
            Frame::Event { name, payload } => {
                let mut w = BinaryWriter::with_capacity(32 + name.len());
                w.write_str(name);
                payload.encode_to(&mut w);
                (FrameKind::Event, 0, 0, w.into_vec())
            }
            Frame::Log {
                level,
                msg,
                fields,
                trace,
            } => {
                let mut w = BinaryWriter::with_capacity(32 + msg.len());
                level.encode_to(&mut w);
                w.write_str(msg);
                w.write_u32(fields.len() as u32);
                for (k, v) in fields {
                    w.write_str(k);
                    w.write_str(v);
                }
                match trace {
                    Some(t) => {
                        w.write_u8(1);
                        w.write_str(t);
                    }
                    None => w.write_u8(0),
                }
                (FrameKind::Log, 0, 0, w.into_vec())
            }
        };

        if payload.len() > constants::transport::FRAME_BYTES {
            return Err(BinaryError::FrameOverflow);
        }
        let header = FrameHeader {
            payload_len: payload.len() as u32,
            flags: 0,
            kind,
            method_tag,
            call_id,
        };
        Ok((header.encode_bytes(), payload))
    }

    pub fn decode_parts(header: FrameHeader, payload: &[u8]) -> Result<Self, BinaryError> {
        if payload.len() != header.payload_len as usize {
            return Err(BinaryError::Truncated);
        }
        match header.kind {
            FrameKind::Call => {
                let method = MethodTag::from_byte(header.method_tag).ok_or_else(|| {
                    BinaryError::InvalidHeader(format!("unknown method tag {}", header.method_tag))
                })?;
                let body = CallPayload::decode_binary(payload)?;
                Ok(Frame::Call {
                    id: header.call_id,
                    method,
                    deadline_ms: body.deadline_ms,
                    trace: body.trace,
                    params: body.params,
                })
            }
            FrameKind::ReplyOk => {
                let method = MethodTag::from_byte(header.method_tag).ok_or_else(|| {
                    BinaryError::InvalidHeader(format!("unknown method tag {}", header.method_tag))
                })?;
                Ok(Frame::ReplyOk {
                    id: header.call_id,
                    method,
                    payload: payload.to_vec(),
                })
            }
            FrameKind::ReplyUnhandled => {
                let method = MethodTag::from_byte(header.method_tag).ok_or_else(|| {
                    BinaryError::InvalidHeader(format!("unknown method tag {}", header.method_tag))
                })?;
                Ok(Frame::ReplyUnhandled {
                    id: header.call_id,
                    method,
                })
            }
            FrameKind::ReplyError => {
                let method = MethodTag::from_byte(header.method_tag).ok_or_else(|| {
                    BinaryError::InvalidHeader(format!("unknown method tag {}", header.method_tag))
                })?;
                let body = ReplyErrorPayload::decode_binary(payload)?;
                Ok(Frame::ReplyError {
                    id: header.call_id,
                    method,
                    message: body.message,
                })
            }
            FrameKind::Cancel => Ok(Frame::Cancel { id: header.call_id }),
            FrameKind::StateSet => Ok(Frame::StateSet(StateSetPayload::decode_binary(payload)?)),
            FrameKind::StatePatch => {
                Ok(Frame::StatePatch(StatePatchPayload::decode_binary(payload)?))
            }
            FrameKind::Sub => {
                let body = SubPayload::decode_binary(payload)?;
                Ok(Frame::Sub { rules: body.rules })
            }
            FrameKind::Event => {
                let body = EventPayload::decode_binary(payload)?;
                Ok(Frame::Event {
                    name: body.name,
                    payload: body.payload,
                })
            }
            FrameKind::Log => {
                let body = LogPayload::decode_binary(payload)?;
                Ok(Frame::Log {
                    level: body.level,
                    msg: body.msg,
                    fields: body.fields,
                    trace: body.trace,
                })
            }
        }
    }
}
"""


def generate_rust(ir: dict[str, Any]) -> str:
    lines: list[str] = [
        "// Generated from protocol/v1.json by generate-protocol.py — do not edit by hand.",
        f"// Spec SHA-256: {ir['spec_sha256']}",
        "",
        "#![allow(dead_code)]",
        "",
        "use std::collections::BTreeMap;",
        "",
        RUST_BINARY_PREAMBLE.strip(),
        "",
        "pub mod constants {",
        f"    pub const PROTOCOL_VERSION: u32 = {ir['protocol_version']};",
        "    pub const SPEC_SHA256: &str =",
        f"        {rust_string(ir['spec_sha256'])};",
        "",
    ]

    transport_consts = {
        "env_sock_var": ir["transport"]["env_sock_var"],
        "header_bytes": ir["transport"]["header_bytes"],
        "min_payload_bytes": ir["transport"]["min_payload_bytes"],
        "frame_bytes": ir["transport"]["frame_bytes"],
        "max_nesting_depth": ir["transport"]["max_nesting_depth"],
    }
    emit_rust_constants_mod(lines, "transport", transport_consts, "    ")
    emit_rust_constants_mod(lines, "deadlines_ms", ir["deadlines_ms"], "    ")
    emit_rust_constants_mod(lines, "quotas", ir["quotas"], "    ")
    emit_rust_constants_mod(lines, "transport_limits", ir["transport_limits"], "    ")
    emit_rust_constants_mod(lines, "timers", ir["timers"], "    ")
    emit_rust_constants_mod(lines, "ax_snapshot", ir["ax_snapshot"], "    ")
    emit_rust_constants_mod(lines, "apple_events", ir["apple_events"], "    ")
    emit_rust_constants_mod(lines, "errors", ir["errors"], "    ")

    lines.append("    pub mod methods {")
    for direction in ("host_to_plugin", "plugin_to_host"):
        lines.append(f"        pub mod {direction} {{")
        for method_name in ir["methods"][direction]:
            lines.append(
                f"            pub const {to_screaming_snake(method_name)}: &str = {rust_string(method_name)};"
            )
        lines.append("        }")
    lines.append("    }")
    lines.append("")

    lines.append("    pub const CAPABILITIES: &[&str] = &[")
    for cap in ir["capabilities"]:
        lines.append(f"        {rust_string(cap)},")
    lines.append("    ];")
    lines.append("")

    lines.append("    pub mod host_events {")
    lines.append(
        f"        pub const POLL_PREFIX: &str = {rust_string(ir['host_events']['poll_prefix'])};"
    )
    lines.append("        pub const NAMES: &[&str] = &[")
    for ev in ir["host_events"]["names"]:
        lines.append(f"            {rust_string(ev)},")
    lines.append("        ];")
    lines.append("        pub const REPLACEMENT: &[&str] = &[")
    for ev in ir["host_events"]["replacement"]:
        lines.append(f"            {rust_string(ev)},")
    lines.append("        ];")
    lines.append("        pub const AX_NOTIFICATIONS: &[&str] = &[")
    for notif in ir["host_events"]["ax_notifications"]:
        lines.append(f"            {rust_string(notif)},")
    lines.append("        ];")
    lines.append("    }")
    lines.append("}")
    lines.append("")

    # FrameKind
    lines.append("#[repr(u8)]")
    lines.append("#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]")
    lines.append("pub enum FrameKind {")
    for fk_name, fk_val in ir["transport"]["frame_kinds"].items():
        lines.append(f"    {to_rust_pascal(fk_name)} = {fk_val},")
    lines.append("}")
    lines.append("")
    lines.append("impl FrameKind {")
    lines.append("    pub const fn from_byte(b: u8) -> Option<Self> {")
    lines.append("        match b {")
    for fk_name, fk_val in ir["transport"]["frame_kinds"].items():
        lines.append(f"            {fk_val} => Some(Self::{to_rust_pascal(fk_name)}),")
    lines.append("            _ => None,")
    lines.append("        }")
    lines.append("    }")
    lines.append("}")
    lines.append("")

    # MethodTag
    all_methods: list[tuple[str, str, int, str]] = []
    lines.append("#[repr(u8)]")
    lines.append("#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]")
    lines.append("pub enum MethodTag {")
    for direction in ("host_to_plugin", "plugin_to_host"):
        for method_name, meta in ir["methods"][direction].items():
            rname = to_rust_pascal(method_name)
            lines.append(f"    {rname} = {meta['tag']},")
            all_methods.append((direction, method_name, meta["tag"], rname))
    lines.append("}")
    lines.append("")
    lines.append("impl MethodTag {")
    lines.append("    pub const fn from_byte(b: u8) -> Option<Self> {")
    lines.append("        match b {")
    for _, _, tag, rname in all_methods:
        lines.append(f"            {tag} => Some(Self::{rname}),")
    lines.append("            _ => None,")
    lines.append("        }")
    lines.append("    }")
    lines.append("")
    lines.append("    pub const fn wire_name(self) -> &'static str {")
    lines.append("        match self {")
    for _, method_name, _, rname in all_methods:
        lines.append(f"            Self::{rname} => {rust_string(method_name)},")
    lines.append("        }")
    lines.append("    }")
    lines.append("")
    lines.append("    pub fn from_wire_name(name: &str) -> Option<Self> {")
    lines.append("        match name {")
    for _, method_name, _, rname in all_methods:
        lines.append(f"            {rust_string(method_name)} => Some(Self::{rname}),")
    lines.append("            _ => None,")
    lines.append("        }")
    lines.append("    }")
    lines.append("")
    lines.append("    pub const fn is_host_to_plugin(self) -> bool {")
    lines.append("        let b = self as u8;")
    lines.append("        b >= 1 && b <= 63")
    lines.append("    }")
    lines.append("")
    lines.append("    pub const fn is_plugin_to_host(self) -> bool {")
    lines.append("        let b = self as u8;")
    lines.append("        b >= 64 && b <= 127")
    lines.append("    }")
    lines.append("}")
    lines.append("")

    lines.append(RUST_FRAME_BODY.strip())
    lines.append("")

    # Domain types + BinaryEncode/BinaryDecode impls
    for decl in ir["types"]:
        tname = decl["name"]
        tkind = decl["kind"]
        emit_rust_doc(lines, decl.get("doc", ""), "")

        if tkind == "string_enum":
            lines.append("#[repr(u8)]")
            lines.append("#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]")
            lines.append(f"pub enum {tname} {{")
            for val in decl["values"]:
                lines.append(f"    {val['pascal']} = {val['tag']},")
            lines.append("}")
            lines.append("")
            lines.append(f"impl BinaryEncode for {tname} {{")
            lines.append("    fn encode_to(&self, w: &mut BinaryWriter) {")
            lines.append("        w.write_u8(*self as u8);")
            lines.append("    }")
            lines.append("}")
            lines.append("")
            lines.append(f"impl BinaryDecode for {tname} {{")
            lines.append("    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {")
            lines.append("        match r.read_u8()? {")
            for val in decl["values"]:
                lines.append(f"            {val['tag']} => Ok(Self::{val['pascal']}),")
            lines.append("            tag => Err(BinaryError::InvalidEnumTag(tag)),")
            lines.append("        }")
            lines.append("    }")
            lines.append("}")
            lines.append("")

        elif tkind == "struct":
            lines.append("#[derive(Debug, Clone, PartialEq)]")
            fields = decl["fields"]
            if not fields:
                lines.append(f"pub struct {tname} {{}}")
            else:
                lines.append(f"pub struct {tname} {{")
                for f in fields:
                    emit_rust_doc(lines, f.get("doc", ""), "    ")
                    rname = rust_ident(f["snake"])
                    rtype = rust_type(f["type"])
                    if not f["required"] and not rtype.startswith("Option<"):
                        rtype = f"Option<{rtype}>"
                    lines.append(f"    pub {rname}: {rtype},")
                lines.append("}")
            lines.append("")
            lines.append(f"impl BinaryEncode for {tname} {{")
            if not fields:
                lines.append("    fn encode_to(&self, _w: &mut BinaryWriter) {}")
            else:
                lines.append("    fn encode_to(&self, w: &mut BinaryWriter) {")
                for f in fields:
                    rname = rust_ident(f["snake"])
                    tref = (
                        f["type"]
                        if f["required"] or f["type"]["kind"] == "optional"
                        else {"kind": "optional", "inner": f["type"]}
                    )
                    emit_rust_write_expr(lines, tref, f"&self.{rname}", "        ")
                lines.append("    }")
            lines.append("}")
            lines.append("")
            lines.append(f"impl BinaryDecode for {tname} {{")
            if not fields:
                lines.append("    fn decode_from(_r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {")
                lines.append(f"        Ok({tname} {{}})")
                lines.append("    }")
            else:
                lines.append("    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {")
                for f in fields:
                    rname = rust_ident(f["snake"])
                    tref = (
                        f["type"]
                        if f["required"] or f["type"]["kind"] == "optional"
                        else {"kind": "optional", "inner": f["type"]}
                    )
                    emit_rust_read_expr(lines, tref, rname, "        ")
                lines.append(f"        Ok({tname} {{")
                for f in fields:
                    rname = rust_ident(f["snake"])
                    lines.append(f"            {rname},")
                lines.append("        })")
                lines.append("    }")
            lines.append("}")
            lines.append("")

        elif tkind == "tagged_enum":
            lines.append("#[derive(Debug, Clone, PartialEq)]")
            lines.append(f"pub enum {tname} {{")
            for var in decl["variants"]:
                vfields = var["fields"]
                if not vfields:
                    lines.append(f"    {var['pascal']},")
                else:
                    lines.append(f"    {var['pascal']} {{")
                    for f in vfields:
                        rname = rust_ident(f["snake"])
                        rtype = rust_type(f["type"])
                        if not f["required"] and not rtype.startswith("Option<"):
                            rtype = f"Option<{rtype}>"
                        lines.append(f"        {rname}: {rtype},")
                    lines.append("    },")
            lines.append("}")
            lines.append("")
            lines.append(f"impl BinaryEncode for {tname} {{")
            lines.append("    fn encode_to(&self, w: &mut BinaryWriter) {")
            lines.append("        match self {")
            for var in decl["variants"]:
                vfields = var["fields"]
                if not vfields:
                    lines.append(f"            Self::{var['pascal']} => w.write_u8({var['tag']}),")
                else:
                    binds = ", ".join(rust_ident(f["snake"]) for f in vfields)
                    lines.append(f"            Self::{var['pascal']} {{ {binds} }} => {{")
                    lines.append(f"                w.write_u8({var['tag']});")
                    for f in vfields:
                        rname = rust_ident(f["snake"])
                        tref = (
                            f["type"]
                            if f["required"] or f["type"]["kind"] == "optional"
                            else {"kind": "optional", "inner": f["type"]}
                        )
                        emit_rust_write_expr(lines, tref, rname, "                ")
                    lines.append("            }")
            lines.append("        }")
            lines.append("    }")
            lines.append("}")
            lines.append("")
            lines.append(f"impl BinaryDecode for {tname} {{")
            lines.append("    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {")
            lines.append("        match r.read_u8()? {")
            for var in decl["variants"]:
                vfields = var["fields"]
                if not vfields:
                    lines.append(f"            {var['tag']} => Ok(Self::{var['pascal']}),")
                else:
                    lines.append(f"            {var['tag']} => {{")
                    for f in vfields:
                        rname = rust_ident(f["snake"])
                        tref = (
                            f["type"]
                            if f["required"] or f["type"]["kind"] == "optional"
                            else {"kind": "optional", "inner": f["type"]}
                        )
                        emit_rust_read_expr(lines, tref, rname, "                ")
                    binds = ", ".join(rust_ident(f["snake"]) for f in vfields)
                    lines.append(f"                Ok(Self::{var['pascal']} {{ {binds} }})")
                    lines.append("            }")
            lines.append("            tag => Err(BinaryError::InvalidEnumTag(tag)),")
            lines.append("        }")
            lines.append("    }")
            lines.append("}")
            lines.append("")

    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Conformance & self-check verification
# ---------------------------------------------------------------------------


def validate_conformance(spec: dict[str, Any], conformance_path: pathlib.Path) -> None:
    if not conformance_path.is_file():
        return
    conf = json.loads(conformance_path.read_text(encoding="utf-8"))
    if conf.get("protocol_version") != spec["protocol_version"]:
        raise ValueError("conformance.json protocol_version mismatch")

    max_frame = spec["transport"]["frame_bytes"]
    header_bytes = spec["transport"]["header_bytes"]
    valid_frame_kinds = set(spec["transport"]["frame_kinds"].values())
    for item in conf.get("framing", {}).get("valid", []):
        raw = bytes.fromhex(item["wire_hex"])
        if len(raw) < header_bytes:
            raise ValueError(f"framing.valid.{item['name']}: header shorter than {header_bytes} bytes")
        length = int.from_bytes(raw[0:4], "little")
        flags = int.from_bytes(raw[4:6], "little")
        kind = raw[6]
        payload = raw[header_bytes:]
        if length != len(payload):
            raise ValueError(
                f"framing.valid.{item['name']}: length header {length} != payload {len(payload)}"
            )
        if flags != 0:
            raise ValueError(f"framing.valid.{item['name']}: non-zero flags {flags}")
        if kind not in valid_frame_kinds:
            raise ValueError(f"framing.valid.{item['name']}: unknown frame kind {kind}")
        if length > max_frame:
            raise ValueError(f"framing.valid.{item['name']}: payload length out of bounds")


def format_generated(path: pathlib.Path, content: str) -> str:
    if path.suffix == ".swift" and shutil.which("swift"):
        proc = subprocess.run(
            ["swift", "format", "format"],
            input=content,
            text=True,
            capture_output=True,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout:
            return proc.stdout
    if path.suffix == ".rs" and shutil.which("rustfmt"):
        proc = subprocess.run(
            ["rustfmt", "--edition", "2024", "--emit", "stdout"],
            input=content,
            text=True,
            capture_output=True,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout:
            return proc.stdout
    return content


def write_or_check(path: pathlib.Path, content: str, check_only: bool) -> bool:
    formatted = format_generated(path, content)
    if check_only:
        if not path.is_file():
            sys.stderr.write(f"DRIFT: {path} does not exist\n")
            return False
        existing = path.read_text(encoding="utf-8")
        if existing != formatted:
            diff = difflib.unified_diff(
                existing.splitlines(keepends=True),
                formatted.splitlines(keepends=True),
                fromfile=str(path),
                tofile=f"{path} (generated)",
            )
            sys.stderr.writelines(list(diff)[:80])
            return False
        return True
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(formatted, encoding="utf-8")
    return True


def run_self_check(spec: dict[str, Any], ir: dict[str, Any], repo_root: pathlib.Path) -> None:
    validate_conformance(spec, repo_root / "protocol" / "conformance.json")
    swift_src = generate_swift(ir)
    rust_src = generate_rust(ir)
    assert swift_src == generate_swift(ir), "non-deterministic Swift output"
    assert rust_src == generate_rust(ir), "non-deterministic Rust output"

    with tempfile.TemporaryDirectory(prefix="flash-proto-v1-") as tmp:
        tmp_path = pathlib.Path(tmp)
        swift_file = tmp_path / "ProtocolV1.swift"
        rust_file = tmp_path / "generated.rs"
        swift_file.write_text(format_generated(swift_file, swift_src), encoding="utf-8")
        rust_file.write_text(format_generated(rust_file, rust_src), encoding="utf-8")

        if shutil.which("swiftc"):
            subprocess.run(
                [
                    "swiftc",
                    "-typecheck",
                    "-warnings-as-errors",
                    "-strict-concurrency=complete",
                    str(swift_file),
                ],
                check=True,
            )

        if shutil.which("rustfmt"):
            subprocess.run(
                ["rustfmt", "--edition", "2024", "--emit", "stdout", str(rust_file)],
                check=True,
                stdout=subprocess.DEVNULL,
            )


def main(argv: list[str] | None = None) -> int:
    repo_root = pathlib.Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Generate Flash Protocol v1 IR, Swift, and Rust.")
    parser.add_argument(
        "--spec",
        type=pathlib.Path,
        default=repo_root / "protocol" / "v1.json",
        help="Path to protocol/v1.json",
    )
    parser.add_argument("--ir", type=pathlib.Path, help="Output path for normalized IR JSON")
    parser.add_argument("--swift", type=pathlib.Path, help="Output path for Swift bindings")
    parser.add_argument("--rust", type=pathlib.Path, help="Output path for Rust bindings")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify outputs match generated code without modifying files",
    )
    parser.add_argument(
        "--check-self",
        action="store_true",
        help="Validate spec, conformance vectors, Swift typecheck, and Rust syntax",
    )
    args = parser.parse_args(argv)

    spec_bytes = args.spec.read_bytes()
    spec = json.loads(spec_bytes.decode("utf-8"))
    ir = build_ir(spec, spec_bytes)

    if args.check_self:
        run_self_check(spec, ir, repo_root)

    ok = True
    if args.ir:
        ir_text = json.dumps(ir, indent=2, sort_keys=False) + "\n"
        ok = write_or_check(args.ir, ir_text, args.check) and ok
    if args.swift:
        swift_text = generate_swift(ir)
        ok = write_or_check(args.swift, swift_text, args.check) and ok
    if args.rust:
        rust_text = generate_rust(ir)
        ok = write_or_check(args.rust, rust_text, args.check) and ok

    if not args.check_self and not (args.ir or args.swift or args.rust):
        parser.error("specify at least one of --ir, --swift, --rust, or --check-self")

    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
