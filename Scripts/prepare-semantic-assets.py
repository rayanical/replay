#!/usr/bin/env python3
"""Prepare Timefold's optional MiniLM bundle from the tested local inputs."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import tempfile

from onnxruntime.quantization import QuantType, quantize_dynamic

MODEL_SHA256 = "bbd7b466f6d58e646fdc2bd5fd67b2f5e93c0b687011bd4548c420f7bd46f0c5"
RUNTIME_SHA256 = "fa585fabbea65b823b9a8f7e27d46aee3989d1be7e36b528203d3a1fd613aae7"
VOCAB_SHA256 = "ed6e468755ab55e2123261864a61362cec7d98f30fabbb74a47fb1c6e3c3e699"
QUANTIZED_SHA256 = "e172286d00e1a69ac391636178aae481fffb1257a5d755b78f6fe90df17c52ae"


def verify(path, expected):
    with path.open("rb") as file:
        actual = hashlib.file_digest(file, "sha256").hexdigest()
    if actual != expected:
        raise ValueError(f"Unexpected SHA-256 for {path.name}: {actual}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path, help="Qdrant ONNX snapshot directory")
    parser.add_argument("runtime", type=Path, help="Installed onnxruntime Python package directory")
    parser.add_argument("model_license", type=Path, help="Local Apache 2.0 license text")
    parser.add_argument("--output", type=Path, default=Path("build/SemanticAssets"))
    args = parser.parse_args()
    model = args.snapshot / "model.onnx"
    runtime = args.runtime / "capi/libonnxruntime.1.32.0.dylib"
    verify(model, MODEL_SHA256)
    verify(runtime, RUNTIME_SHA256)

    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output) as temp:
        staging = Path(temp)
        quantized = staging / "minilm.onnx"
        quantize_dynamic(str(model), str(quantized), weight_type=QuantType.QInt8,
                         op_types_to_quantize=["MatMul", "Gather"],
                         extra_options={"MatMulConstBOnly": True})
        verify(quantized, QUANTIZED_SHA256)
        tokenizer = json.loads((args.snapshot / "tokenizer.json").read_text())
        vocab = staging / "vocabulary.json"
        vocab.write_text(json.dumps(tokenizer["model"]["vocab"], ensure_ascii=False, separators=(",", ":")))
        verify(vocab, VOCAB_SHA256)
        shutil.copyfile(runtime, staging / "libonnxruntime.dylib")
        shutil.copyfile(args.runtime / "LICENSE", staging / "LICENSE.ONNXRuntime.txt")
        shutil.copyfile(args.runtime / "ThirdPartyNotices.txt", staging / "NOTICES.ONNXRuntime.txt")
        shutil.copyfile(args.model_license, staging / "LICENSE.MiniLM.txt")
        for source in staging.iterdir():
            source.replace(args.output / source.name)


if __name__ == "__main__":
    main()
