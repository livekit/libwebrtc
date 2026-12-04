/*
 * Copyright 2026 LiveKit
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include "modules/audio_processing/aec3/neural_residual_echo_estimator/neural_residual_echo_model.h"

#include <array>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <span>
#include <utility>
#include <vector>

#include "absl/base/no_destructor.h"
#include "absl/base/nullability.h"
#include "api/audio/echo_canceller3_config.h"
#include "api/audio/neural_residual_echo_estimator.h"
#include "api/audio/neural_residual_echo_estimator_creator.h"
#include "api/make_ref_counted.h"
#include "api/scoped_refptr.h"
#include "rtc_base/logging.h"
#include "third_party/tflite/src/tensorflow/lite/core/api/error_reporter.h"
#include "third_party/tflite/src/tensorflow/lite/core/kernels/builtin_op_kernels.h"
#include "third_party/tflite/src/tensorflow/lite/model_builder.h"
#include "third_party/tflite/src/tensorflow/lite/mutable_op_resolver.h"

namespace webrtc {
namespace {

namespace ops = ::tflite::ops::builtin;

// Sends TFLite messages to the WebRTC log instead of stderr. A model keeps a
// pointer to its reporter for its whole lifetime, so a single instance that is
// never destroyed is shared by all models.
class LoggingErrorReporter final : public tflite::ErrorReporter {
 public:
  int Report(const char* format, va_list args) override {
    char message[512];
    const int length = std::vsnprintf(message, sizeof(message), format, args);
    RTC_LOG(LS_WARNING) << "TFLite: " << message;
    return length;
  }
};

// Registers the operators that residual echo models are built from. Only
// these kernels get linked, which keeps the binary small compared to the
// full builtin resolver. The version ranges match the builtin resolver.
void RegisterResidualEchoModelOps(tflite::MutableOpResolver& resolver) {
  resolver.AddBuiltin(tflite::BuiltinOperator_ADD, ops::Register_ADD(),
                      /*min_version=*/1, /*max_version=*/5);
  resolver.AddBuiltin(tflite::BuiltinOperator_CONCATENATION,
                      ops::Register_CONCATENATION(), /*min_version=*/1,
                      /*max_version=*/5);
  resolver.AddBuiltin(tflite::BuiltinOperator_FULLY_CONNECTED,
                      ops::Register_FULLY_CONNECTED(), /*min_version=*/1,
                      /*max_version=*/14);
  resolver.AddBuiltin(tflite::BuiltinOperator_LOGISTIC,
                      ops::Register_LOGISTIC(), /*min_version=*/1,
                      /*max_version=*/3);
  resolver.AddBuiltin(tflite::BuiltinOperator_MAXIMUM, ops::Register_MAXIMUM(),
                      /*min_version=*/1, /*max_version=*/4);
  resolver.AddBuiltin(tflite::BuiltinOperator_MINIMUM, ops::Register_MINIMUM(),
                      /*min_version=*/1, /*max_version=*/4);
  resolver.AddBuiltin(tflite::BuiltinOperator_MUL, ops::Register_MUL(),
                      /*min_version=*/1, /*max_version=*/7);
  resolver.AddBuiltin(tflite::BuiltinOperator_RESHAPE, ops::Register_RESHAPE());
  resolver.AddBuiltin(tflite::BuiltinOperator_SLICE, ops::Register_SLICE(),
                      /*min_version=*/1, /*max_version=*/7);
  resolver.AddBuiltin(tflite::BuiltinOperator_SUB, ops::Register_SUB(),
                      /*min_version=*/1, /*max_version=*/5);
  resolver.AddBuiltin(tflite::BuiltinOperator_TANH, ops::Register_TANH(),
                      /*min_version=*/1, /*max_version=*/3);
}

// Forwards to an estimator while holding a reference to the model it reads
// from, so the model outlives the estimator.
class ModelOwningEstimator final : public NeuralResidualEchoEstimator {
 public:
  ModelOwningEstimator(scoped_refptr<const NeuralResidualEchoModel> model,
                       std::unique_ptr<NeuralResidualEchoEstimator> estimator)
      : model_(std::move(model)), estimator_(std::move(estimator)) {}

  void Estimate(const Block& render,
                std::span<const std::array<float, 64>> y,
                std::span<const std::array<float, 64>> e,
                std::span<const std::array<float, 65>> S2,
                std::span<const std::array<float, 65>> Y2,
                std::span<const std::array<float, 65>> E2,
                bool dominant_nearend,
                std::span<std::array<float, 65>> R2,
                std::span<std::array<float, 65>> R2_unbounded) override {
    estimator_->Estimate(render, y, e, S2, Y2, E2, dominant_nearend, R2,
                         R2_unbounded);
  }

  EchoCanceller3Config::Suppressor AdjustConfig(
      const EchoCanceller3Config::Suppressor& config) const override {
    return estimator_->AdjustConfig(config);
  }

  void Reset() override { estimator_->Reset(); }

 private:
  // Declared before `estimator_` so that it is destroyed after it.
  const scoped_refptr<const NeuralResidualEchoModel> model_;
  const std::unique_ptr<NeuralResidualEchoEstimator> estimator_;
};

class TfLiteNeuralResidualEchoModel : public NeuralResidualEchoModel {
 public:
  TfLiteNeuralResidualEchoModel(
      std::vector<uint8_t> model_data,
      std::unique_ptr<tflite::FlatBufferModel> flatbuffer_model)
      : model_data_(std::move(model_data)),
        flatbuffer_model_(std::move(flatbuffer_model)) {}

  absl_nullable std::unique_ptr<NeuralResidualEchoEstimator> CreateEstimator()
      const override {
    // The resolver is only used while the interpreter is built.
    tflite::MutableOpResolver resolver;
    RegisterResidualEchoModelOps(resolver);
    std::unique_ptr<NeuralResidualEchoEstimator> estimator =
        CreateNeuralResidualEchoEstimator(flatbuffer_model_.get(), &resolver);
    if (estimator == nullptr) {
      RTC_LOG(LS_ERROR) << "Unable to create a neural residual echo estimator "
                           "from the model.";
      return nullptr;
    }
    return std::make_unique<ModelOwningEstimator>(
        scoped_refptr<const NeuralResidualEchoModel>(this),
        std::move(estimator));
  }

 private:
  // `flatbuffer_model_` reads from this buffer without copying it.
  const std::vector<uint8_t> model_data_;
  const std::unique_ptr<tflite::FlatBufferModel> flatbuffer_model_;
};

}  // namespace

absl_nullable scoped_refptr<NeuralResidualEchoModel>
NeuralResidualEchoModel::Create(std::vector<uint8_t> model_data) {
  if (model_data.empty()) {
    RTC_LOG(LS_ERROR) << "Neural residual echo model data is empty.";
    return nullptr;
  }
  static absl::NoDestructor<LoggingErrorReporter> error_reporter;
  std::unique_ptr<tflite::FlatBufferModel> flatbuffer_model =
      tflite::FlatBufferModel::VerifyAndBuildFromBuffer(
          reinterpret_cast<const char*>(model_data.data()), model_data.size(),
          /*extra_verifier=*/nullptr, error_reporter.get());
  if (flatbuffer_model == nullptr) {
    RTC_LOG(LS_ERROR) << "Neural residual echo model data is not a valid "
                         "TFLite model.";
    return nullptr;
  }
  // Moving the vector keeps its heap buffer, so `flatbuffer_model` stays
  // valid.
  return make_ref_counted<TfLiteNeuralResidualEchoModel>(
      std::move(model_data), std::move(flatbuffer_model));
}

}  // namespace webrtc
