#ifndef OPEN_WAKE_WORD_H
#define OPEN_WAKE_WORD_H

#include <stdint.h>
#include <stdbool.h>

#if defined(_WIN32)
#define OWW_EXPORT __declspec(dllexport)
#elif defined(__APPLE__)
#define OWW_EXPORT __attribute__((visibility("default"))) __attribute__((used))
#else
#define OWW_EXPORT __attribute__((visibility("default")))
#endif

#ifdef __cplusplus
extern "C" {
#endif

// Initialize the OpenWakeWord engine with the given model paths.
// Returns 0 on success, non-zero on error.
OWW_EXPORT int oww_init(const char* mel_model_path, const char* emb_model_path, const char* ww_model_path);

// Process a chunk of 16kHz PCM audio data.
// Length is the number of int16_t samples (not bytes).
// Note: Chunk size should ideally match the engine's internal step frame size (e.g., 1280 samples = 80ms)
OWW_EXPORT void oww_process_audio(const int16_t* audio_data, int length);

// Get the latest probability for the wake word model.
OWW_EXPORT float oww_get_probability();

// Return the current boolean activation state (threshold triggered).
OWW_EXPORT bool oww_is_activated();

// Set the probability threshold that triggers a detection.
OWW_EXPORT void oww_set_threshold(float threshold);

// Clean up and release the engine resources.
OWW_EXPORT void oww_destroy();

// Speaker embedding model (the Nexus voice check). Loads an ONNX model that
// maps mono 16 kHz float32 audio [1, samples] (4000..160000 samples) to one
// embedding vector [1, dim]. Returns 0 on success. Only one model is held at a
// time; a second init replaces the first.
OWW_EXPORT int oww_spk_init(const char* model_path);

// Embedding size of the loaded speaker model, or 0 when none is loaded.
OWW_EXPORT int oww_spk_dim();

// Computes one embedding. Returns 0 on success, non-zero on error.
OWW_EXPORT int oww_spk_embed(const float* samples, int length, float* out, int out_len);

// Releases the speaker model.
OWW_EXPORT int oww_spk_release();

#ifdef __cplusplus
}
#endif

#endif // OPEN_WAKE_WORD_H
