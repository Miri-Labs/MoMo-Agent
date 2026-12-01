#!/usr/bin/env python3
"""Export MIT/ast-finetuned-audioset-10-10-0.4593 (Audio Spectrogram Transformer, 527 AudioSet classes)
to Apple CoreML (`AudioSetAST.mlmodelc`, ANE-native 4D Conv2d MLProgram) with exact Kaldi fbank frontend tables.

Exports into `--output-dir`:
  1. `AudioSetAST.mlmodelc`
     - Input:  `fbank` (`[1, 1024, 128]` float32, normalized Kaldi 128-mel spectrogram, 10.24s @ 16 kHz)
     - Output: `probs` (`[1, 527]` float32, sigmoid multi-label probabilities across all 527 AudioSet classes)
     - ANE-native channels-first `[1, 768, 1, 1214]` 1x1 Conv2d transformer blocks (matching `MOSSAudioEncoderANE`)
     - Supports FP16 or INT8 W8A16 per-channel weights (`--quantize int8`, ~86 MB)
  2. `ast_config.json`          — exact frontend normalization, framing, parity metrics & SHA-256 checksums
  3. `audioset_labels.json`     — ordered 527-element list of official AudioSet class names (`id2label`)
  4. `kaldi_mel_128x257.bin`    — exact Kaldi HTK mel filterbank (`[128, 257]` float32)
  5. `hanning_window_400.bin`   — exact Kaldi Hanning window (`[400]` float32)

Usage:
    uv run --no-project --python 3.12 \\
        --with "torch>=2.4,<2.8" --with "torchaudio>=2.4,<2.8" \\
        --with "transformers>=4.44,<5" --with "coremltools==9.0" \\
        --with "numpy<2.4" --with "scipy>=1.12" --with "huggingface_hub>=0.25" \\
        python Tools/AudioSetASTCoreML/export_ast_audioset_coreml.py \\
        --output-dir "$HOME/Library/Application Support/MoMoAgent/Agent/models/speech-coreml-v1/AudioSetAST"
"""

from __future__ import annotations

import argparse
import gc
import hashlib
import json
import math
import shutil
import subprocess
import sys
import time
from pathlib import Path

import coremltools as ct
import coremltools.optimize.coreml as cto
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
import torchaudio
from transformers import ASTFeatureExtractor, ASTForAudioClassification

MODEL_ID = "MIT/ast-finetuned-audioset-10-10-0.4593"
AST_DIM = 768
AST_HEADS = 12
AST_HEAD_DIM = 64
AST_FFN = 3072
AST_LAYERS = 12
AST_NUM_PATCHES = 1212  # 12 freq patches x 101 time patches (16x16, stride 10x10 on 128x1024)
AST_SEQ = AST_NUM_PATCHES + 2  # cls + distillation + 1212 = 1214
AST_NUM_LABELS = 527


def log(msg: str) -> None:
    print(msg, flush=True)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


class ANELayerNorm4D(nn.Module):
    """Channels-first LayerNorm on [1, C, 1, S] via hardware LayerNorm over last dim."""

    def __init__(self, dim: int, eps: float = 1e-5):
        super().__init__()
        self.dim = dim
        self.eps = max(eps, 1e-5)
        self.weight = nn.Parameter(torch.ones(dim))
        self.bias = nn.Parameter(torch.zeros(dim))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        xt = x.permute(0, 3, 2, 1)  # [1, S, 1, C]
        normed = F.layer_norm(xt, (self.dim,), self.weight, self.bias, self.eps)
        return normed.permute(0, 3, 2, 1)


