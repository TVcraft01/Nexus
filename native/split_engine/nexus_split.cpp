// Real-model split helper over llama.cpp with a layer range.
//
// The prefix handle loads the embedding and the first layers and captures the
// post-block hidden state after its last layer through llama.cpp's graph
// callback. The suffix handle loads the rest of the layers and the output
// head, takes hidden rows through the embedding input of llama_batch_ext, and
// returns one greedy token. Nothing here logs prompt text or tensor values.
#include "nexus_split.h"

#include "llama.h"
#include "ggml-backend.h"
#include "gguf.h"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <limits>
#include <mutex>
#include <string>
#include <vector>

namespace {

std::once_flag g_backend_once;
std::mutex g_error_mutex;
std::string g_last_log;

void silent_log(ggml_log_level level, const char * text, void * /*user*/) {
    if (level == GGML_LOG_LEVEL_ERROR || level == GGML_LOG_LEVEL_WARN) {
        std::lock_guard<std::mutex> lock(g_error_mutex);
        if (text != nullptr) {
            g_last_log = text;
            if (g_last_log.size() > 400) g_last_log.resize(400);
        }
    }
}

void set_error(char * err, size_t cap, const std::string & msg) {
    if (err == nullptr || cap == 0) return;
    const size_t n = std::min(cap - 1, msg.size());
    std::memcpy(err, msg.data(), n);
    err[n] = '\0';
}

void set_error_from_last_log(char * err, size_t cap, const char * fallback) {
    std::string msg;
    {
        std::lock_guard<std::mutex> lock(g_error_mutex);
        msg = g_last_log;
        g_last_log.clear();
    }
    // Only the first line: llama.cpp logs can be long.
    const size_t nl = msg.find('\n');
    if (nl != std::string::npos) msg.resize(nl);
    if (msg.size() > 220) msg.resize(220);
    if (msg.empty()) msg = fallback;
    set_error(err, cap, msg);
}

struct HiddenCapture {
    std::string name;
    bool wanted = false;
    bool ok = true;
    std::vector<float> rows; // n_rows * n_embd
};

bool capture_cb(struct ggml_tensor * t, bool ask, void * user_data) {
    HiddenCapture * cap = static_cast<HiddenCapture *>(user_data);
    if (cap == nullptr || t == nullptr) return false;
    const bool want = (cap->name == ggml_get_name(t));
    if (ask) {
        cap->wanted = want;
        return want;
    }
    if (!want) return true;
    if (t->type != GGML_TYPE_F32 || !ggml_is_contiguous(t)) {
        cap->ok = false;
        return false;
    }
    const size_t n0 = cap->rows.size();
    const size_t n = ggml_nelements(t);
    cap->rows.resize(n0 + n);
    ggml_backend_tensor_get(t, cap->rows.data() + n0, 0, ggml_nbytes(t));
    return true;
}

int32_t greedy(const float * logits, int32_t n_vocab) {
    int32_t best = 0;
    float best_v = -std::numeric_limits<float>::infinity();
    for (int32_t i = 0; i < n_vocab; ++i) {
        const float v = logits[i];
        if (v > best_v) {
            best_v = v;
            best = i;
        }
    }
    return best;
}

} // namespace

struct nexus_split_handle {
    llama_model * model = nullptr;
    llama_context * ctx = nullptr;
    int32_t layer_start = 0;
    int32_t layer_end = 0;
    int32_t layers = 0;
    int32_t hidden = 0;
    int32_t vocab = 0;
    int32_t eos = 0;
    int32_t n_ctx = 512;
    int32_t n_threads = 4;
    bool prefix = false;
    uint64_t weight_bytes = 0;
    uint64_t kv_bytes = 0;
    HiddenCapture capture;

    ~nexus_split_handle() {
        if (ctx != nullptr) llama_free(ctx);
        if (model != nullptr) llama_model_free(model);
    }
};

