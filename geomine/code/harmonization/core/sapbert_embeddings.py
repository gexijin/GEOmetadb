#!/usr/bin/env python3
"""Generic pinned transformer embeddings and blockwise ontology retrieval."""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
from pathlib import Path

import numpy as np
import torch
from transformers import AutoModel, AutoTokenizer

DRIVER_VERSION = "sapbert_embeddings_v2_unique_concepts"

def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def choose_device(requested: str) -> str:
    if requested != "auto":
        return requested
    return "mps" if torch.backends.mps.is_available() else "cpu"


def load_encoder(args):
    device = choose_device(args.device)
    common = {"revision": args.revision, "cache_dir": args.cache}
    tokenizer = AutoTokenizer.from_pretrained(args.model, **common)
    model = AutoModel.from_pretrained(args.model, **common)
    model.eval().to(device)
    return tokenizer, model, device


@torch.inference_mode()
def encode(texts, tokenizer, model, device, batch_size, max_tokens):
    chunks = []
    for start in range(0, len(texts), batch_size):
        batch = tokenizer(texts[start:start + batch_size], padding=True, truncation=True,
                          max_length=max_tokens, return_tensors="pt")
        batch = {key: value.to(device) for key, value in batch.items()}
        cls = model(**batch).last_hidden_state[:, 0, :]
        cls = torch.nn.functional.normalize(cls.float(), p=2, dim=1)
        chunks.append(cls.cpu().numpy().astype(np.float32, copy=False))
    width = int(getattr(model.config, "hidden_size", 768))
    return np.concatenate(chunks) if chunks else np.empty((0, width), np.float32)


def read_aliases(path: Path):
    with path.open(newline="", encoding="utf-8") as handle:
        rows = list(csv.DictReader(handle, delimiter="\t", quotechar='"'))
    return (np.asarray([row["alias_id"] for row in rows]),
            np.asarray([row["concept_id"] for row in rows]),
            np.asarray([row["alias"] for row in rows]))


def fingerprint(args, input_hash):
    return {"driver_version": DRIVER_VERSION, "model": args.model, "revision": args.revision,
            "max_tokens": args.max_tokens, "pooling": "cls", "normalization": "l2",
            "input_sha256": input_hash}


def write_json_atomic(path: Path, value: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(value, sort_keys=True) + "\n")
    tmp.replace(path)


def build_corpus(args):
    source, output = Path(args.input), Path(args.output)
    manifest_path = Path(args.manifest)
    expected = fingerprint(args, sha256_file(source))
    if output.exists() and manifest_path.exists() and not args.force:
        try:
            previous = json.loads(manifest_path.read_text())
        except (OSError, json.JSONDecodeError):
            previous = {}
        if (all(previous.get(key) == value for key, value in expected.items()) and
                previous.get("output_sha256") == sha256_file(output)):
            print(json.dumps({"status": "cached", **previous}, sort_keys=True)); return
    alias_ids, concept_ids, texts = read_aliases(source)
    tokenizer, model, device = load_encoder(args)
    embeddings = encode(texts.tolist(), tokenizer, model, device, args.batch_size, args.max_tokens)
    output.parent.mkdir(parents=True, exist_ok=True)
    tmp = output.with_suffix(output.suffix + ".tmp")
    with tmp.open("wb") as handle:
        np.savez(handle, embeddings=embeddings, alias_ids=alias_ids,
                 concept_ids=concept_ids, texts=texts)
    tmp.replace(output)
    manifest = {**expected, "device": device, "input": str(source), "output": str(output),
                "alias_count": len(texts), "embedding_shape": list(embeddings.shape),
                "output_sha256": sha256_file(output)}
    write_json_atomic(manifest_path, manifest)
    print(json.dumps({"status": "built", **manifest}, sort_keys=True))


@torch.inference_mode()
def block_topk(query, corpus, top_k, block_size, device):
    best_scores = torch.full((query.shape[0], top_k), -float("inf"), device=device)
    best_indices = torch.full((query.shape[0], top_k), -1, dtype=torch.long, device=device)
    for start in range(0, len(corpus), block_size):
        block = torch.from_numpy(corpus[start:start + block_size]).to(device)
        values, indices = torch.topk(query @ block.T, k=min(top_k, len(block)), dim=1)
        indices += start
        values = torch.cat((best_scores, values), dim=1)
        indices = torch.cat((best_indices, indices), dim=1)
        best_scores, positions = torch.topk(values, k=top_k, dim=1)
        best_indices = torch.gather(indices, 1, positions)
    return best_scores.cpu().numpy(), best_indices.cpu().numpy()