class ASTANEEncoderLayer(nn.Module):
    """ANE-native Pre-LN ViT/AST block in channels-first [1, 768, 1, 1214] layout."""

    def __init__(self):
        super().__init__()
        self.layernorm_before = ANELayerNorm4D(AST_DIM, eps=1e-5)
        self.q_proj = nn.Conv2d(AST_DIM, AST_DIM, 1, bias=True)
        self.k_proj = nn.Conv2d(AST_DIM, AST_DIM, 1, bias=True)
        self.v_proj = nn.Conv2d(AST_DIM, AST_DIM, 1, bias=True)
        self.out_proj = nn.Conv2d(AST_DIM, AST_DIM, 1, bias=True)
        self.layernorm_after = ANELayerNorm4D(AST_DIM, eps=1e-5)
        self.fc1 = nn.Conv2d(AST_DIM, AST_FFN, 1, bias=True)
        self.fc2 = nn.Conv2d(AST_FFN, AST_DIM, 1, bias=True)
        self.scale = AST_HEAD_DIM ** (-0.5)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        # x: [1, 768, 1, 1214]
        residual = x
        h = self.layernorm_before(x)
        q = self.q_proj(h).view(1, AST_HEADS, AST_HEAD_DIM, AST_SEQ).transpose(2, 3)  # [1, 12, 1214, 64]
        k = self.k_proj(h).view(1, AST_HEADS, AST_HEAD_DIM, AST_SEQ)                  # [1, 12, 64, 1214]
        v = self.v_proj(h).view(1, AST_HEADS, AST_HEAD_DIM, AST_SEQ).transpose(2, 3)  # [1, 12, 1214, 64]

        scores = torch.matmul(q * self.scale, k)
        probs = F.softmax(scores, dim=-1)
        attn_out = torch.matmul(probs, v).transpose(2, 3).reshape(1, AST_DIM, 1, AST_SEQ)
        x = residual + self.out_proj(attn_out)

        residual = x
        h2 = self.layernorm_after(x)
        x = residual + self.fc2(F.gelu(self.fc1(h2)))
        return x


class ASTAudioSetANE(nn.Module):
    """ANE-native MIT/ast-finetuned-audioset-10-10-0.4593 returning calibrated sigmoid probs [1, 527]."""

    def __init__(self):
        super().__init__()
        self.patch_proj = nn.Conv2d(1, AST_DIM, kernel_size=(16, 16), stride=(10, 10), bias=True)
        self.register_buffer("cls_dist_tokens", torch.zeros(1, AST_DIM, 1, 2))
        self.register_buffer("position_embeddings", torch.zeros(1, AST_DIM, 1, AST_SEQ))
        self.layers = nn.ModuleList([ASTANEEncoderLayer() for _ in range(AST_LAYERS)])
        self.final_layernorm = nn.LayerNorm(AST_DIM, eps=1e-5)
        self.classifier_layernorm = nn.LayerNorm(AST_DIM, eps=1e-5)
        self.classifier_dense = nn.Linear(AST_DIM, AST_NUM_LABELS, bias=True)

    def forward(self, fbank: torch.Tensor) -> torch.Tensor:
        # fbank: [1, 1024, 128] -> [1, 1, 128, 1024]
        x_in = fbank.unsqueeze(1).transpose(2, 3)
        patches = self.patch_proj(x_in).reshape(1, AST_DIM, 1, AST_NUM_PATCHES)
        x = torch.cat((self.cls_dist_tokens, patches), dim=3) + self.position_embeddings
        for layer in self.layers:
            x = layer(x)
        # Only CLS (0) and distillation (1) tokens feed the classification head.
        first2 = x[:, :, 0, :2].transpose(1, 2)  # [1, 2, 768]
        first2 = self.final_layernorm(first2)
        pooled = (first2[:, 0, :] + first2[:, 1, :]) * 0.5  # [1, 768]
        logits = self.classifier_dense(self.classifier_layernorm(pooled))
        return torch.sigmoid(logits)


