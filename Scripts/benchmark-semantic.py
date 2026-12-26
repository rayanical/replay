#!/usr/bin/env python3
"""Test local retrieval on generated transcript passages. External weights must already be cached."""

import argparse
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import time
import unicodedata

APPLE = r"""
import Foundation
import NaturalLanguage

struct Inputs: Decodable {
    let passages: [String]
    let queries: [String]
}

struct Output: Encodable {
    let load: Double
    let index: Double
    let scores: [[Double]]
    let queryTimes: [Double]
}

func elapsed(_ since: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - since) / 1_000_000
}

let inputs = try JSONDecoder().decode(Inputs.self, from: FileHandle.standardInput.readDataToEndOfFile())
let loadStart = DispatchTime.now().uptimeNanoseconds
guard let model = NLEmbedding.sentenceEmbedding(for: .english) else {
    fatalError("Apple's English sentence embedding is unavailable")
}
let load = elapsed(loadStart)

func vector(_ text: String) -> [Double] {
    guard let values = model.vector(for: text) else { fatalError("Missing embedding") }
    let norm = sqrt(values.reduce(0) { $0 + $1 * $1 })
    guard norm > 0 else { fatalError("Zero embedding") }
    return values.map { $0 / norm }
}

let indexStart = DispatchTime.now().uptimeNanoseconds
let vectors = inputs.passages.map(vector)
let index = elapsed(indexStart)
var times: [Double] = []
let scores = inputs.queries.map { text in
    let start = DispatchTime.now().uptimeNanoseconds
    let query = vector(text)
    let result = vectors.map { passage in zip(query, passage).reduce(0) { $0 + $1.0 * $1.1 } }
    times.append(elapsed(start))
    return result
}
FileHandle.standardOutput.write(try JSONEncoder().encode(Output(load: load, index: index, scores: scores, queryTimes: times)))
"""


def apple(passages, queries):
    with tempfile.TemporaryDirectory(prefix="timefold-embedding-") as directory:
        root = Path(directory)
        source = root / "main.swift"
        binary = root / "apple"
        source.write_text(APPLE)
        subprocess.run(["swiftc", "-O", "-module-cache-path", str(root / "cache"), str(source), "-o", str(binary)], check=True)
        inputs = json.dumps({"passages": passages, "queries": queries})
        result = subprocess.run([str(binary)], input=inputs, text=True, capture_output=True, check=True)
        return json.loads(result.stdout)


def external(name, cache, passages, queries):
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["VECLIB_MAXIMUM_THREADS"] = "1"
    import numpy as np
    import onnxruntime
    from fastembed import TextEmbedding

    onnxruntime.disable_telemetry_events()
    start = time.perf_counter()
    model = TextEmbedding(model_name=name, cache_dir=cache, threads=2, local_files_only=True)
    load = (time.perf_counter() - start) * 1000
    start = time.perf_counter()
    vectors = np.array(list(model.passage_embed(passages)), dtype=np.float32)
    vectors /= np.linalg.norm(vectors, axis=1, keepdims=True)
    index = (time.perf_counter() - start) * 1000
    scores, times = [], []
    for query in queries:
        start = time.perf_counter()
        vector = next(iter(model.query_embed(query)))
        scores.append((vectors @ (vector / np.linalg.norm(vector))).tolist())
        times.append((time.perf_counter() - start) * 1000)
    return dict(load=load, index=index, scores=scores, queryTimes=times)


def normalize(text):
    return "".join(c for c in unicodedata.normalize("NFKD", text.casefold()) if not unicodedata.combining(c))


def report(name, passages, fixtures, scores=None, cutoff=None):
    counters = {}
    for n, (query, target, kind) in enumerate(fixtures):
        ranked = [i for i, passage in enumerate(passages) if normalize(query) in passage]
        if scores is not None:
            row = scores[n]
            ranked.extend(i for i in sorted(range(len(row)), key=lambda i: -row[i])
                          if i not in ranked and (cutoff is None or row[i] >= cutoff))
        hits, total = counters.get(kind, (0, 0))
        correct = not ranked if target is None else target in ranked[:3]
        counters[kind] = (hits + correct, total + 1)
    print(name, " ".join(f"{kind}={hits}/{total}" for kind, (hits, total) in counters.items()))


def main():
    options = argparse.ArgumentParser(description=__doc__)
    options.add_argument("--model", action="append", default=[], help="FastEmbed model name from the local cache")
    options.add_argument("--cache", help="Path to the local FastEmbed model cache")
    options.add_argument("--skip-apple", action="store_true")
    args = options.parse_args()
    if args.model and not args.cache:
        options.error("--cache is required for external models")
    fixtures = json.loads((Path(__file__).resolve().parents[1] / "Tests/SemanticRankingFixtures.json").read_text())
    passages, cases = fixtures["passages"], fixtures["queries"]
    queries = [case[0] for case in cases]
    normalized = [normalize(passage) for passage in passages]
    report("Exact only", normalized, cases)
    models = ([] if args.skip_apple else ["Apple"]) + args.model
    for name in models:
        result = apple(passages, queries) if name == "Apple" else external(name, args.cache, passages, queries)
        warm = sorted(result["queryTimes"][1:])
        p95 = warm[math.ceil(len(warm) * 0.95) - 1]
        print(f"\n{name} · load {result['load']:.1f} ms · index {result['index']:.1f} ms"
              f" · warm query median {statistics.median(warm):.1f} ms · p95 {p95:.1f} ms")
        report("  no cutoff", normalized, cases, result["scores"])
        for cutoff in (0.30, 0.40, 0.55, 0.60, 0.65, 0.70):
            report(f"  cutoff {cutoff:.2f}", normalized, cases, result["scores"], cutoff)


if __name__ == "__main__":
    main()
