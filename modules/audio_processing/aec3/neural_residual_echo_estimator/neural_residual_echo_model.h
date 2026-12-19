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

#ifndef MODULES_AUDIO_PROCESSING_AEC3_NEURAL_RESIDUAL_ECHO_ESTIMATOR_NEURAL_RESIDUAL_ECHO_MODEL_H_
#define MODULES_AUDIO_PROCESSING_AEC3_NEURAL_RESIDUAL_ECHO_ESTIMATOR_NEURAL_RESIDUAL_ECHO_MODEL_H_

#include <cstdint>
#include <memory>
#include <vector>

#include "absl/base/nullability.h"
#include "api/audio/neural_residual_echo_estimator.h"
#include "api/ref_count.h"
#include "api/scoped_refptr.h"
#include "rtc_base/system/rtc_export.h"

namespace webrtc {

// A neural residual echo estimation model, loaded from a TFLite flatbuffer
// held in memory. A model is immutable once created and can be shared, for
// example by several audio processing modules.
//
// Estimators created from a model keep the model alive, so callers can drop
// their reference once the estimator has been handed to an audio processing
// module.
class RTC_EXPORT NeuralResidualEchoModel : public RefCountInterface {
 public:
  // Verifies the flatbuffer structure of `model_data` before using it and takes
  // ownership of it. Returns nullptr if it is not a valid TFLite model.
  static absl_nullable scoped_refptr<NeuralResidualEchoModel> Create(
      std::vector<uint8_t> model_data);

  // Creates an estimator that runs this model, to be passed to
  // BuiltinAudioProcessingBuilder::SetNeuralResidualEchoEstimator(). Each
  // audio processing module needs its own estimator. Returns nullptr if the
  // model can't be run, for example when it uses an operator this build does
  // not register or lacks the expected metadata.
  virtual absl_nullable std::unique_ptr<NeuralResidualEchoEstimator>
  CreateEstimator() const = 0;

 protected:
  ~NeuralResidualEchoModel() override = default;
};

}  // namespace webrtc

#endif  // MODULES_AUDIO_PROCESSING_AEC3_NEURAL_RESIDUAL_ECHO_ESTIMATOR_NEURAL_RESIDUAL_ECHO_MODEL_H_