def build_ane_ast_from_hf(hf_model: ASTForAudioClassification) -> ASTAudioSetANE:
    sd = hf_model.state_dict()
    ane = ASTAudioSetANE()
    p = "audio_spectrogram_transformer."
    with torch.no_grad():
        ane.patch_proj.weight.copy_(sd[p + "embeddings.patch_embeddings.projection.weight"].float())
        ane.patch_proj.bias.copy_(sd[p + "embeddings.patch_embeddings.projection.bias"].float())
        cls_t = sd[p + "embeddings.cls_token"].float()           # [1, 1, 768]
        dist_t = sd[p + "embeddings.distillation_token"].float() # [1, 1, 768]
        cat_t = torch.cat((cls_t, dist_t), dim=1)                # [1, 2, 768]
        ane.cls_dist_tokens.copy_(cat_t.transpose(1, 2).unsqueeze(2))
        pos = sd[p + "embeddings.position_embeddings"].float()   # [1, 1214, 768]
        ane.position_embeddings.copy_(pos.transpose(1, 2).unsqueeze(2))

        for i in range(AST_LAYERS):
            lp = f"{p}encoder.layer.{i}."
            layer = ane.layers[i]
            layer.layernorm_before.weight.copy_(sd[lp + "layernorm_before.weight"].float())
            layer.layernorm_before.bias.copy_(sd[lp + "layernorm_before.bias"].float())
            layer.q_proj.weight.copy_(sd[lp + "attention.attention.query.weight"].float().unsqueeze(-1).unsqueeze(-1))
            layer.q_proj.bias.copy_(sd[lp + "attention.attention.query.bias"].float())
            layer.k_proj.weight.copy_(sd[lp + "attention.attention.key.weight"].float().unsqueeze(-1).unsqueeze(-1))
            layer.k_proj.bias.copy_(sd[lp + "attention.attention.key.bias"].float())
            layer.v_proj.weight.copy_(sd[lp + "attention.attention.value.weight"].float().unsqueeze(-1).unsqueeze(-1))
            layer.v_proj.bias.copy_(sd[lp + "attention.attention.value.bias"].float())
            layer.out_proj.weight.copy_(sd[lp + "attention.output.dense.weight"].float().unsqueeze(-1).unsqueeze(-1))
            layer.out_proj.bias.copy_(sd[lp + "attention.output.dense.bias"].float())
            layer.layernorm_after.weight.copy_(sd[lp + "layernorm_after.weight"].float())
            layer.layernorm_after.bias.copy_(sd[lp + "layernorm_after.bias"].float())
            layer.fc1.weight.copy_(sd[lp + "intermediate.dense.weight"].float().unsqueeze(-1).unsqueeze(-1))
            layer.fc1.bias.copy_(sd[lp + "intermediate.dense.bias"].float())
            layer.fc2.weight.copy_(sd[lp + "output.dense.weight"].float().unsqueeze(-1).unsqueeze(-1))
            layer.fc2.bias.copy_(sd[lp + "output.dense.bias"].float())

        ane.final_layernorm.weight.copy_(sd[p + "layernorm.weight"].float())
        ane.final_layernorm.bias.copy_(sd[p + "layernorm.bias"].float())
        ane.classifier_layernorm.weight.copy_(sd["classifier.layernorm.weight"].float())
        ane.classifier_layernorm.bias.copy_(sd["classifier.layernorm.bias"].float())
        ane.classifier_dense.weight.copy_(sd["classifier.dense.weight"].float())
        ane.classifier_dense.bias.copy_(sd["classifier.dense.bias"].float())
    ane.eval()
    return ane


def compute_kaldi_tables() -> tuple[np.ndarray, np.ndarray]:
    """Extract the exact Kaldi HTK mel filterbank [128, 257] and Hanning window [400] matching torchaudio."""
    mel_bins, _ = torchaudio.compliance.kaldi.get_mel_banks(
        num_bins=128,
        window_length_padded=512,
        sample_freq=16000.0,
        low_freq=20.0,
        high_freq=8000.0,
        vtln_low=100.0,
        vtln_high=-500.0,
        vtln_warp_factor=1.0,
    )
    mel_257 = torch.nn.functional.pad(mel_bins, (0, 1), mode="constant", value=0.0)
    assert mel_257.shape == (128, 257), f"Unexpected mel shape: {mel_257.shape}"

    n = np.arange(400, dtype=np.float64)
    hann = (0.5 - 0.5 * np.cos(2.0 * math.pi * n / (400.0 - 1.0))).astype(np.float32)
    return mel_257.detach().cpu().numpy().astype("<f4"), hann.astype("<f4")


