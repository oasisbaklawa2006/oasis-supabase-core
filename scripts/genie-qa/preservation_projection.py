#!/usr/bin/env python3
"""Restrict the protected-state census to the columns that existed before a forward apply.

A forward apply may add columns to a protected table. That changes whole-row
fingerprints although no earlier value changed. Projecting each row onto the
columns recorded before the apply keeps changed values, removed rows, added rows,
and dropped or renamed columns detectable.
"""
import json
import pathlib
import re
import sys

TABLE = re.compile(r"FROM ((?:auth|public|storage)\.[a-z0-9_]+) t\)")
COLUMN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


def tables(census):
    return TABLE.findall(census)


def columns_query(census):
    names = ", ".join("'%s'" % name for name in tables(census))
    # Table names match TABLE in the reviewed census file, never outside input.
    return (
        "SELECT jsonb_object_agg(name, cols) FROM (SELECT name, "  # nosec B608
        "(SELECT jsonb_agg(a.attname ORDER BY a.attname) FROM pg_attribute a "
        "WHERE a.attrelid = name::regclass AND a.attnum > 0 AND NOT a.attisdropped) AS cols "
        "FROM unnest(ARRAY[%s]) AS name) s" % names
    )


def missing_columns(recorded, current):
    """Recorded columns that no longer exist. An empty table would not show this in its rows."""
    return sorted(
        "%s.%s" % (table, column)
        for table, names in recorded.items()
        for column in set(names) - set(current.get(table) or [])
    )


def project(census, columns):
    expected = tables(census)
    if sorted(columns) != sorted(expected):
        raise ValueError("recorded column list does not match the census tables")
    lines = census.splitlines(keepends=True)
    projected = 0
    for index, line in enumerate(lines):
        match = TABLE.search(line)
        if not match:
            continue
        names = columns[match.group(1)]
        if not names or not all(isinstance(n, str) and COLUMN.fullmatch(n) for n in names):
            raise ValueError("invalid recorded column list")
        # Column names passed COLUMN.fullmatch above; table names come from the reviewed census.
        row = (
            "(SELECT jsonb_object_agg(e.key, e.value) FROM jsonb_each(to_jsonb(t)) e "  # nosec B608
            "WHERE e.key = ANY(ARRAY[%s]))" % ", ".join("'%s'" % n for n in names)
        )
        lines[index] = line.replace("to_jsonb(t)", row)
        projected += 1
    if projected != len(expected):
        raise ValueError("census layout changed; projection refused")
    return "".join(lines)


if __name__ == "__main__":
    mode, census_path = sys.argv[1], pathlib.Path(sys.argv[2])
    if mode == "check-columns":
        recorded, current = (json.loads(pathlib.Path(p).read_text()) for p in sys.argv[2:4])
        lost = missing_columns(recorded, current)
        if lost:
            raise SystemExit("missing protected columns: " + ", ".join(lost))
        raise SystemExit(0)
    source = census_path.read_text()
    if mode == "columns-query":
        print(columns_query(source))
    elif mode == "project":
        print(project(source, json.loads(pathlib.Path(sys.argv[3]).read_text())), end="")
    else:
        raise SystemExit("usage: preservation_projection.py columns-query|project census.sql [columns.json] | check-columns recorded.json current.json")
