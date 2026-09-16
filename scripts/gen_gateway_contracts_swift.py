"""Swift renderer for ``scripts/gen_gateway_contracts.py`` (the native macOS client's contract).

Same JSON-Schema subset as the TypeScript renderer, mapped onto ``Codable`` value types:

- ``$defs`` object → ``public struct`` (synthesised ``Codable``; ``extra="allow"`` models keep the
  undeclared keys in ``additionalProperties``), ``$defs`` enum → an extensible
  ``RawRepresentable`` struct (an enum value the client has not heard of decodes instead of
  failing the whole frame — clients in the field lag the backend).
- ``X | None`` → ``X?``; a non-required field → ``X?`` (absent and ``null`` both decode ``nil``,
  ``nil`` encodes as absent, which is what ``extra="forbid"`` params accept).
- ``anyOf`` of several non-null variants → a generated ``enum <Owner><Prop>`` with one case per
  variant (``integer | number`` collapses to ``Double``); ``oneOf`` + ``discriminator`` → an enum
  keyed by the discriminator value.
- ``JsonValue`` / open dicts → ``JSONValue`` (hand-written in the HermesContract package).

Anything outside the subset raises, exactly like the TS renderer: fix the model, never the output.
"""

from __future__ import annotations

import json
import re
from collections import OrderedDict

SWIFT_MODULE = "HermesContract"

_SWIFT_KEYWORDS = {
    "Any", "Protocol", "Self", "Type", "any", "as", "associatedtype", "async", "await", "break", "case",
    "catch", "class", "continue", "default", "defer", "deinit", "do", "else", "enum", "extension",
    "fallthrough", "false", "fileprivate", "for", "func", "guard", "if", "import", "in", "init", "inout",
    "internal", "is", "let", "nil", "none", "open", "operator", "precedencegroup", "private", "protocol",
    "public", "repeat", "rethrows", "return", "self", "some", "static", "struct", "subscript", "super",
    "switch", "throw", "throws", "true", "try", "typealias", "var", "where", "while",
}

# Names the generated file itself declares or leans on; a contract model must not shadow them.
_RESERVED_TYPE_NAMES = {
    "JSONValue", "EmptyObject", "AnyCodingKey", "GatewayMethod", "GatewayServerRequest", "RPC",
    "ServerRequest", "RPCMethodName", "ServerRequestName", "GatewayEventType", "GatewayEventPayload",
    "String", "Int", "Double", "Bool", "Array", "Dictionary", "Optional", "Result", "Error", "Data",
    "Date", "Decoder", "Encoder", "Codable", "Hashable", "Sendable", "Set", "Never", "Void",
}


def _pascal(name: str) -> str:
    return "".join(p[:1].upper() + p[1:] for p in re.split(r"[._\-\s]+", name) if p)


def _camel(name: str) -> str:
    lead = len(name) - len(name.lstrip("_"))
    parts = [p for p in re.split(r"[._\-\s]+", name.lstrip("_")) if p]
    if not parts:
        raise ValueError(f"cannot derive a Swift identifier from {name!r}")
    body = parts[0][:1].lower() + parts[0][1:] + "".join(p[:1].upper() + p[1:] for p in parts[1:])
    return "_" * lead + body


def _ident(name: str) -> str:
    """A Swift identifier for a wire key / case name (camelCase, keywords back-ticked)."""
    ident = _camel(name)
    if ident[0].isdigit():
        ident = "_" + ident
    return f"`{ident}`" if ident in _SWIFT_KEYWORDS else ident


def _string_literal(value: str) -> str:
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def _doc(text: str | None, indent: str = "") -> str:
    if not text:
        return ""
    clean = " ".join(text.split())
    return f"{indent}/// {clean}\n"


def _is_null(schema: dict) -> bool:
    return schema.get("type") == "null"