namespace {

void ensure_backend() {
    std::call_once(g_backend_once, []() {
        llama_log_set(silent_log, nullptr);
        llama_backend_init();
    });
}

int32_t sample_from_ctx(nexus_split_handle * h, int32_t idx, int32_t * out_token, char * err, size_t err_cap) {
    const float * logits = llama_get_logits_ith(h->ctx, idx);
    if (logits == nullptr) {
        set_error(err, err_cap, "The model did not return a token.");
        return -1;
    }
    const int32_t token = greedy(logits, h->vocab);
    if (out_token != nullptr) *out_token = token;
    return 0;
}

int32_t add_token_batch(nexus_split_handle * h, const int32_t * tokens, int32_t n, bool all_outputs) {
    llama_batch_ext * batch = llama_batch_ext_init(h->ctx);
    if (batch == nullptr) return -1;
    int32_t status = 0;
    for (int32_t i = 0; i < n; ++i) {
        const int32_t idx = llama_batch_ext_add_token(batch, 0, tokens[i]);
        if (idx < 0) { status = -1; break; }
        const llama_pos pos[4] = { i, 0, 0, 0 };
        llama_batch_ext_set_pos(batch, idx, pos);
        if (all_outputs || i == n - 1) {
            llama_batch_ext_set_output_logits(batch, idx, true);
        }
    }
    if (status == 0) {
        const int32_t rc = llama_process(h->ctx, LLAMA_PROCESS_TYPE_DECODE, batch);
        if (rc != 0) status = -2;
    }
    llama_batch_ext_free(batch);
    return status;
}

int32_t add_hidden_batch(nexus_split_handle * h, const float * rows, int32_t n, int32_t pos0) {
    llama_batch_ext * batch = llama_batch_ext_init(h->ctx);
    if (batch == nullptr) return -1;
    int32_t status = 0;
    for (int32_t i = 0; i < n; ++i) {
        const llama_embd embd = { rows + static_cast<size_t>(i) * h->hidden, 1, static_cast<size_t>(h->hidden) };
        const int32_t idx = llama_batch_ext_add_embd(batch, 0, embd);
        if (idx < 0) { status = -1; break; }
        const llama_pos pos[4] = { pos0 + i, 0, 0, 0 };
        llama_batch_ext_set_pos(batch, idx, pos);
        if (i == n - 1) {
            llama_batch_ext_set_output_logits(batch, idx, true);
        }
    }
    if (status == 0) {
        const int32_t rc = llama_process(h->ctx, LLAMA_PROCESS_TYPE_DECODE, batch);
        if (rc != 0) status = -2;
    }
    llama_batch_ext_free(batch);
    return status;
}


struct RangeBytes {
    uint64_t weights = 0;
    uint64_t kv = 0;
};

RangeBytes compute_range_bytes(const char * path, int32_t start, int32_t end, int32_t total_layers, int32_t n_ctx) {
    RangeBytes out;
    if (path == nullptr || path[0] == '\0' || total_layers <= 0) return out;
    gguf_init_params gp{};
    gp.no_alloc = true;
    gp.ctx = nullptr;
    gguf_context * g = gguf_init_from_file(path, gp);
    if (g == nullptr) return out;
    const int64_t n = gguf_get_n_tensors(g);
    bool has_output = false;
    int64_t ne_k = 0;
    int64_t ne_v = 0;
    for (int64_t i = 0; i < n; ++i) {
        const char * name = gguf_get_tensor_name(g, i);
        if (name == nullptr) continue;
        if (std::strcmp(name, "output.weight") == 0) has_output = true;
        if (std::strcmp(name, "blk.0.attn_k.weight") == 0) ne_k = gguf_get_tensor_ne(g, i)[1];
        if (std::strcmp(name, "blk.0.attn_v.weight") == 0) ne_v = gguf_get_tensor_ne(g, i)[1];
    }
    const bool full = start == 0 && end == 0;
    const bool prefix = start == 0 && end > 0;
    for (int64_t i = 0; i < n; ++i) {
        const char * name = gguf_get_tensor_name(g, i);
        if (name == nullptr) continue;
        const uint64_t size = gguf_get_tensor_size(g, i);
        bool include = false;
        int layer = -1;
        if (std::sscanf(name, "blk.%d.", &layer) == 1) {
            include = full || (layer >= start && (end == 0 || layer < end));
        } else if (std::strcmp(name, "token_embd.weight") == 0) {
            // Prefix loads it for embedding; suffix loads it as the tied output head.
            include = full || prefix || !has_output;
        } else if (std::strcmp(name, "output_norm.weight") == 0 ||
                   std::strcmp(name, "output.weight") == 0) {
            include = full || !prefix;
        } else {
            include = full;
        }
        if (include) out.weights += size;
    }
    gguf_free(g);
    const int32_t owned = full
        ? total_layers
        : (end == 0 ? total_layers - start : end - start);
    if (ne_k > 0 && ne_v > 0) {
        // fp16 K and V: (ne_k + ne_v) values * 2 bytes per token per layer.
        out.kv = static_cast<uint64_t>(n_ctx) * owned * static_cast<uint64_t>(ne_k + ne_v) * 2;
    }
    return out;
}

} // namespace

