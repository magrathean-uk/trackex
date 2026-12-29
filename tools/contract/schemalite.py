"""A small JSON Schema (draft 2020-12 subset) validator with no third-party dependency.

Only the keywords in SUPPORTED are understood; a schema that uses any other keyword is
rejected by `check_schema`, so a contract schema can never rely on a keyword this tool
silently ignores. `$ref` resolves `#/...` pointers inside the same document and
`<file>.schema.json#/...` pointers to a sibling schema file.
"""
import json
import math
import os
import re
from datetime import date

SUPPORTED = {
    "$schema", "$id", "$ref", "$defs", "$comment", "title", "description", "examples",
    "type", "enum", "const", "properties", "required", "additionalProperties",
    "items", "prefixItems", "minItems", "maxItems", "uniqueItems",
    "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf",
    "minLength", "maxLength", "pattern", "format",
    "oneOf", "anyOf", "allOf", "not", "minProperties", "maxProperties",
}
# Keywords whose value is a map of name to subschema, or a list of subschemas.
SCHEMA_MAPS = {"properties", "$defs"}
SCHEMA_LISTS = {"prefixItems", "oneOf", "anyOf", "allOf"}
SCHEMA_SINGLE = {"items", "additionalProperties", "not"}

# Matched against the whole string. The fraction may have any length (Overland input, truncated to milliseconds);
# `utc_timestamp` narrows the form of what the hub and devices write with its own pattern.
DATE_TIME_RE = re.compile(
    r"(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(\.\d+)?(Z|[+-]\d{2}:?\d{2})", re.ASCII
)
# A deletion key: UTC only, at most milliseconds, years 0000 to 9999.
LEGACY_KEY_RE = re.compile(r"(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(\.\d{1,3})?Z", re.ASCII)
DATE_RE = re.compile(r"(\d{4})-(\d{2})-(\d{2})", re.ASCII)
UUID_RE = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
FORMATS = {"date-time", "legacy-key-date-time", "date", "uuid", "uri"}


class SchemaError(Exception):
    """The schema itself is malformed or uses an unsupported keyword."""


def _valid_date(y, m, d):
    try:
        date(int(y), int(m), int(d))
        return True
    except ValueError:
        return False


def _valid_civil_date(year, month, day):
    """The proleptic Gregorian rule in integers, for year 0000 too, which `date` cannot hold."""
    leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)
    lengths = (31, 29 if leap else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31)
    return 1 <= month <= 12 and 1 <= day <= lengths[month - 1]


def check_format(fmt, value):
    """Return None when `value` matches `fmt`, else a reason. A date-time must lie in years 0001 to 9999 both as
    written and as a UTC instant; a legacy-key-date-time is UTC and may also lie in year 0000."""
    if fmt == "legacy-key-date-time":
        m = LEGACY_KEY_RE.fullmatch(value)
        if not m:
            return "not a UTC date-time with Z and at most milliseconds"
        y, mo, d, h, mi, s = (int(g) for g in m.groups()[:6])
        if not _valid_civil_date(y, mo, d) or h > 23 or mi > 59 or s > 59:
            return "date-time out of range"
        return None
    if fmt == "date-time":
        m = DATE_TIME_RE.fullmatch(value)
        if not m:
            return "not an ISO 8601 date-time with offset"
        y, mo, d, h, mi, s, _frac, off = m.groups()
        if not _valid_date(y, mo, d) or int(h) > 23 or int(mi) > 59 or int(s) > 59:
            return "date-time out of range"
        offset_min = 0
        if off != "Z":
            digits = off[1:].replace(":", "")
            # The hub refuses an offset past 14:00 (840 minutes) or with minutes above 59.
            if int(digits[2:]) > 59 or int(digits[:2]) * 60 + int(digits[2:]) > 840:
                return "offset out of range"
            offset_min = (int(digits[:2]) * 60 + int(digits[2:])) * (-1 if off[0] == "-" else 1)
        minute = date(int(y), int(mo), int(d)).toordinal() * 1440 + int(h) * 60 + int(mi) - offset_min
        if not date.min.toordinal() * 1440 <= minute < (date.max.toordinal() + 1) * 1440:
            return "UTC instant out of range"
        return None
    if fmt == "date":
        m = DATE_RE.fullmatch(value)
        if not m or not _valid_date(*m.groups()):
            return "not a calendar date YYYY-MM-DD"
        return None
    if fmt == "uuid":
        return None if UUID_RE.fullmatch(value) else "not a UUID"
    if fmt == "uri":
        return None if re.fullmatch(r"[a-z][a-z0-9+.-]*://\S+", value) else "not a URI"
    raise SchemaError(f"unsupported format {fmt!r}")