def read_queries(path):
    with Path(path).open(encoding="utf-8") as handle:
        return [json.loads(line) for line in handle if line.strip()]


def retrieve(args):
    corpus_path, query_path, output = Path(args.input), Path(args.queries), Path(args.output)
    corpus_manifest_path = Path(args.corpus_manifest)
    try:
        corpus_manifest = json.loads(corpus_manifest_path.read_text())
    except (OSError, json.JSONDecodeError) as error:
        raise SystemExit(f"invalid corpus manifest: {error}") from error
    expected_corpus = {"driver_version": DRIVER_VERSION,
                       "model": args.model, "revision": args.revision,
                       "max_tokens": args.max_tokens, "pooling": "cls",
                       "normalization": "l2", "output_sha256": sha256_file(corpus_path)}
    if any(corpus_manifest.get(key) != value for key, value in expected_corpus.items()):
        raise SystemExit("corpus manifest does not match the requested encoder or corpus file")
    data = np.load(corpus_path, allow_pickle=False)
    corpus, concept_ids, aliases = data["embeddings"], data["concept_ids"], data["texts"]
    records = read_queries(query_path)
    flat = [(ri, qi, text) for ri, record in enumerate(records)
            for qi, text in enumerate(record["queries"], start=1)]
    tokenizer, model, device = load_encoder(args)
    grouped = [[] for _ in records]
    for start in range(0, len(flat), args.query_batch_size):
        chunk = flat[start:start + args.query_batch_size]
        embedded = encode([item[2] for item in chunk], tokenizer, model, device,
                          args.batch_size, args.max_tokens)
        raw_k = min(len(corpus), max(args.top_k * 4, args.top_k))
        while True:
            scores, indices = block_topk(torch.from_numpy(embedded).to(device), corpus, raw_k,
                                         args.corpus_block_size, device)
            enough_unique = all(len({str(concept_ids[index]) for index in row if index >= 0})
                                >= args.top_k for row in indices)
            if enough_unique or raw_k == len(corpus):
                break
            raw_k = min(len(corpus), raw_k * 2)
        for row, (record_i, query_i, _) in enumerate(chunk):
            seen, rank = set(), 0
            order = sorted(range(raw_k), key=lambda j: (-float(scores[row, j]),
                str(concept_ids[indices[row, j]]), str(aliases[indices[row, j]])))
            for j in order:
                idx, cid = int(indices[row, j]), str(concept_ids[indices[row, j]])
                if cid in seen: continue
                seen.add(cid); rank += 1
                grouped[record_i].append({"query_index": query_i, "concept_id": cid,
                    "alias": str(aliases[idx]), "score": round(float(scores[row, j]), 8),
                    "rank": rank})
                if rank >= args.top_k: break
    output.parent.mkdir(parents=True, exist_ok=True)
    tmp = output.with_suffix(output.suffix + ".tmp")
    with tmp.open("w", encoding="utf-8") as handle:
        for record, hits in zip(records, grouped):
            handle.write(json.dumps({"query_key": record["query_key"], "hits": hits},
                                    ensure_ascii=False, sort_keys=True) + "\n")
    tmp.replace(output)
    manifest = {**fingerprint(args, sha256_file(query_path)), "device": device,
        "corpus_sha256": sha256_file(corpus_path), "queries_sha256": sha256_file(query_path),
        "output_sha256": sha256_file(output), "query_key_count": len(records),
        "query_count": len(flat), "top_k": args.top_k}
    write_json_atomic(Path(args.manifest), manifest)
    print(json.dumps(manifest, sort_keys=True))


def make_parser():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=("build-corpus", "retrieve"))
    parser.add_argument("--input", required=True); parser.add_argument("--output", required=True)
    parser.add_argument("--manifest", required=True); parser.add_argument("--cache", required=True)
    parser.add_argument("--model", required=True); parser.add_argument("--revision", required=True)
    parser.add_argument("--batch-size", required=True, type=int)
    parser.add_argument("--max-tokens", type=int, default=25); parser.add_argument("--device", default="auto")
    parser.add_argument("--force", action="store_true"); parser.add_argument("--queries")
    parser.add_argument("--corpus-manifest")
    parser.add_argument("--query-batch-size", type=int, default=64)
    parser.add_argument("--corpus-block-size", type=int, default=16384)
    parser.add_argument("--top-k", type=int, default=100)
    return parser


if __name__ == "__main__":
    arguments = make_parser().parse_args()
    if arguments.command == "retrieve" and (not arguments.queries or not arguments.corpus_manifest):
        raise SystemExit("--queries and --corpus-manifest are required for retrieve")
    (build_corpus if arguments.command == "build-corpus" else retrieve)(arguments)