extern "C" {

NEXUS_SPLIT_API nexus_split_handle * nexus_split_load(
        const char * path,
        int32_t layer_start,
        int32_t layer_end,
        int32_t n_ctx,
        int32_t n_threads,
        char * err,
        size_t err_cap) {
    if (path == nullptr || path[0] == '\0') {
        set_error(err, err_cap, "No model file is set.");
        return nullptr;
    }
    if (layer_start < 0 || layer_end < 0 || (layer_end != 0 && layer_end <= layer_start)) {
        set_error(err, err_cap, "The layer cut is not valid.");
        return nullptr;
    }
    ensure_backend();

    auto * h = new nexus_split_handle();
    h->layer_start = layer_start;
    h->layer_end = layer_end;
    h->n_ctx = n_ctx > 0 ? n_ctx : 512;
    h->n_threads = n_threads > 0 ? n_threads : 4;
    h->prefix = (layer_start == 0 && layer_end > 0);

    llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = 0;
    mp.layer_start = layer_start;
    mp.layer_end = layer_end;
    mp.progress_callback = nullptr;
    h->model = llama_model_load_from_file(path, mp);
    if (h->model == nullptr) {
        set_error_from_last_log(err, err_cap, "The model file could not be loaded.");
        delete h;
        return nullptr;
    }
    h->layers = llama_model_n_layer(h->model);
    h->hidden = llama_model_n_embd_inp(h->model);
    h->vocab = llama_vocab_n_tokens(llama_model_get_vocab(h->model));
    h->eos = llama_vocab_eos(llama_model_get_vocab(h->model));
    if (h->hidden <= 0 || h->vocab <= 0) {
        set_error(err, err_cap, "The model file is not a supported GGUF model.");
        delete h;
        return nullptr;
    }
    if (h->prefix) {
        h->capture.name = "l_out-" + std::to_string(h->layer_end - 1);
    }

    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = static_cast<uint32_t>(std::min(h->n_ctx, 4096));
    cp.n_batch = 64;
    cp.n_ubatch = 64;
    cp.n_seq_max = 1;
    cp.n_threads = h->n_threads;
    cp.n_threads_batch = h->n_threads;
    cp.offload_kqv = false;
    cp.no_perf = true;
    if (h->prefix) {
        cp.cb_eval = capture_cb;
        cp.cb_eval_user_data = &h->capture;
    }
    h->ctx = llama_init_from_model(h->model, cp);
    if (h->ctx == nullptr) {
        set_error_from_last_log(err, err_cap, "The model context could not be created.");
        delete h;
        return nullptr;
    }
    const RangeBytes rb = compute_range_bytes(path, layer_start, layer_end, h->layers, h->n_ctx);
    h->weight_bytes = rb.weights;
    h->kv_bytes = rb.kv;
    return h;
}

NEXUS_SPLIT_API void nexus_split_free(nexus_split_handle * h) {
    delete h;
}

NEXUS_SPLIT_API int32_t nexus_split_reset(nexus_split_handle * h) {
    if (h == nullptr || h->ctx == nullptr) return -1;
    llama_memory_clear(llama_get_memory(h->ctx), true);
    h->capture.rows.clear();
    h->capture.ok = true;
    return 0;
}

NEXUS_SPLIT_API int32_t nexus_split_model_layers(nexus_split_handle * h) {
    return h != nullptr ? h->layers : 0;
}

NEXUS_SPLIT_API int32_t nexus_split_model_layer_start(nexus_split_handle * h) {
    return h != nullptr ? h->layer_start : 0;
}

NEXUS_SPLIT_API int32_t nexus_split_model_hidden(nexus_split_handle * h) {
    return h != nullptr ? h->hidden : 0;
}

NEXUS_SPLIT_API int32_t nexus_split_model_vocab(nexus_split_handle * h) {
    return h != nullptr ? h->vocab : 0;
}

NEXUS_SPLIT_API int32_t nexus_split_model_eos(nexus_split_handle * h) {
    return h != nullptr ? h->eos : 0;
}

NEXUS_SPLIT_API uint64_t nexus_split_model_bytes(nexus_split_handle * h) {
    return h != nullptr ? h->weight_bytes : 0;
}

NEXUS_SPLIT_API uint64_t nexus_split_kv_bytes(nexus_split_handle * h) {
    return h != nullptr ? h->kv_bytes : 0;
}

NEXUS_SPLIT_API int32_t nexus_split_tokenize(
        nexus_split_handle * h,
        const char * user_text,
        int32_t * out_tokens,
        int32_t max_tokens,
        char * err,
        size_t err_cap) {
    if (h == nullptr || h->model == nullptr || user_text == nullptr || out_tokens == nullptr) {
        set_error(err, err_cap, "The tokenizer is not ready.");
        return -1;
    }
    try {
        // Apply the model's chat template for one user message. Llama 3.x
        // uses the header markers; this matches llama.cpp's built-in Llama 3
        // template for add_generation_prompt=true. Formatting here avoids
        // llama_chat_apply_template's internal map-lookup exception, which
        // Flutter's bundled unwinder can turn into a fatal abort.
        const char * tmpl_raw = llama_model_chat_template(h->model, nullptr);
        const std::string tmpl_str = tmpl_raw != nullptr ? tmpl_raw : "";
        std::string text = user_text;
        const size_t first = text.find_first_not_of(" \t\r\n");
        const size_t last = text.find_last_not_of(" \t\r\n");
        if (first != std::string::npos && last != std::string::npos) {
            text = text.substr(first, last - first + 1);
        } else {
            text.clear();
        }
        std::string formatted;
        if (tmpl_str.find("Cutting Knowledge Date") != std::string::npos &&
            tmpl_str.find("Today Date:") != std::string::npos) {
            // Exact one-user-message rendering of the Llama 3.2 1B Instruct
            // chat template: bos_token, fixed system block (no tools,
            // date_string default), user turn trimmed, assistant header.
            formatted =
                "<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\n"
                "Cutting Knowledge Date: December 2023\n"
                "Today Date: 26 Jul 2024\n\n"
                "<|eot_id|><|start_header_id|>user<|end_header_id|>\n\n" +
                text +
                "<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n";
        } else if (tmpl_str.find("<|start_header_id|>") != std::string::npos &&
                   tmpl_str.find("<|eot_id|>") != std::string::npos) {
            formatted = "<|begin_of_text|><|start_header_id|>user<|end_header_id|>\n\n" +
                        text +
                        "<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n";
        } else if (tmpl_str.find("[INST]") != std::string::npos) {
            formatted = "[INST] " + text + " [/INST]";
        } else {
            formatted = text;
        }
        const llama_vocab * vocab = llama_model_get_vocab(h->model);
        std::vector<llama_token> ids(static_cast<size_t>(max_tokens));
        // The chat template already carries the special start token.
        int32_t n = llama_tokenize(vocab, formatted.data(), static_cast<int32_t>(formatted.size()),
                                   ids.data(), max_tokens, false, true);
        if (n < 0) {
            set_error(err, err_cap, "The prompt is too long for the model context.");
            return -1;
        }
        for (int32_t i = 0; i < n; ++i) out_tokens[i] = ids[static_cast<size_t>(i)];
        return n;
    } catch (const std::exception & e) {
        set_error(err, err_cap, e.what());
        return -1;
    } catch (...) {
        set_error(err, err_cap, "The tokenizer stopped.");
        return -1;
    }
}

NEXUS_SPLIT_API int32_t nexus_split_detokenize(
        nexus_split_handle * h,
        const int32_t * tokens,
        int32_t n_tokens,
        char * out_text,
        int32_t out_cap) {
    if (h == nullptr || h->model == nullptr || out_text == nullptr || out_cap <= 0) return -1;
    const llama_vocab * vocab = llama_model_get_vocab(h->model);
    std::vector<llama_token> ids(static_cast<size_t>(n_tokens));
    for (int32_t i = 0; i < n_tokens; ++i) ids[static_cast<size_t>(i)] = tokens[i];
    const int32_t n = llama_detokenize(vocab, ids.data(), n_tokens, out_text, out_cap, true, false);
    if (n < 0) return -1;
    return n < out_cap ? n : out_cap - 1;
}

NEXUS_SPLIT_API int32_t nexus_split_prefix_prefill(
        nexus_split_handle * h,
        const int32_t * tokens,
        int32_t n_tokens,
        float * out_hidden,
        int32_t out_cap_rows,
        char * err,
        size_t err_cap) {
    if (h == nullptr || !h->prefix || tokens == nullptr || out_hidden == nullptr) {
        set_error(err, err_cap, "The prefix stage is not ready.");
        return -1;
    }
    if (n_tokens <= 0 || n_tokens > out_cap_rows || n_tokens > h->n_ctx) {
        set_error(err, err_cap, "The prompt is too long for the model context.");
        return -1;
    }
    h->capture.rows.clear();
    h->capture.ok = true;
    const int32_t rc = add_token_batch(h, tokens, n_tokens, true);
    if (rc != 0 || !h->capture.ok || h->capture.rows.size() != static_cast<size_t>(n_tokens) * h->hidden) {
        set_error_from_last_log(err, err_cap, "The prefix stage could not run the prompt.");
        return -1;
    }
    std::memcpy(out_hidden, h->capture.rows.data(), h->capture.rows.size() * sizeof(float));
    h->capture.rows.clear();
    return n_tokens;
}

NEXUS_SPLIT_API int32_t nexus_split_prefix_step(
        nexus_split_handle * h,
        int32_t token,
        int32_t pos,
        float * out_hidden,
        int32_t out_cap_rows,
        char * err,
        size_t err_cap) {
    if (h == nullptr || !h->prefix || out_hidden == nullptr || out_cap_rows < 1) {
        set_error(err, err_cap, "The prefix stage is not ready.");
        return -1;
    }
    h->capture.rows.clear();
    h->capture.ok = true;
    llama_batch_ext * batch = llama_batch_ext_init(h->ctx);
    if (batch == nullptr) {
        set_error(err, err_cap, "The prefix stage could not start a batch.");
        return -1;
    }
    const int32_t idx = llama_batch_ext_add_token(batch, 0, token);
    if (idx < 0) {
        llama_batch_ext_free(batch);
        set_error(err, err_cap, "The prefix stage refused the token.");
        return -1;
    }
    const llama_pos p[4] = { pos, 0, 0, 0 };
    llama_batch_ext_set_pos(batch, idx, p);
    llama_batch_ext_set_output_logits(batch, idx, true);
    const int32_t rc = llama_process(h->ctx, LLAMA_PROCESS_TYPE_DECODE, batch);
    llama_batch_ext_free(batch);
    if (rc != 0 || !h->capture.ok || h->capture.rows.size() != static_cast<size_t>(h->hidden)) {
        set_error_from_last_log(err, err_cap, "The prefix stage could not run a token.");
        return -1;
    }
    std::memcpy(out_hidden, h->capture.rows.data(), h->capture.rows.size() * sizeof(float));
    h->capture.rows.clear();
    return 1;
}

NEXUS_SPLIT_API int32_t nexus_split_suffix_prefill(
        nexus_split_handle * h,
        const float * hidden_rows,
        int32_t n_rows,
        int32_t * out_token,
        char * err,
        size_t err_cap) {
    if (h == nullptr || h->prefix || hidden_rows == nullptr || out_token == nullptr) {
        set_error(err, err_cap, "The PC stage is not ready.");
        return -1;
    }
    if (n_rows <= 0 || n_rows > h->n_ctx) {
        set_error(err, err_cap, "The prompt is too long for the model context.");
        return -1;
    }
    const int32_t rc = add_hidden_batch(h, hidden_rows, n_rows, 0);
    if (rc != 0) {
        set_error_from_last_log(err, err_cap, "The PC stage could not run the prompt.");
        return -1;
    }
    if (sample_from_ctx(h, n_rows - 1, out_token, err, err_cap) != 0) return -1;
    return 0;
}

NEXUS_SPLIT_API int32_t nexus_split_suffix_step(
        nexus_split_handle * h,
        const float * hidden,
        int32_t pos,
        int32_t * out_token,
        char * err,
        size_t err_cap) {
    if (h == nullptr || h->prefix || hidden == nullptr || out_token == nullptr) {
        set_error(err, err_cap, "The PC stage is not ready.");
        return -1;
    }
    const int32_t rc = add_hidden_batch(h, hidden, 1, pos);
    if (rc != 0) {
        set_error_from_last_log(err, err_cap, "The PC stage could not run a token.");
        return -1;
    }
    if (sample_from_ctx(h, 0, out_token, err, err_cap) != 0) return -1;
    return 0;
}

NEXUS_SPLIT_API int32_t nexus_split_full_prefill(
        nexus_split_handle * h,
        const int32_t * tokens,
        int32_t n_tokens,
        int32_t * out_token,
        char * err,
        size_t err_cap) {
    if (h == nullptr || h->prefix || tokens == nullptr || out_token == nullptr) {
        set_error(err, err_cap, "The model is not ready.");
        return -1;
    }
    if (n_tokens <= 0 || n_tokens > h->n_ctx) {
        set_error(err, err_cap, "The prompt is too long for the model context.");
        return -1;
    }
    const int32_t rc = add_token_batch(h, tokens, n_tokens, false);
    if (rc != 0) {
        set_error_from_last_log(err, err_cap, "The model could not run the prompt.");
        return -1;
    }
    if (sample_from_ctx(h, n_tokens - 1, out_token, err, err_cap) != 0) return -1;
    return 0;
}

NEXUS_SPLIT_API int32_t nexus_split_full_step(
        nexus_split_handle * h,
        int32_t token,
        int32_t pos,
        int32_t * out_token,
        char * err,
        size_t err_cap) {
    if (h == nullptr || h->prefix || out_token == nullptr) {
        set_error(err, err_cap, "The model is not ready.");
        return -1;
    }
    llama_batch_ext * batch = llama_batch_ext_init(h->ctx);
    if (batch == nullptr) {
        set_error(err, err_cap, "The model could not start a batch.");
        return -1;
    }
    const int32_t idx = llama_batch_ext_add_token(batch, 0, token);
    if (idx < 0) {
        llama_batch_ext_free(batch);
        set_error(err, err_cap, "The model refused the token.");
        return -1;
    }
    const llama_pos p[4] = { pos, 0, 0, 0 };
    llama_batch_ext_set_pos(batch, idx, p);
    llama_batch_ext_set_output_logits(batch, idx, true);
    const int32_t rc = llama_process(h->ctx, LLAMA_PROCESS_TYPE_DECODE, batch);
    llama_batch_ext_free(batch);
    if (rc != 0) {
        set_error_from_last_log(err, err_cap, "The model could not run a token.");
        return -1;
    }
    if (sample_from_ctx(h, idx, out_token, err, err_cap) != 0) return -1;
    return 0;
}

} // extern "C"
