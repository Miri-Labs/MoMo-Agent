#ifndef C_MOMO_MAC_SPEECH_COREML_H
#define C_MOMO_MAC_SPEECH_COREML_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MoMoMOSSCoreMLHandle MoMoMOSSCoreMLHandle;
typedef struct MoMoReDimNetCoreMLHandle MoMoReDimNetCoreMLHandle;

// ============================================================================
// MOSS-Transcribe-Diarize 0.9B CoreML (ANE + GPU) Runtime
// ============================================================================

/// Creates a stateful CoreML runtime for MOSSAudioEncoder + MOSSDecoder + embedding.int8.bin.
/// Returns NULL and writes an error message on failure.
MoMoMOSSCoreMLHandle *MoMoMOSSCreate(
    const char *encoder_mlmodelc_path,
    const char *decoder_mlmodelc_path,
    const char *embedding_int8_path,
    int32_t max_kv_len,
    int32_t prefill_len,
    char *error_buf,
    size_t error_buf_size);

/// Creates a stateful CoreML runtime with an explicit compute-unit preference:
/// - compute_mode == 0: Auto (CPU+ANE -> All -> CPU+GPU -> CPUOnly)
/// - compute_mode == 1: CPU+GPU -> CPUOnly (bypasses ANE FP16 overflow on problematic audio)
/// - compute_mode == 2: CPUOnly
MoMoMOSSCoreMLHandle *MoMoMOSSCreateWithMode(
    const char *encoder_mlmodelc_path,
    const char *decoder_mlmodelc_path,
    const char *embedding_int8_path,
    int32_t max_kv_len,
    int32_t prefill_len,
    int32_t compute_mode,
    char *error_buf,
    size_t error_buf_size);

void MoMoMOSSDestroy(MoMoMOSSCoreMLHandle *handle);

/// Bit 0 (1): AudioEncoder ANE/GPU, Bit 1 (2): Decoder ANE/GPU.
int32_t MoMoMOSSAcceleratorMask(const MoMoMOSSCoreMLHandle *handle);
int32_t MoMoMOSSMaxKvLen(const MoMoMOSSCoreMLHandle *handle);
int32_t MoMoMOSSShortKvLen(const MoMoMOSSCoreMLHandle *handle);
int32_t MoMoMOSSPrefillLen(const MoMoMOSSCoreMLHandle *handle);

/// Runs MOSSAudioEncoder on one 30s Whisper log-mel chunk [1, 80, 3000] (row-major float32).
/// Writes 375 x 1024 float32 embeddings to out_embeds (capacity >= 375 * 1024 floats).
/// Returns 0 on success, -1 on error.
int32_t MoMoMOSSEncodeAudioChunk(
    MoMoMOSSCoreMLHandle *handle,
    const float *mel_80x3000,
    float *out_embeds_375x1024,
    char *error_buf,
    size_t error_buf_size);

/// Step/cancellation callback invoked during prefill (token_id == -1) and after each generated token.
/// Return values:
/// - 0: continue
/// - 1: stop early (truncation/repetition guard; out_possibly_truncated = 1)
/// - 2: cancel immediately (MoMoMOSSGenerateEx returns -2)
/// - 3: stop early due to empty-tag hallucination loop (out_possibly_truncated = 2)
typedef int32_t (*MoMoMOSSStepCallback)(int32_t token_id, int32_t gen_count, void *user_data);

/// Runs full prompt prefill + greedy autoregressive decoding with repetition guard.
/// - token_ids: full prompt sequence including expanded audio_token_id & time markers (length = prompt_len).
/// - audio_embeds: flattened [num_audio_tokens, 1024] float32 embeddings to inject at audio_token_id positions.
/// - out_token_ids: buffer of capacity max_new_tokens.
/// - out_generated_count: actual generated token count.
/// - out_possibly_truncated: 1 if generation stopped due to max_new_tokens/max_kv_len/repetition, 2 for empty-tag loop.
/// Returns 0 on success, -1 on error, -2 if cancelled.
int32_t MoMoMOSSGenerate(
    MoMoMOSSCoreMLHandle *handle,
    const int32_t *token_ids,
    int32_t prompt_len,
    int32_t audio_token_id,
    const float *audio_embeds,
    int32_t num_audio_tokens,
    int32_t eos_token_id,
    int32_t im_end_token_id,
    int32_t max_new_tokens,
    int32_t *out_token_ids,
    int32_t *out_generated_count,
    int32_t *out_possibly_truncated,
    char *error_buf,
    size_t error_buf_size);

int32_t MoMoMOSSGenerateEx(
    MoMoMOSSCoreMLHandle *handle,
    const int32_t *token_ids,
    int32_t prompt_len,
    int32_t audio_token_id,
    const float *audio_embeds,
    int32_t num_audio_tokens,
    int32_t eos_token_id,
    int32_t im_end_token_id,
    int32_t max_new_tokens,
    int32_t *out_token_ids,
    int32_t *out_generated_count,
    int32_t *out_possibly_truncated,
    MoMoMOSSStepCallback step_cb,
    void *step_user_data,
    char *error_buf,
    size_t error_buf_size);

// ============================================================================
// ReDimNet2+ LMFT B6 CoreML (ANE) Speaker Embedding Runtime
// ============================================================================

MoMoReDimNetCoreMLHandle *MoMoReDimNetCreate(
    const char *mlmodelc_path,
    char *error_buf,
    size_t error_buf_size);

void MoMoReDimNetDestroy(MoMoReDimNetCoreMLHandle *handle);

/// Bit 0 (1): ReDimNet2+ loaded on ANE/GPU.
int32_t MoMoReDimNetAcceleratorMask(const MoMoReDimNetCoreMLHandle *handle);

/// Runs ReDimNet2Plus.mlmodelc on a 72-band mel spectrogram [1, 1, 72, num_frames] (row-major float32).
/// num_frames must match one of the exported buckets (200, 400, 600).
/// Writes 192 L2-normalized float32 values into out_embedding.
/// Returns 0 on success, -1 on error.
int32_t MoMoReDimNetEmbed(
    MoMoReDimNetCoreMLHandle *handle,
    const float *mel_72xT,
    int32_t num_frames,
    float *out_embedding_192,
    char *error_buf,
    size_t error_buf_size);

#ifdef __cplusplus
}
#endif

#endif // C_MOMO_MAC_SPEECH_COREML_H