def reference_numpy_fbank(
    wav: np.ndarray,
    mel_257: np.ndarray,
    hann_400: np.ndarray,
    mean: float,
    std: float,
    max_length: int = 1024,
) -> np.ndarray:
    """Pure NumPy reimplementation of ASTFeatureExtractor (mirrors Swift Accelerate vDSP frontend bit-for-bit)."""
    x = np.asarray(wav, dtype=np.float32)
    if len(x) == 0:
        return np.zeros((max_length, 128), dtype=np.float32)
    x = x - np.mean(x, dtype=np.float64).astype(np.float32)
    frame_len = 400
    frame_shift = 160
    if len(x) < frame_len:
        x = np.pad(x, (0, frame_len - len(x)))
    num_frames = 1 + (len(x) - frame_len) // frame_shift
    frames = np.lib.stride_tricks.as_strided(
        x,
        shape=(num_frames, frame_len),
        strides=(x.strides[0] * frame_shift, x.strides[0]),
    ).copy()
    frames -= np.mean(frames, axis=1, keepdims=True)
    pre = np.empty_like(frames)
    pre[:, 0] = frames[:, 0] * (1.0 - 0.97)
    pre[:, 1:] = frames[:, 1:] - 0.97 * frames[:, :-1]
    windowed = pre * hann_400[None, :]
    spec = np.fft.rfft(windowed, n=512, axis=1)
    power = (spec.real * spec.real + spec.imag * spec.imag).astype(np.float32)
    mel_energy = np.maximum(power @ mel_257.T, np.finfo(np.float32).eps)
    log_mel = np.log(mel_energy)
    if log_mel.shape[0] < max_length:
        pad = np.zeros((max_length - log_mel.shape[0], 128), dtype=np.float32)
        log_mel = np.concatenate([log_mel, pad], axis=0)
    else:
        log_mel = log_mel[:max_length]
    return ((log_mel - mean) / (std * 2.0)).astype(np.float32)


def make_synthetic_test_clips() -> dict[str, np.ndarray]:
    """Generate deterministic non-trivial acoustic signals to verify both parity and class semantics."""
    sr = 16000
    t = np.arange(sr * 4, dtype=np.float32) / sr
    chord = (
        0.25 * np.sin(2 * math.pi * 261.63 * t)
        + 0.20 * np.sin(2 * math.pi * 329.63 * t)
        + 0.20 * np.sin(2 * math.pi * 392.00 * t)
        + 0.12 * np.sin(2 * math.pi * 523.25 * t)
    ) * (0.6 + 0.4 * np.sin(2 * math.pi * 0.5 * t))
    rng = np.random.default_rng(42)
    white = rng.standard_normal(sr * 4).astype(np.float32) * 0.08
    clicks = np.zeros(sr * 4, dtype=np.float32)
    for idx in range(0, sr * 4 - 200, int(sr * 0.14)):
        decay = np.exp(-np.arange(160, dtype=np.float32) / 18.0)
        clicks[idx : idx + 160] += rng.standard_normal(160).astype(np.float32) * decay * 0.5
    return {
        "musical_chord": chord.astype(np.float32),
        "broadband_noise": white.astype(np.float32),
        "periodic_clicks": clicks.astype(np.float32),
    }


