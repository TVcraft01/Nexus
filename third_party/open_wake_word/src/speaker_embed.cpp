// On-device speaker embedding for the Nexus voice check.
//
// Runs a small ONNX speaker model (TitaNet-S, tuned for short speech) on
// 16 kHz mono PCM. The model takes a float32 waveform [1, samples] and returns
// one embedding [1, 192]. Nothing leaves the phone: the audio is passed in
// memory and the caller keeps only the embedding (or a comparison result).
//
// Uses the same ONNX Runtime library as the wake word engine. All calls are
// serialised with a mutex; oww_spk_embed is called from the Dart isolate.
#include "open_wake_word.h"

#include <cstring>
#include <mutex>
#include <string>

#include <onnxruntime_cxx_api.h>

namespace {

std::mutex g_spkMutex;
Ort::Env* g_spkEnv = nullptr;
Ort::Session* g_spkSession = nullptr;
std::string g_spkInputName;
std::string g_spkOutputName;
int g_spkDim = 0;

// The TitaNet-S graph is validated for 0.25 s to 10 s at 16 kHz.
const int kMinSamples = 4000;
const int kMaxSamples = 160000;

void releaseLocked() {
  if (g_spkSession) {
    delete g_spkSession;
    g_spkSession = nullptr;
  }
  if (g_spkEnv) {
    delete g_spkEnv;
    g_spkEnv = nullptr;
  }
  g_spkInputName.clear();
  g_spkOutputName.clear();
  g_spkDim = 0;
}

} // namespace

extern "C" {

int oww_spk_init(const char* model_path) {
  std::lock_guard<std::mutex> lock(g_spkMutex);
  releaseLocked();
  if (!model_path) return -1;

  try {
    g_spkEnv = new Ort::Env(ORT_LOGGING_LEVEL_WARNING, "nexusSpeaker");
    g_spkEnv->DisableTelemetryEvents();

    Ort::SessionOptions options;
    options.SetIntraOpNumThreads(1);
    options.SetInterOpNumThreads(1);
    options.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_ALL);

    g_spkSession = new Ort::Session(*g_spkEnv, model_path, options);

    if (g_spkSession->GetInputCount() < 1 || g_spkSession->GetOutputCount() < 1) {
      releaseLocked();
      return -2;
    }

    Ort::AllocatorWithDefaultOptions allocator;
    auto inputName = g_spkSession->GetInputNameAllocated(0, allocator);
    auto outputName = g_spkSession->GetOutputNameAllocated(0, allocator);
    g_spkInputName = inputName.get();
    g_spkOutputName = outputName.get();

    auto outInfo = g_spkSession->GetOutputTypeInfo(0).GetTensorTypeAndShapeInfo();
    auto outShape = outInfo.GetShape();
    int64_t dim = 0;
    for (int64_t d : outShape) {
      if (d > 0) dim = d;
    }
    if (dim <= 0) dim = 192;
    g_spkDim = static_cast<int>(dim);
    return 0;
  } catch (...) {
    releaseLocked();
    return -3;
  }
}

int oww_spk_dim() {
  std::lock_guard<std::mutex> lock(g_spkMutex);
  return g_spkDim;
}

// Compute one embedding for mono 16 kHz float32 samples in [-1, 1].
// `out` must hold space for oww_spk_dim() floats. The vector is NOT L2
// normalized here; the Dart side normalizes it.
int oww_spk_embed(const float* samples, int length, float* out, int out_len) {
  std::lock_guard<std::mutex> lock(g_spkMutex);
  if (!g_spkSession || !samples || !out) return -1;
  if (length < kMinSamples || length > kMaxSamples) return -2;
  if (out_len < g_spkDim) return -3;

  try {
    Ort::MemoryInfo memoryInfo = Ort::MemoryInfo::CreateCpu(
        OrtAllocatorType::OrtArenaAllocator, OrtMemType::OrtMemTypeDefault);
    int64_t shape[2] = {1, static_cast<int64_t>(length)};
    Ort::Value input = Ort::Value::CreateTensor<float>(
        memoryInfo, const_cast<float*>(samples), static_cast<size_t>(length),
        shape, 2);

    const char* inputNames[] = {g_spkInputName.c_str()};
    const char* outputNames[] = {g_spkOutputName.c_str()};
    auto outputs = g_spkSession->Run(
        Ort::RunOptions{nullptr}, inputNames, &input, 1, outputNames, 1);

    if (outputs.empty()) return -4;
    const auto& output = outputs.front();
    auto info = output.GetTensorTypeAndShapeInfo();
    size_t count = info.GetElementCount();
    if (static_cast<int>(count) != g_spkDim) return -5;

    std::memcpy(out, output.GetTensorData<float>(), count * sizeof(float));
    return 0;
  } catch (...) {
    return -6;
  }
}

int oww_spk_release() {
  std::lock_guard<std::mutex> lock(g_spkMutex);
  releaseLocked();
  return 0;
}

} // extern "C"