class SwiftRenderer:
    def __init__(self, defs: dict[str, dict]):
        self.defs = defs
        self.emitted: OrderedDict[str, str] = OrderedDict()  # $defs types, in first-use order
        self.helpers: OrderedDict[str, str] = OrderedDict()  # generated union / inline types

    # ── type expressions ───────────────────────────────────────────────────────────────────────

    def resolve(self, schema: dict, owner: str, prop: str) -> tuple[str, bool]:
        """``(swift type, nullable)`` for a property schema; ``nullable`` means ``null`` is on the wire."""
        if "$ref" in schema:
            name = self.ref_name(schema["$ref"])
            self.ensure(name)
            return name, False
        if "const" in schema:
            if not isinstance(schema["const"], str):
                raise ValueError(f"non-string const in {owner}.{prop}: {schema['const']!r}")
            return "String", False
        if "enum" in schema:
            return self.inline_enum(schema, owner, prop), False
        if "anyOf" in schema or "oneOf" in schema:
            variants = schema.get("anyOf") or schema.get("oneOf") or []
            nullable = any(_is_null(v) for v in variants)
            non_null = [v for v in variants if not _is_null(v)]
            if not non_null:
                return "JSONValue", True
            if len(non_null) == 1:
                base, inner_nullable = self.resolve(non_null[0], owner, prop)
                return base, nullable or inner_nullable
            kinds = {v.get("type") for v in non_null}
            if kinds == {"integer", "number"}:
                return "Double", nullable
            if "discriminator" in schema:
                return self.discriminated_enum(schema, non_null, owner, prop), nullable
            return self.union_enum(non_null, owner, prop), nullable
        t = schema.get("type")
        if isinstance(t, list):
            return self.resolve({"anyOf": [{**schema, "type": x} for x in t]}, owner, prop)
        if t == "string":
            return "String", False
        if t == "integer":
            return "Int", False
        if t == "number":
            return "Double", False
        if t == "boolean":
            return "Bool", False
        if t == "null":
            return "JSONValue", True
        if t == "array":
            if "prefixItems" in schema:
                raise ValueError(f"tuple arrays are not supported in Swift output: {owner}.{prop}")
            items = schema.get("items")
            if items is None:
                return "[JSONValue]", False
            base, item_nullable = self.resolve(items, owner, prop + "Item")
            return f"[{base}{'?' if item_nullable else ''}]", False
        if t == "object" or "properties" in schema or "additionalProperties" in schema:
            if schema.get("properties"):
                name = self.helper_name(owner, prop)
                self.helpers[name] = ""  # cycle guard
                self.helpers[name] = self.struct_body(name, schema)
                return name, False
            extra = schema.get("additionalProperties")
            if extra is False:
                return "EmptyObject", False
            if extra in (None, True):
                return "[String: JSONValue]", False
            base, extra_nullable = self.resolve(extra, owner, prop + "Value")
            return f"[String: {base}{'?' if extra_nullable else ''}]", False
        if not schema or set(schema) <= {"title", "description", "default"}:
            return "JSONValue", False
        raise ValueError(f"unsupported JSON-Schema construct: {json.dumps(schema)[:200]}")

    def ref_name(self, ref: str) -> str:
        assert ref.startswith("#/$defs/"), ref
        name = ref[len("#/$defs/"):]
        if name in _RESERVED_TYPE_NAMES:
            raise ValueError(f"contract model name {name!r} collides with a Swift/HermesContract type")
        return name

    def helper_name(self, owner: str, prop: str) -> str:
        name = owner + _pascal(prop)
        if name in self.defs or name in _RESERVED_TYPE_NAMES:
            raise ValueError(f"generated helper type {name!r} collides with a contract model")
        return name

    # ── generated helper types ─────────────────────────────────────────────────────────────────

    def inline_enum(self, schema: dict, owner: str, prop: str) -> str:
        name = self.helper_name(owner, prop)
        if name not in self.helpers:
            self.helpers[name] = self.enum_body(name, schema)
        return name

    def union_enum(self, variants: list[dict], owner: str, prop: str) -> str:
        name = self.helper_name(owner, prop)
        if name in self.helpers:
            return name
        self.helpers[name] = ""
        cases: list[tuple[str, str | None, dict]] = []  # (case, payload type, variant)
        for v in variants:
            if "const" in v:
                cases.append((_ident(str(v["const"])), None, v))
                continue
            base, nullable = self.resolve(v, name, "Value")
            payload = base + ("?" if nullable else "")
            if "$ref" in v:
                case = _camel(base)
            elif v.get("type") == "array":
                depth = base.count("[")
                case = _camel(base.strip("[]?").replace(":", "").replace(" ", "_")) + "Array" * depth
            elif v.get("type") == "integer":
                case = "int"
            elif v.get("type") == "number":
                case = "number"
            elif v.get("type") == "string":
                case = "string"
            elif v.get("type") == "boolean":
                case = "bool"
            else:
                case = "value"
            cases.append((case, payload, v))
        if len({c for c, _, _ in cases}) != len(cases):
            raise ValueError(f"ambiguous union variants for {owner}.{prop}")
        lines = [f"public enum {name}: Codable, Hashable, Sendable {{"]
        for case, payload, _ in cases:
            lines.append(f"    case {case}" + (f"({payload})" if payload else ""))
        lines.append("")
        lines.append("    public init(from decoder: any Decoder) throws {")
        lines.append("        let container = try decoder.singleValueContainer()")
        # Order matters: a const string before a free string, Int before Double (1.5 is not an Int),
        # Bool before anything a Bool could coerce into.
        order = {"const": 0, "boolean": 1, "integer": 2, "number": 3, "$ref": 4, "array": 5, "string": 6, "value": 7}

        def rank(entry: tuple[str, str | None, dict]) -> int:
            v = entry[2]
            if "const" in v:
                return order["const"]
            if "$ref" in v:
                return order["$ref"]
            return order.get(v.get("type") or "value", order["value"])

        for case, payload, v in sorted(cases, key=rank):
            if "const" in v:
                lines.append(f"        if let raw = try? container.decode(String.self), raw == {_string_literal(v['const'])} {{")
                lines.append(f"            self = .{case}")
                lines.append("            return")
                lines.append("        }")
            else:
                lines.append(f"        if let value = try? container.decode({payload.rstrip('?')}.self) {{")
                lines.append(f"            self = .{case}(value)")
                lines.append("            return")
                lines.append("        }")
        lines.append("        throw DecodingError.typeMismatch(")
        lines.append(f"            {name}.self,")
        lines.append(f"            .init(codingPath: decoder.codingPath, debugDescription: \"no {name} variant matched\")")
        lines.append("        )")
        lines.append("    }")
        lines.append("")
        lines.append("    public func encode(to encoder: any Encoder) throws {")
        lines.append("        var container = encoder.singleValueContainer()")
        lines.append("        switch self {")
        for case, payload, v in cases:
            if "const" in v:
                lines.append(f"        case .{case}:")
                lines.append(f"            try container.encode({_string_literal(v['const'])})")
            else:
                lines.append(f"        case .{case}(let value):")
                lines.append("            try container.encode(value)")
        lines.append("        }")
        lines.append("    }")
        lines.append("}")
        self.helpers[name] = "\n".join(lines) + "\n"
        return name

    def discriminated_enum(self, schema: dict, variants: list[dict], owner: str, prop: str) -> str:
        name = self.helper_name(owner, prop)
        if name in self.helpers:
            return name
        self.helpers[name] = ""
        disc = schema["discriminator"]
        key = disc["propertyName"]
        mapping: dict[str, str] = {}
        for tag, ref in disc["mapping"].items():
            target = self.ref_name(ref)
            self.ensure(target)
            mapping[tag] = target
        for v in variants:
            if "$ref" not in v or self.ref_name(v["$ref"]) not in mapping.values():
                raise ValueError(f"discriminated oneOf variant without mapping in {owner}.{prop}")
        lines = [f"public enum {name}: Codable, Hashable, Sendable {{"]
        for tag, target in mapping.items():
            lines.append(f"    case {_ident(tag)}({target})")
        lines.append("")
        lines.append(f"    public static let discriminatorKey = {_string_literal(key)}")
        lines.append("")
        lines.append("    public init(from decoder: any Decoder) throws {")
        lines.append("        let container = try decoder.container(keyedBy: AnyCodingKey.self)")
        lines.append(f"        let tag = try container.decode(String.self, forKey: AnyCodingKey({_string_literal(key)}))")
        lines.append("        switch tag {")
        for tag, target in mapping.items():
            lines.append(f"        case {_string_literal(tag)}:")
            lines.append(f"            self = .{_ident(tag)}(try {target}(from: decoder))")
        lines.append("        default:")
        lines.append("            throw DecodingError.dataCorrupted(")
        lines.append(f"                .init(codingPath: decoder.codingPath, debugDescription: \"unknown {name} {key}: \\(tag)\")")
        lines.append("            )")
        lines.append("        }")
        lines.append("    }")
        lines.append("")
        lines.append("    public func encode(to encoder: any Encoder) throws {")
        lines.append("        switch self {")
        for tag, _ in mapping.items():
            lines.append(f"        case .{_ident(tag)}(let value):")
            lines.append("            try value.encode(to: encoder)")
        lines.append("        }")
        lines.append("    }")
        lines.append("}")
        self.helpers[name] = "\n".join(lines) + "\n"
        return name

    # ── $defs types ────────────────────────────────────────────────────────────────────────────

    def ensure(self, name: str) -> None:
        if name in self.emitted:
            return
        self.emitted[name] = ""  # cycle guard
        schema = self.defs[name]
        doc = _doc(schema.get("description"))
        if "enum" in schema:
            body = self.enum_body(name, schema)
        elif schema.get("properties") or schema.get("type") == "object":
            body = self.struct_body(name, schema)
        else:
            base, nullable = self.resolve(schema, name, "Value")
            body = f"public typealias {name} = {base}{'?' if nullable else ''}\n"
        self.emitted[name] = doc + body

    def enum_body(self, name: str, schema: dict) -> str:
        values = schema["enum"]
        if not all(isinstance(v, str) for v in values):
            raise ValueError(f"non-string enum {name}: {values!r}")
        idents = [_ident(v) for v in values]
        if len(set(idents)) != len(idents):
            raise ValueError(f"enum {name} values collapse to the same Swift identifier: {values!r}")
        lines = [
            f"public struct {name}: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {{",
            "    public let rawValue: String",
            "",
            "    public init(rawValue: String) {",
            "        self.rawValue = rawValue",
            "    }",
            "",
        ]
        for value, ident in zip(values, idents):
            lines.append(f"    public static let {ident} = {name}(rawValue: {_string_literal(value)})")
        lines.append("")
        lines.append(f"    public static let knownValues: [{name}] = [{', '.join('.' + i for i in idents)}]")
        lines.append("")
        lines.append("    public var isKnown: Bool {")
        lines.append("        Self.knownValues.contains(self)")
        lines.append("    }")
        lines.append("")
        lines.append("    public var description: String {")
        lines.append("        rawValue")
        lines.append("    }")
        lines.append("}")
        return "\n".join(lines) + "\n"

    def struct_body(self, name: str, schema: dict) -> str:
        props: dict[str, dict] = schema.get("properties") or {}
        required = set(schema.get("required", ()))
        extra = schema.get("additionalProperties")
        open_extra = extra is not False and bool(props)
        if extra not in (None, True, False):
            extra_type, extra_nullable = self.resolve(extra, name, "AdditionalValue")
            extra_type += "?" if extra_nullable else ""
        else:
            extra_type = "JSONValue"

        fields: list[tuple[str, str, str, bool, str | None]] = []  # (wire key, ident, type, optional, default)
        for key, sub in props.items():
            ident = _ident(key)
            base, nullable = self.resolve(sub, name, key)
            optional = nullable or key not in required
            default = None
            if "const" in sub and isinstance(sub["const"], str):
                default = _string_literal(sub["const"])
            elif optional:
                default = "nil"
            fields.append((key, ident, base + ("?" if optional else ""), optional, default))
        if len({f[1] for f in fields}) != len(fields):
            raise ValueError(f"{name}: two wire keys map to the same Swift property")
        if open_extra and any(f[1] == "additionalProperties" for f in fields):
            raise ValueError(f"{name}: a wire key named additionalProperties on an extra=allow model")

        lines = [f"public struct {name}: Codable, Hashable, Sendable {{"]
        for _, ident, swift_type, _, _ in fields:
            lines.append(f"    public var {ident}: {swift_type}")
        if open_extra:
            lines.append(f"    /// Keys the backend sent that this contract does not declare (the model is ``extra=\"allow\"``).")
            lines.append(f"    public var additionalProperties: [String: {extra_type}]")
        if not fields and not open_extra:
            lines.append("    public init() {}")
            lines.append("}")
            return "\n".join(lines) + "\n"

        lines.append("")
        params = [f"{ident}: {swift_type}" + (f" = {default}" if default is not None else "") for _, ident, swift_type, _, default in fields]
        if open_extra:
            params.append(f"additionalProperties: [String: {extra_type}] = [:]")
        lines.append("    public init(")
        lines.append(",\n".join(f"        {p}" for p in params))
        lines.append("    ) {")
        for _, ident, _, _, _ in fields:
            lines.append(f"        self.{ident} = {ident}")
        if open_extra:
            lines.append("        self.additionalProperties = additionalProperties")
        lines.append("    }")

        if fields:
            lines.append("")
            lines.append("    enum CodingKeys: String, CodingKey, CaseIterable {")
            for key, ident, _, _, _ in fields:
                lines.append(f"        case {ident} = {_string_literal(key)}")
            lines.append("    }")

        if open_extra:
            lines.append("")
            lines.append("    public init(from decoder: any Decoder) throws {")
            lines.append("        let container = try decoder.container(keyedBy: CodingKeys.self)")
            for _, ident, swift_type, optional, _ in fields:
                bare = swift_type.rstrip("?")
                if optional:
                    lines.append(f"        self.{ident} = try container.decodeIfPresent({bare}.self, forKey: .{ident})")
                else:
                    lines.append(f"        self.{ident} = try container.decode({bare}.self, forKey: .{ident})")
            lines.append("        let known = Set(CodingKeys.allCases.map(\\.stringValue))")
            lines.append("        let open = try decoder.container(keyedBy: AnyCodingKey.self)")
            lines.append(f"        var extra: [String: {extra_type}] = [:]")
            lines.append("        for key in open.allKeys where !known.contains(key.stringValue) {")
            lines.append(f"            extra[key.stringValue] = try open.decode({extra_type.rstrip('?')}.self, forKey: key)")
            lines.append("        }")
            lines.append("        self.additionalProperties = extra")
            lines.append("    }")
            lines.append("")
            lines.append("    public func encode(to encoder: any Encoder) throws {")
            lines.append("        var container = encoder.container(keyedBy: CodingKeys.self)")
            for _, ident, _, optional, _ in fields:
                if optional:
                    lines.append(f"        try container.encodeIfPresent({ident}, forKey: .{ident})")
                else:
                    lines.append(f"        try container.encode({ident}, forKey: .{ident})")
            lines.append("        var open = encoder.container(keyedBy: AnyCodingKey.self)")
            lines.append("        for (key, value) in additionalProperties.sorted(by: { $0.key < $1.key }) {")
            lines.append("            try open.encode(value, forKey: AnyCodingKey(key))")
            lines.append("        }")
            lines.append("    }")
        lines.append("}")
        return "\n".join(lines) + "\n"


