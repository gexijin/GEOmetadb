#!/usr/bin/env python3
"""Resolve observed GEO organism strings against one frozen NCBI taxdump."""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import unicodedata
import zipfile
from pathlib import Path


ANIMAL = 33208       # Metazoa
PLANT = 33090        # Viridiplantae
MICROBE_ROOTS = {2, 2157, 4751, 10239}  # Bacteria, Archaea, Fungi, viruses


def normalize(value: str) -> str:
    value = unicodedata.normalize("NFKC", value)
    value = "".join(ch for ch in unicodedata.normalize("NFKD", value)
                    if not unicodedata.combining(ch)).lower()
    return " ".join("".join(ch if ch.isalnum() else " " for ch in value).split())


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def dmp_fields(raw: bytes) -> list[str]:
    return [part.strip() for part in raw.decode("utf-8", "replace").split("\t|\t")]


def classify(taxid: int, parents: dict[int, int]) -> str:
    seen: set[int] = set()
    current = taxid
    while current not in seen:
        seen.add(current)
        parent = parents.get(current)
        if parent is None or parent == current:
            break
        current = parent
    if ANIMAL in seen:
        return "animal"
    if PLANT in seen:
        return "plant"
    if seen & MICROBE_ROOTS:
        return "microbe"
    return "other"


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--archive", required=True)
    parser.add_argument("--names", required=True,
                        help="newline-delimited observed organism names")
    parser.add_argument("--output", required=True)
    parser.add_argument("--manifest", required=True)
    parser.add_argument("--release", required=True)
    parser.add_argument("--sha256", required=True)
    args = parser.parse_args()

    archive = Path(args.archive)
    actual = sha256_file(archive)
    if actual != args.sha256:
        raise SystemExit(f"taxonomy checksum mismatch: expected {args.sha256}, got {actual}")
    raw_names = sorted({line.strip() for line in Path(args.names).read_text().splitlines()
                        if line.strip()})
    observed: dict[str, set[str]] = {}
    for raw in raw_names:
        observed.setdefault(normalize(raw), set()).add(raw)
    matches: dict[str, dict[int, list[tuple[str, str]]]] = {
        key: {} for key in observed
    }
    accepted_classes = {"scientific name", "synonym", "equivalent name",
                        "genbank synonym", "includes", "authority"}

    with zipfile.ZipFile(archive) as bundle:
        with bundle.open("names.dmp") as handle:
            for raw in handle:
                fields = dmp_fields(raw)
                if len(fields) < 4:
                    continue
                taxid, name, name_class = int(fields[0]), fields[1], fields[3].rstrip("\t|")
                key = normalize(name)
                if key in matches and name_class in accepted_classes:
                    matches[key].setdefault(taxid, []).append((name, name_class))
        parents: dict[int, int] = {}
        with bundle.open("nodes.dmp") as handle:
            for raw in handle:
                fields = dmp_fields(raw)
                if len(fields) >= 2:
                    parents[int(fields[0])] = int(fields[1])

    rows = []
    for key in sorted(observed):
        hit = matches[key]
        taxids = sorted(hit)
        if len(taxids) == 1:
            taxid = taxids[0]
            lineage = classify(taxid, parents)
            status = "unique"
            matched = sorted(hit[taxid], key=lambda item: (item[1] != "scientific name",
                                                           item[0], item[1]))[0]
        elif taxids:
            taxid = None
            lineage = "unresolved"
            status = "ambiguous_name"
            matched = ("", "")
        else:
            taxid = None
            lineage = "unresolved"
            status = "not_found"
            matched = ("", "")
        rows.append({"normalized_name": key,
                     "raw_names_json": json.dumps(sorted(observed[key]), ensure_ascii=False,
                                                   separators=(",", ":")),
                     "taxids": ";".join(map(str, taxids)),
                     "taxid": "" if taxid is None else taxid,
                     "lineage": lineage, "match_status": status,
                     "matched_name": matched[0], "matched_name_class": matched[1]})

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    tmp = output.with_suffix(output.suffix + ".tmp")
    with tmp.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=list(rows[0]) if rows else [
            "normalized_name", "raw_names_json", "taxids", "taxid", "lineage",
            "match_status", "matched_name", "matched_name_class"], delimiter="\t")
        writer.writeheader()
        writer.writerows(rows)
    tmp.replace(output)
    manifest = {"release": args.release, "archive": str(archive),
                "archive_sha256": actual, "observed_name_count": len(rows),
                "resolved_count": sum(row["match_status"] == "unique" for row in rows),
                "ambiguous_count": sum(row["match_status"] == "ambiguous_name" for row in rows),
                "not_found_count": sum(row["match_status"] == "not_found" for row in rows),
                "output_sha256": sha256_file(output)}
    Path(args.manifest).write_text(json.dumps(manifest, sort_keys=True) + "\n")
    print(json.dumps(manifest, sort_keys=True))


if __name__ == "__main__":
    main()