def _type_ok(name, value):
    if name == "object":
        return isinstance(value, dict)
    if name == "array":
        return isinstance(value, list)
    if name == "string":
        return isinstance(value, str)
    if name == "boolean":
        return isinstance(value, bool)
    if name == "null":
        return value is None
    if name == "integer":
        if isinstance(value, bool):
            return False
        return isinstance(value, int) or (isinstance(value, float) and value.is_integer())
    if name == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    raise SchemaError(f"unknown type {name!r}")


def _search(pattern, value):
    """`pattern` as JSON Schema reads it: `$` is the very end (never before a final newline) and `\\d` is ASCII."""
    if pattern.endswith("$") and not pattern.endswith("\\$"):
        pattern = pattern[:-1] + r"\Z"
    return re.search(pattern, value, re.ASCII)


def _comparable(value):
    """A hashable form of a JSON value that is equal exactly when the values are: numbers by value (1 is 1.0),
    booleans apart from numbers, object members in any order."""
    if isinstance(value, bool):
        return ("boolean", value)
    if isinstance(value, list):
        return ("array", tuple(_comparable(v) for v in value))
    if isinstance(value, dict):
        return ("object", frozenset((k, _comparable(v)) for k, v in value.items()))
    return value


def _json_equal(a, b):
    if isinstance(a, bool) or isinstance(b, bool):
        return type(a) is type(b) and a == b
    return a == b