# ── file assembly ────────────────────────────────────────────────────────────────────────────────


def _case_name(wire_name: str, taken: dict[str, str]) -> str:
    ident = _ident(wire_name)
    if ident in taken and taken[ident] != wire_name:
        raise ValueError(f"{wire_name!r} and {taken[ident]!r} collapse to the same Swift case {ident}")
    taken[ident] = wire_name
    return ident


def render_swift(defs: dict[str, dict], name_of: dict[type, str], *, methods, server_requests, events, header: str) -> str:
    r = SwiftRenderer(defs)
    for name in name_of.values():
        r.ensure(name)

    out = [header, "import Foundation\n", "\n// MARK: - Types\n\n"]
    out.append("\n".join(r.emitted.values()))
    if r.helpers:
        out.append("\n// MARK: - Unions and inline enums\n\n")
        out.append("\n".join(r.helpers.values()))

    out.append("\n// MARK: - Client→server methods\n\n")
    taken: dict[str, str] = {}
    out.append("public enum RPCMethodName: String, CaseIterable, Sendable {\n")
    for m in sorted(methods.values(), key=lambda x: x.name):
        out.append(f"    case {_case_name(m.name, taken)} = {_string_literal(m.name)}\n")
    out.append("}\n\n")
    out.append("/// One namespace per method: `RPC.SessionList.Params`, `RPC.SessionList.Result`, `RPC.SessionList.name`.\n")
    out.append("public enum RPC {\n")
    for m in sorted(methods.values(), key=lambda x: x.name):
        out.append(_doc(m.doc, "    "))
        out.append(f"    public enum {_pascal(m.name)}: GatewayMethod {{\n")
        out.append(f"        public typealias Params = {SWIFT_MODULE}.{name_of[m.params]}\n")
        out.append(f"        public typealias Result = {SWIFT_MODULE}.{name_of[m.result]}\n")
        out.append(f"        public static let name = {_string_literal(m.name)}\n")
        out.append("    }\n\n")
    out[-1] = "    }\n"
    out.append("}\n")

    out.append("\n// MARK: - Server→client requests\n\n")
    taken = {}
    out.append("public enum ServerRequestName: String, CaseIterable, Sendable {\n")
    for s in sorted(server_requests.values(), key=lambda x: x.name):
        out.append(f"    case {_case_name(s.name, taken)} = {_string_literal(s.name)}\n")
    out.append("}\n\n")
    out.append("public enum ServerRequest {\n")
    for s in sorted(server_requests.values(), key=lambda x: x.name):
        out.append(_doc(s.doc, "    "))
        out.append(f"    public enum {_pascal(s.name)}: GatewayServerRequest {{\n")
        out.append(f"        public typealias Params = {SWIFT_MODULE}.{name_of[s.params]}\n")
        out.append(f"        public typealias Result = {SWIFT_MODULE}.{name_of[s.result]}\n")
        out.append(f"        public static let name = {_string_literal(s.name)}\n")
        out.append("    }\n\n")
    out[-1] = "    }\n"
    out.append("}\n")

    out.append("\n// MARK: - Notifications (`event` frames)\n\n")
    taken = {}
    ordered = sorted(events.values(), key=lambda x: x.name)
    cases = {e.name: _case_name(e.name, taken) for e in ordered}
    out.append("public enum GatewayEventType: String, CaseIterable, Sendable {\n")
    for e in ordered:
        out.append(f"    case {cases[e.name]} = {_string_literal(e.name)}\n")
    out.append("}\n\n")
    out.append("/// Typed `payload` of a backend notification; `decode(type:payload:)` returns `nil` for a type this\n")
    out.append("/// build does not know (a newer backend) so the raw envelope can still be routed.\n")
    out.append("public enum GatewayEventPayload: Hashable, Sendable {\n")
    for e in ordered:
        out.append(_doc(e.doc, "    "))
        payload = f"({name_of[e.payload]})" if e.payload is not None else ""
        out.append(f"    case {cases[e.name]}{payload}\n")
    out.append("\n    public var type: GatewayEventType {\n        switch self {\n")
    for e in ordered:
        pattern = f".{cases[e.name]}" if e.payload is None else f".{cases[e.name]}(_)"
        out.append(f"        case {pattern}:\n            return .{cases[e.name]}\n")
    out.append("        }\n    }\n\n")
    out.append("    public static func decode(type: String, payload: JSONValue?) throws -> GatewayEventPayload? {\n")
    out.append("        switch type {\n")
    for e in ordered:
        out.append(f"        case {_string_literal(e.name)}:\n")
        if e.payload is None:
            out.append(f"            return .{cases[e.name]}\n")
        else:
            out.append(f"            return .{cases[e.name]}(try (payload ?? .object([:])).decode({name_of[e.payload]}.self))\n")
    out.append("        default:\n            return nil\n        }\n    }\n}\n")
    return "".join(out)
