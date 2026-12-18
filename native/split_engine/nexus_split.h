// C ABI for the Nexus real-model split helper.
//
// The helper is built on a pinned llama.cpp source with a small layer-range
// patch. It loads only the layers a device owns:
//   * prefix: tokenizer + embedding + layers [0, layer_end), returns hidden rows
//   * suffix: layers [layer_start, n_layer) + final norm + output head,
//             accepts hidden rows and returns one greedily sampled token
//   * full:   all layers on one device, for the PC-alone baseline
//
// No prompt text, token text or tensor value is ever printed or logged here.
#ifndef NEXUS_SPLIT_H
#define NEXUS_SPLIT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#  define NEXUS_SPLIT_API __declspec(dllexport)
#else
#  define NEXUS_SPLIT_API __attribute__((visibility("default")))
#endif

typedef struct nexus_split_handle nexus_split_handle;

// Load a model range. layer_end == 0 means "up to the last layer".
// Returns NULL on failure and writes a plain sentence into err.
NEXUS_SPLIT_API nexus_split_handle * nexus_split_load(
    const char * path,
    int32_t layer_start,
    int32_t layer_end,
    int32_t n_ctx,
    int32_t n_threads,
    char * err,
    size_t err_cap);

NEXUS_SPLIT_API void nexus_split_free(nexus_split_handle * h);

// Clear the KV cache and forget any captured hidden state.
NEXUS_SPLIT_API int32_t nexus_split_reset(nexus_split_handle * h);

// Model facts for identity and shape checks.
NEXUS_SPLIT_API int32_t nexus_split_model_layers(nexus_split_handle * h);
NEXUS_SPLIT_API int32_t nexus_split_model_layer_start(nexus_split_handle * h);
NEXUS_SPLIT_API int32_t nexus_split_model_hidden(nexus_split_handle * h);
NEXUS_SPLIT_API int32_t nexus_split_model_vocab(nexus_split_handle * h);
NEXUS_SPLIT_API int32_t nexus_split_model_eos(nexus_split_handle * h);
NEXUS_SPLIT_API uint64_t nexus_split_model_bytes(nexus_split_handle * h);
// Estimated KV cache bytes for this stage's layers at the loaded context size.
NEXUS_SPLIT_API uint64_t nexus_split_kv_bytes(nexus_split_handle * h);

// Apply the model's chat template to one user message and tokenize it.
// Returns the token count, or a negative value on failure.
NEXUS_SPLIT_API int32_t nexus_split_tokenize(
    nexus_split_handle * h,
    const char * user_text,
    int32_t * out_tokens,
    int32_t max_tokens,
    char * err,
    size_t err_cap);

// Detokenize token ids into UTF-8 text (no special tokens). Returns bytes
// written (without a terminator) or a negative value on failure.
NEXUS_SPLIT_API int32_t nexus_split_detokenize(
    nexus_split_handle * h,
    const int32_t * tokens,
    int32_t n_tokens,
    char * out_text,
    int32_t out_cap);

// Prefix (embedding + first layers): prompt tokens -> hidden rows [n, hidden].
// Returns the number of rows, or a negative value on failure.
NEXUS_SPLIT_API int32_t nexus_split_prefix_prefill(
    nexus_split_handle * h,
    const int32_t * tokens,
    int32_t n_tokens,
    float * out_hidden,
    int32_t out_cap_rows,
    char * err,
    size_t err_cap);

// Prefix: one new token at position pos -> one hidden row.
NEXUS_SPLIT_API int32_t nexus_split_prefix_step(
    nexus_split_handle * h,
    int32_t token,
    int32_t pos,
    float * out_hidden,
    int32_t out_cap_rows,
    char * err,
    size_t err_cap);

// Suffix (remaining layers + norm + head): hidden rows -> one greedy token.
NEXUS_SPLIT_API int32_t nexus_split_suffix_prefill(
    nexus_split_handle * h,
    const float * hidden_rows,
    int32_t n_rows,
    int32_t * out_token,
    char * err,
    size_t err_cap);

// Suffix: one hidden row at position pos -> one greedy token.
NEXUS_SPLIT_API int32_t nexus_split_suffix_step(
    nexus_split_handle * h,
    const float * hidden,
    int32_t pos,
    int32_t * out_token,
    char * err,
    size_t err_cap);

// Full model on one device (PC-alone baseline): tokens -> one greedy token.
NEXUS_SPLIT_API int32_t nexus_split_full_prefill(
    nexus_split_handle * h,
    const int32_t * tokens,
    int32_t n_tokens,
    int32_t * out_token,
    char * err,
    size_t err_cap);

NEXUS_SPLIT_API int32_t nexus_split_full_step(
    nexus_split_handle * h,
    int32_t token,
    int32_t pos,
    int32_t * out_token,
    char * err,
    size_t err_cap);

#ifdef __cplusplus
}
#endif

#endif