class Validator:
    def __init__(self, schema_dir):
        self.schema_dir = schema_dir
        self._cache = {}
        self._failed = {}

    def load(self, name):
        """The schema file `name`, read strictly. SchemaError when it cannot be, also on every later call."""
        if name not in self._cache and name not in self._failed:
            try:
                self._cache[name] = strict_load(os.path.join(self.schema_dir, name))
            except (OSError, ValueError) as e:
                reason = e.strerror if isinstance(e, OSError) else str(e)
                self._failed[name] = f"cannot load {name}: {reason}"
        if name in self._failed:
            raise SchemaError(self._failed[name])
        return self._cache[name]

    def _resolve(self, ref, doc_name):
        file_part, _, pointer = ref.partition("#")
        name = file_part or doc_name
        node = self.load(name)
        for token in [t for t in pointer.split("/") if t]:
            token = token.replace("~1", "/").replace("~0", "~")
            if not isinstance(node, dict) or token not in node:
                raise SchemaError(f"unresolvable $ref {ref!r} in {doc_name}")
            node = node[token]
        return node, name

    def check_schema(self, name):
        """Raise SchemaError when the schema uses an unsupported keyword or a broken $ref."""
        self._walk(self.load(name), name, "#")

    def _walk(self, node, doc, where):
        if isinstance(node, bool):
            return
        if not isinstance(node, dict):
            raise SchemaError(f"{doc} {where}: a schema must be an object or a boolean")
        for key, value in node.items():
            if key not in SUPPORTED:
                raise SchemaError(f"{doc} {where}: unsupported keyword {key!r}")
            if key in SCHEMA_MAPS:
                for sub, child in value.items():
                    self._walk(child, doc, f"{where}/{key}/{sub}")
            elif key in SCHEMA_LISTS:
                for i, child in enumerate(value):
                    self._walk(child, doc, f"{where}/{key}/{i}")
            elif key in SCHEMA_SINGLE:
                self._walk(value, doc, f"{where}/{key}")
            elif key == "$ref":
                self._resolve(value, doc)
            elif key == "format" and value not in FORMATS:
                raise SchemaError(f"{doc} {where}: unsupported format {value!r}")

    def errors(self, instance, schema_name):
        out = []
        self._validate(instance, self.load(schema_name), schema_name, "$", out)
        return out

    def _validate(self, value, schema, doc, path, out):
        if schema is True:
            return
        if schema is False:
            out.append(f"{path}: not allowed")
            return
        if "$ref" in schema:
            target, target_doc = self._resolve(schema["$ref"], doc)
            self._validate(value, target, target_doc, path, out)
        if "type" in schema:
            types = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
            if not any(_type_ok(t, value) for t in types):
                out.append(f"{path}: expected {'/'.join(types)}")
                return
        if "const" in schema and not _json_equal(value, schema["const"]):
            out.append(f"{path}: must be {json.dumps(schema['const'])}")
        if "enum" in schema and not any(_json_equal(value, e) for e in schema["enum"]):
            out.append(f"{path}: must be one of {json.dumps(schema['enum'])}")
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            if math.isnan(value) or math.isinf(value):
                out.append(f"{path}: not a finite number")
            if "minimum" in schema and value < schema["minimum"]:
                out.append(f"{path}: below minimum {schema['minimum']}")
            if "maximum" in schema and value > schema["maximum"]:
                out.append(f"{path}: above maximum {schema['maximum']}")
            if "exclusiveMinimum" in schema and value <= schema["exclusiveMinimum"]:
                out.append(f"{path}: must exceed {schema['exclusiveMinimum']}")
            if "exclusiveMaximum" in schema and value >= schema["exclusiveMaximum"]:
                out.append(f"{path}: must be below {schema['exclusiveMaximum']}")
            if "multipleOf" in schema and (value / schema["multipleOf"]) % 1 != 0:
                out.append(f"{path}: not a multiple of {schema['multipleOf']}")
        if isinstance(value, str):
            if "minLength" in schema and len(value) < schema["minLength"]:
                out.append(f"{path}: shorter than {schema['minLength']}")
            if "maxLength" in schema and len(value) > schema["maxLength"]:
                out.append(f"{path}: longer than {schema['maxLength']}")
            if "pattern" in schema and not _search(schema["pattern"], value):
                out.append(f"{path}: does not match {schema['pattern']}")
            if "format" in schema:
                reason = check_format(schema["format"], value)
                if reason:
                    out.append(f"{path}: {reason}")
        if isinstance(value, list):
            if "minItems" in schema and len(value) < schema["minItems"]:
                out.append(f"{path}: fewer than {schema['minItems']} items")
            if "maxItems" in schema and len(value) > schema["maxItems"]:
                out.append(f"{path}: more than {schema['maxItems']} items")
            if schema.get("uniqueItems"):
                if len({_comparable(v) for v in value}) != len(value):
                    out.append(f"{path}: items are not unique")
            prefix = schema.get("prefixItems", [])
            for i, item in enumerate(value):
                if i < len(prefix):
                    self._validate(item, prefix[i], doc, f"{path}[{i}]", out)
                elif "items" in schema:
                    self._validate(item, schema["items"], doc, f"{path}[{i}]", out)
        if isinstance(value, dict):
            if "minProperties" in schema and len(value) < schema["minProperties"]:
                out.append(f"{path}: fewer than {schema['minProperties']} members")
            if "maxProperties" in schema and len(value) > schema["maxProperties"]:
                out.append(f"{path}: more than {schema['maxProperties']} members")
            for req in schema.get("required", []):
                if req not in value:
                    out.append(f"{path}: missing {req!r}")
            props = schema.get("properties", {})
            for key, child in value.items():
                if key in props:
                    self._validate(child, props[key], doc, f"{path}.{key}", out)
                elif "additionalProperties" in schema:
                    self._validate(child, schema["additionalProperties"], doc, f"{path}.{key}", out)
        for sub in schema.get("allOf", []):
            self._validate(value, sub, doc, path, out)
        if "anyOf" in schema:
            if not any(not self._sub(value, s, doc, path) for s in schema["anyOf"]):
                out.append(f"{path}: matches none of anyOf")
        if "oneOf" in schema:
            hits = sum(1 for s in schema["oneOf"] if not self._sub(value, s, doc, path))
            if hits != 1:
                out.append(f"{path}: matches {hits} of oneOf, expected exactly 1")
        if "not" in schema and not self._sub(value, schema["not"], doc, path):
            out.append(f"{path}: matches a forbidden schema")

    def _sub(self, value, schema, doc, path):
        errs = []
        self._validate(value, schema, doc, path, errs)
        return errs


def strict_load(path):
    """Load JSON, refusing duplicate keys and NaN or Infinity literals."""
    def pairs(items):
        seen = {}
        for k, v in items:
            if k in seen:
                raise ValueError(f"duplicate key {k!r}")
            seen[k] = v
        return seen

    def bad_constant(name):
        raise ValueError(f"non-standard number {name}")

    with open(path, encoding="utf-8") as f:
        return json.load(f, object_pairs_hook=pairs, parse_constant=bad_constant)


__all__ = ["Validator", "SchemaError", "check_format", "strict_load"]