def audit_ane_compute_plan(mlc_path: Path, compute_unit_name: str) -> dict:
    """Subprocess MLComputePlan + ANECCompile() audit."""
    code = f"""
import json, time
import coremltools as ct
from coremltools.models.compute_plan import MLComputePlan

mlc = {str(mlc_path)!r}
cu = getattr(ct.ComputeUnit, {compute_unit_name!r})
plan = MLComputePlan.load_from_path(mlc, compute_units=cu)
fn = plan.model_structure.program.functions["main"]
total = 0
by_dev = {{}}
for op in fn.block.operations:
    if op.operator_name == "const" or "constexpr_" in op.operator_name:
        continue
    total += 1
    u = plan.get_compute_device_usage_for_mlprogram_operation(op)
    dev = type(u.preferred_compute_device).__name__ if u and u.preferred_compute_device else "None"
    by_dev[dev] = by_dev.get(dev, 0) + 1

t0 = time.perf_counter()
_ = ct.models.CompiledMLModel(mlc, compute_units=cu)
cold_load_s = time.perf_counter() - t0

t1 = time.perf_counter()
_ = ct.models.CompiledMLModel(mlc, compute_units=cu)
warm_load_s = time.perf_counter() - t1

print(json.dumps({{
    "computeUnits": {compute_unit_name!r},
    "totalComputeOps": total,
    "opsByDevice": by_dev,
    "coldLoadSec": round(cold_load_s, 3),
    "warmLoadSec": round(warm_load_s, 3),
}}))
"""
    proc = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, check=True)
    anec_fails = proc.stderr.count("ANECCompile() FAILED")
    audit = json.loads(proc.stdout.strip().splitlines()[-1])
    audit["anecCompileFailures"] = anec_fails
    log(f"  AudioSetAST ComputePlan audit ({compute_unit_name}): {json.dumps(audit)}")
    return audit


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--model-id", default=MODEL_ID, help="Hugging Face model ID or local snapshot directory")
    parser.add_argument("--output-dir", type=Path, required=True, help="Output directory for AudioSetAST CoreML bundle")
    parser.add_argument(
        "--quantize",
        choices=["fp16", "int8"],
        default="int8",
        help="Weight precision: fp16 (~172 MB) or int8 per-channel W8A16 (~86 MB, default)",
    )
    parser.add_argument(
        "--compute-units",
        choices=["CPU_AND_GPU", "CPU_AND_NE", "ALL"],
        default="CPU_AND_GPU",
        help="Compute unit target for parity/latency verification (default: CPU_AND_GPU — fast ~1.4s cold load & ~100ms/window on Metal without ANE contention with MOSS)",
    )
    parser.add_argument("--test-wav", type=Path, default=None, help="Optional 16 kHz mono WAV for real parity check")
    args = parser.parse_args()

    torch.set_grad_enabled(False)
    out = args.output_dir.resolve()
    work = out.parent / (out.name + ".work")
    out.mkdir(parents=True, exist_ok=True)
    work.mkdir(parents=True, exist_ok=True)

    t0 = time.perf_counter()
    try:
        local_only = Path(args.model_id).exists()
        log(f"Loading {args.model_id} (local_only={local_only}) ...")
        extractor = ASTFeatureExtractor.from_pretrained(args.model_id, local_files_only=local_only)
        hf_model = ASTForAudioClassification.from_pretrained(
            args.model_id,
            attn_implementation="eager",
            local_files_only=local_only,
        )
        hf_model.eval()

        num_labels = int(hf_model.config.num_labels)
        assert num_labels == AST_NUM_LABELS, f"Expected 527 AudioSet labels, got {num_labels}"
        labels = [str(hf_model.config.id2label[i]) for i in range(num_labels)]
        mean = float(extractor.mean)
        std = float(extractor.std)
        max_length = int(extractor.max_length)
        num_mel_bins = int(extractor.num_mel_bins)
        assert max_length == 1024 and num_mel_bins == 128, f"Unexpected shape: ({max_length}, {num_mel_bins})"

        # 1. Export exact Kaldi frontend tables and verify NumPy frontend matches HF ASTFeatureExtractor
        mel_257, hann_400 = compute_kaldi_tables()
        clips = make_synthetic_test_clips()
        for name, wav in clips.items():
            hf_feat = extractor(wav, sampling_rate=16000, return_tensors="np")["input_values"][0]
            np_feat = reference_numpy_fbank(wav, mel_257, hann_400, mean=mean, std=std, max_length=max_length)
            feat_diff = float(np.max(np.abs(hf_feat - np_feat)))
            log(f"  [frontend parity:{name}] max_abs_diff={feat_diff:.6f}")
            assert feat_diff < 2e-3, f"Frontend parity too high for {name}: {feat_diff}"

        mel_path = out / "kaldi_mel_128x257.bin"
        mel_path.write_bytes(mel_257.tobytes())
        hann_path = out / "hanning_window_400.bin"
        hann_path.write_bytes(hann_400.tobytes())
        labels_path = out / "audioset_labels.json"
        labels_path.write_text(json.dumps(labels, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

        # 2. Build ANE-native 4D Conv2d AST and verify exact FP32 parity against HuggingFace reference
        ane_model = build_ane_ast_from_hf(hf_model)
        with torch.inference_mode():
            probe_feat = torch.from_numpy(
                extractor(clips["musical_chord"], sampling_rate=16000, return_tensors="np")["input_values"].astype(np.float32)
            )
            hf_probs = torch.sigmoid(hf_model(input_values=probe_feat).logits).squeeze(0).numpy()
            ane_probs = ane_model(probe_feat).squeeze(0).numpy()
            ane_fp32_diff = float(np.max(np.abs(hf_probs - ane_probs)))
            log(f"  [PyTorch ANE-4D vs HF FP32 parity] max_abs_diff={ane_fp32_diff:.7f}")
            assert ane_fp32_diff < 1e-4, f"ANE 4D rewrite diverged from HF reference: {ane_fp32_diff}"

        # 3. Trace & convert to CoreML MLProgram with skip_model_load=True (no eager unquantized ANE compile)
        example = torch.zeros(1, max_length, num_mel_bins, dtype=torch.float32)
        with torch.inference_mode():
            traced = torch.jit.trace(ane_model, (example,), check_trace=False)

        log("Converting ANE-4D AST to CoreML MLProgram (FP16, skip_model_load=True)...")
        mlmodel = ct.convert(
            traced,
            inputs=[ct.TensorType(name="fbank", shape=(1, max_length, num_mel_bins), dtype=np.float32)],
            outputs=[ct.TensorType(name="probs", dtype=np.float32)],
            compute_precision=ct.precision.FLOAT16,
            minimum_deployment_target=ct.target.macOS15,
            convert_to="mlprogram",
            skip_model_load=True,
        )

        if args.quantize == "int8":
            log("Applying per-channel INT8 weight compression (W8A16)...")
            qcfg = cto.OptimizationConfig(
                global_config=cto.OpLinearQuantizerConfig(
                    mode="linear_symmetric",
                    dtype="int8",
                    granularity="per_channel",
                    weight_threshold=512,
                )
            )
            mlmodel = cto.linear_quantize_weights(mlmodel, config=qcfg)

        pkg = work / "AudioSetAST.mlpackage"
        shutil.rmtree(pkg, ignore_errors=True)
        mlmodel.save(str(pkg))
        del mlmodel, traced
        gc.collect()

        mlc = out / "AudioSetAST.mlmodelc"
        shutil.rmtree(mlc, ignore_errors=True)
        log("Compiling AudioSetAST.mlpackage -> AudioSetAST.mlmodelc ...")
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(pkg), str(out)], check=True)
        shutil.rmtree(pkg, ignore_errors=True)

        # 4. Verify CoreML numerical parity & latency on ALL synthetic clips (+ optional real wav)
        cu = getattr(ct.ComputeUnit, args.compute_units)
        log(f"Loading CompiledMLModel with compute_units={args.compute_units} ...")
        t_load = time.perf_counter()
        cm = ct.models.CompiledMLModel(str(mlc), compute_units=cu)
        log(f"Loaded AudioSetAST.mlmodelc in {time.perf_counter() - t_load:.2f}s")

        parity_report: dict[str, dict] = {}
        all_clips = dict(clips)
        if args.test_wav and args.test_wav.is_file():
            import wave

            with wave.open(str(args.test_wav), "rb") as w:
                assert w.getframerate() == 16000 and w.getnchannels() == 1
                raw = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float32) / 32768.0
            all_clips[f"real:{args.test_wav.name}"] = raw[: 16000 * 10]

        # Warmup
        _ = cm.predict({"fbank": np.zeros((1, max_length, num_mel_bins), dtype=np.float32)})

        latencies_ms: list[float] = []
        for name, wav in all_clips.items():
            hf_feat = extractor(wav, sampling_rate=16000, return_tensors="np")["input_values"].astype(np.float32)
            with torch.inference_mode():
                pt_probs = torch.sigmoid(hf_model(input_values=torch.from_numpy(hf_feat)).logits).squeeze(0).cpu().numpy()

            t_inf = time.perf_counter()
            cm_probs = cm.predict({"fbank": hf_feat})["probs"].reshape(-1).astype(np.float32)
            dt_ms = (time.perf_counter() - t_inf) * 1000.0
            latencies_ms.append(dt_ms)

            assert np.all(np.isfinite(cm_probs)), f"Non-finite CoreML output on {name}"
            cos = float(np.dot(pt_probs, cm_probs) / max(np.linalg.norm(pt_probs) * np.linalg.norm(cm_probs), 1e-12))
            max_abs = float(np.max(np.abs(pt_probs - cm_probs)))
            pt_top5 = [labels[int(i)] for i in np.argsort(pt_probs)[-5:][::-1]]
            cm_top5 = [labels[int(i)] for i in np.argsort(cm_probs)[-5:][::-1]]
            top1_match = pt_top5[0] == cm_top5[0]
            log(
                f"  [parity:{name}] cos={cos:.6f} max_abs={max_abs:.5f} latency={dt_ms:.1f}ms "
                f"top3_cm={[(labels[int(i)], round(float(cm_probs[i]), 3)) for i in np.argsort(cm_probs)[-3:][::-1]]}"
            )
            assert cos >= 0.995, f"CoreML cosine parity too low on {name}: {cos}"
            assert max_abs <= 0.03, f"CoreML max prob diff too high on {name}: {max_abs}"
            assert top1_match, f"Top-1 mismatch on {name}: pt={pt_top5[0]} vs cm={cm_top5[0]}"
            parity_report[name] = {
                "cosine": round(cos, 6),
                "maxAbsDiff": round(max_abs, 5),
                "latencyMs": round(dt_ms, 2),
                "top5": cm_top5,
            }

        del cm
        gc.collect()

        audit = audit_ane_compute_plan(mlc, args.compute_units)
        weight_bytes = (mlc / "weights" / "weight.bin").stat().st_size

        cfg = {
            "model": MODEL_ID,
            "quantize": args.quantize,
            "recommendedComputeUnits": args.compute_units,
            "sampleRate": 16000,
            "frameLength": 400,
            "frameShift": 160,
            "fftLength": 512,
            "preEmphasis": 0.97,
            "numMelBins": num_mel_bins,
            "maxFrames": max_length,
            "windowSeconds": round((max_length - 1) * 0.01 + 0.025, 3),
            "normMean": mean,
            "normStd": std,
            "numLabels": num_labels,
            "weightBytes": weight_bytes,
            "medianLatencyMs": round(float(np.median(latencies_ms)), 2),
            "melFilterbankFile": mel_path.name,
            "melFilterbankSha256": sha256_file(mel_path),
            "windowFile": hann_path.name,
            "windowSha256": sha256_file(hann_path),
            "labelsFile": labels_path.name,
            "labelsSha256": sha256_file(labels_path),
            "computePlan": audit,
            "parity": parity_report,
        }
        (out / "ast_config.json").write_text(json.dumps(cfg, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        log(
            f"DONE in {time.perf_counter() - t0:.1f}s -> {out} "
            f"(weight.bin={weight_bytes / (1024 * 1024):.1f} MB, median={cfg['medianLatencyMs']} ms)"
        )
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
