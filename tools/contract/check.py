#!/usr/bin/env python3
"""Validate every contract fixture against its JSON Schema.

Layout: `fixtures/<area>/valid/<schema>--<case>.json` must validate against
`docs/api/schemas/<schema>.schema.json`; `fixtures/<area>/invalid/<schema>--<case>.json`
must fail it. The check also fails when a schema uses an unsupported keyword, a fixture
names an unknown schema, a JSON file lies outside a valid or invalid folder, or a body
schema has no valid fixture (a definitions-only library schema needs none).
Exit 0 on success, 1 with one line per problem otherwise.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from schemalite import SchemaError, Validator, strict_load  # noqa: E402

KINDS = ("valid", "invalid")


def default_root():
    return os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))


def schema_name_of(filename):
    stem = filename[: -len(".json")]
    if "--" not in stem:
        return None
    return stem.split("--", 1)[0]


def is_library(schema):
    """A definitions-only schema (no type, no $ref) is a library, not a body, and needs no fixture."""
    return isinstance(schema, dict) and "$defs" in schema and "type" not in schema and "$ref" not in schema


def check(root):
    """Return (problems, counts) for the repository at `root`."""
    problems = []
    counts = {"schemas": 0, "valid": 0, "invalid": 0}
    schema_dir = os.path.join(root, "docs", "api", "schemas")
    fixture_dir = os.path.join(root, "fixtures")
    validator = Validator(schema_dir)

    schemas = sorted(n[: -len(".schema.json")] for n in os.listdir(schema_dir) if n.endswith(".schema.json"))
    broken = set()
    for name in schemas:
        try:
            validator.check_schema(f"{name}.schema.json")
            counts["schemas"] += 1
        except SchemaError as e:
            problems.append(f"schema {name}: {e}")
            broken.add(name)
    covered = set()

    for dirpath, dirnames, filenames in os.walk(fixture_dir):
        dirnames.sort()
        rel_dir = os.path.relpath(dirpath, root)
        kind = os.path.basename(dirpath)
        for filename in sorted(filenames):
            if not filename.endswith(".json"):
                continue
            rel = os.path.join(rel_dir, filename)
            if kind not in KINDS:
                problems.append(f"{rel}: JSON fixture outside a valid/ or invalid/ folder")
                continue
            schema = schema_name_of(filename)
            if schema is None:
                problems.append(f"{rel}: name must be <schema>--<case>.json")
                continue
            if schema not in schemas:
                problems.append(f"{rel}: unknown schema {schema!r}")
                continue
            if schema in broken:  # reported above; its fixtures cannot be judged
                continue
            try:
                instance = strict_load(os.path.join(dirpath, filename))
            except ValueError as e:
                if kind == "valid":
                    problems.append(f"{rel}: not strict JSON ({e})")
                else:
                    counts["invalid"] += 1
                continue
            try:
                errors = validator.errors(instance, f"{schema}.schema.json")
            except SchemaError as e:
                problems.append(f"{rel}: {e}")
                continue
            if kind == "valid":
                if errors:
                    problems.append(f"{rel}: invalid against {schema}: {'; '.join(errors[:3])}")
                else:
                    covered.add(schema)
                    counts["valid"] += 1
            else:
                if errors:
                    counts["invalid"] += 1
                else:
                    problems.append(f"{rel}: invalid fixture passes {schema}")

    for name in schemas:
        if name not in broken and name not in covered and not is_library(validator.load(f"{name}.schema.json")):
            problems.append(f"schema {name}: no valid fixture")
    return problems, counts


def main(argv):
    root = os.path.abspath(argv[1]) if len(argv) > 1 else default_root()
    problems, counts = check(root)
    for p in problems:
        print(f"FAIL {p}")
    if problems:
        print(f"contract check failed: {len(problems)} problem(s)")
        return 1
    print(
        f"contract check passed: {counts['schemas']} schemas, "
        f"{counts['valid']} valid and {counts['invalid']} invalid fixtures"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
