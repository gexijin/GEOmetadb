#!/usr/bin/env python3
"""Pinned SapBERT corpus embedding and blockwise retrieval helper.

This is intentionally the only Python component in the subsystem.  R owns
orchestration, ontology parsing, SQLite, ranking fusion, selection, and exports;
Python exists solely because the project R environment has no transformer runtime.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
from pathlib import Path
from typing import Iterable

import numpy as np
import torch
from transformers import AutoModel, AutoTokenizer

MODEL = "cambridgeltl/SapBERT-from-PubMedBERT-fulltext"
REVISION = "090663c3ae57bf35ffe4d0d468a2a88d03051a4d"
MAX_TOKENS = 25


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for block in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def device_name() -> str:
    return "mps" if torch.backends.mps.is_available() else "cpu"


def load_encoder(device: str):
    tokenizer = AutoTokenizer.from_pretrained(MODEL, revision=REVISION)
    model = AutoModel.from_pretrained(MODEL, revision=REVISION)
    model.eval().to(device)
    return tokenizer, model


@torch.inference_mode()
def encode(texts: list[str], tokenizer, model, device: str, batch_size: int) -> np.ndarray:
    chunks: list[np.ndarray] = []
    for start in range(0, len(texts), batch_size):
        batch = tokenizer(
            texts[start : start + batch_size], padding=True, truncation=True,
            max_length=MAX_TOKENS, return_tensors="pt"
        )
        batch = {k: v.to(device) for k, v in batch.items()}
        cls = model(**batch).last_hidden_state[:, 0, :]
        cls = torch.nn.functional.normalize(cls.float(), p=2, dim=1)
        chunks.append(cls.cpu().numpy().astype(np.float32, copy=False))
    return np.concatenate(chunks, axis=0) if chunks else np.empty((0, 768), np.float32)


def read_aliases(path: Path):
    with path.open(newline="", encoding="utf-8") as fh:
        rows = list(csv.DictReader(fh, delimiter="\t", quotechar='"'))
    return (
        np.asarray([r["alias_id"] for r in rows]),
        np.asarray([r["concept_id"] for r in rows]),
        np.asarray([r["alias"] for r in rows]),
    )


def build_corpus(args) -> None:
    aliases_path = Path(args.aliases)
    output = Path(args.output)
    manifest_path = output.with_suffix(output.suffix + ".manifest.json")
    fingerprint = sha256_file(aliases_path)
    if output.exists() and manifest_path.exists() and not args.force:
        old = json.loads(manifest_path.read_text())
        if (old.get("aliases_sha256") == fingerprint and old.get("model") == MODEL
                and old.get("revision") == REVISION and old.get("max_tokens") == MAX_TOKENS):
            print(json.dumps({"status": "cached", **old}, sort_keys=True))
            return
    alias_ids, concept_ids, texts = read_aliases(aliases_path)
    device = device_name()
    tokenizer, model = load_encoder(device)
    embeddings = encode(texts.tolist(), tokenizer, model, device, args.batch_size)
    output.parent.mkdir(parents=True, exist_ok=True)
    tmp = output.with_suffix(output.suffix + ".tmp")
    with tmp.open("wb") as fh:
        np.savez(fh, embeddings=embeddings, alias_ids=alias_ids,
                 concept_ids=concept_ids, texts=texts)
    tmp.replace(output)
    manifest = {
        "model": MODEL, "revision": REVISION, "max_tokens": MAX_TOKENS,
        "pooling": "cls", "normalization": "l2", "device": device,
        "aliases_sha256": fingerprint, "alias_count": int(len(texts)),
        "embedding_shape": list(embeddings.shape), "npz_sha256": sha256_file(output),
    }
    manifest_path.write_text(json.dumps(manifest, sort_keys=True) + "\n")
    print(json.dumps({"status": "built", **manifest}, sort_keys=True))


def query_records(path: Path):
    with path.open(encoding="utf-8") as fh:
        for line in fh:
            if line.strip():
                yield json.loads(line)


@torch.inference_mode()
def block_topk(query: torch.Tensor, corpus: np.ndarray, top_k: int,
               block_size: int, device: str):
    best_scores = torch.full((query.shape[0], top_k), -float("inf"), device=device)
    best_indices = torch.full((query.shape[0], top_k), -1, dtype=torch.long, device=device)
    for start in range(0, len(corpus), block_size):
        block = torch.from_numpy(corpus[start : start + block_size]).to(device)
        scores = query @ block.T
        k = min(top_k, scores.shape[1])
        vals, inds = torch.topk(scores, k=k, dim=1)
        inds += start
        vals = torch.cat((best_scores, vals), dim=1)
        inds = torch.cat((best_indices, inds), dim=1)
        best_scores, pos = torch.topk(vals, k=top_k, dim=1)
        best_indices = torch.gather(inds, 1, pos)
    return best_scores.cpu().numpy(), best_indices.cpu().numpy()


def retrieve(args) -> None:
    corpus_file = Path(args.corpus)
    query_file = Path(args.queries)
    output = Path(args.output)
    meta = json.loads(corpus_file.with_suffix(corpus_file.suffix + ".manifest.json").read_text())
    if meta.get("model") != MODEL or meta.get("revision") != REVISION:
        raise SystemExit("corpus model/revision does not match pinned SapBERT")
    data = np.load(corpus_file, allow_pickle=False)
    corpus = data["embeddings"]
    concept_ids = data["concept_ids"]
    aliases = data["texts"]
    records = list(query_records(query_file))
    flat: list[tuple[int, int, str]] = []
    for ri, record in enumerate(records):
        for qi, text in enumerate(record["queries"], start=1):
            flat.append((ri, qi, text))
    device = device_name()
    tokenizer, model = load_encoder(device)
    output.parent.mkdir(parents=True, exist_ok=True)
    tmp = output.with_suffix(output.suffix + ".tmp")
    grouped: list[list[dict]] = [[] for _ in records]
    for start in range(0, len(flat), args.query_batch_size):
        chunk = flat[start : start + args.query_batch_size]
        emb = encode([x[2] for x in chunk], tokenizer, model, device, args.batch_size)
        q = torch.from_numpy(emb).to(device)
        # Pull extra aliases, then collapse to concepts deterministically.
        raw_k = min(len(corpus), max(args.top_k * 4, args.top_k))
        scores, indices = block_topk(q, corpus, raw_k, args.corpus_block_size, device)
        for row, (record_i, query_i, _) in enumerate(chunk):
            seen: set[str] = set()
            rank = 0
            order = sorted(range(raw_k), key=lambda j: (-float(scores[row, j]),
                           str(concept_ids[indices[row, j]]), str(aliases[indices[row, j]])))
            for j in order:
                idx = int(indices[row, j]); cid = str(concept_ids[idx])
                if cid in seen:
                    continue
                seen.add(cid); rank += 1
                grouped[record_i].append({
                    "query_index": query_i, "concept_id": cid,
                    "alias": str(aliases[idx]), "score": round(float(scores[row, j]), 8),
                    "rank": rank,
                })
                if rank >= args.top_k:
                    break
        print(f"semantic queries {min(start+len(chunk),len(flat))}/{len(flat)}", flush=True)
    with tmp.open("w", encoding="utf-8") as fh:
        for record, hits in zip(records, grouped):
            fh.write(json.dumps({"mapping_key": record["mapping_key"], "hits": hits},
                                ensure_ascii=False, sort_keys=True) + "\n")
    tmp.replace(output)
    manifest = {
        "model": MODEL, "revision": REVISION, "max_tokens": MAX_TOKENS,
        "pooling": "cls", "normalization": "l2", "device": device,
        "corpus_sha256": sha256_file(corpus_file), "queries_sha256": sha256_file(query_file),
        "output_sha256": sha256_file(output), "key_count": len(records),
        "query_count": len(flat), "top_k": args.top_k,
    }
    output.with_suffix(output.suffix + ".manifest.json").write_text(
        json.dumps(manifest, sort_keys=True) + "\n")
    print(json.dumps(manifest, sort_keys=True))


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="command", required=True)
    b = sub.add_parser("build-corpus")
    b.add_argument("--aliases", required=True); b.add_argument("--output", required=True)
    b.add_argument("--batch-size", type=int, default=256); b.add_argument("--force", action="store_true")
    b.set_defaults(func=build_corpus)
    r = sub.add_parser("retrieve")
    r.add_argument("--corpus", required=True); r.add_argument("--queries", required=True)
    r.add_argument("--output", required=True); r.add_argument("--top-k", type=int, default=100)
    r.add_argument("--batch-size", type=int, default=256)
    r.add_argument("--query-batch-size", type=int, default=64)
    r.add_argument("--corpus-block-size", type=int, default=16384)
    r.set_defaults(func=retrieve)
    return p


if __name__ == "__main__":
    args = parser().parse_args(); args.func(args)

