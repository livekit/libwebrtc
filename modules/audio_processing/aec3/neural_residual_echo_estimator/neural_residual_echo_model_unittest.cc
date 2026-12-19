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
#include <cstddef>
#include <cstdint>
#include <fstream>
#include <iterator>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "api/audio/audio_processing.h"
#include "api/audio/builtin_audio_processing_builder.h"
#include "api/audio/neural_residual_echo_estimator.h"
#include "api/environment/environment_factory.h"
#include "api/scoped_refptr.h"
#include "rtc_base/random.h"
#include "test/gtest.h"
#include "test/testsupport/file_utils.h"

namespace webrtc {
namespace {

std::vector<uint8_t> ReadTestModel() {
  const std::string path = test::ResourcePath(
      "audio_processing/aec3/noop_ml_aec_model_for_testing", "tflite");
  std::ifstream file(path, std::ios::binary);
  return std::vector<uint8_t>(std::istreambuf_iterator<char>(file), {});
}

TEST(NeuralResidualEchoModelTest, RejectsEmptyData) {
  EXPECT_EQ(NeuralResidualEchoModel::Create({}), nullptr);
}

TEST(NeuralResidualEchoModelTest, RejectsDataThatIsNotAModel) {
  Random random(42);
  std::vector<uint8_t> data(4096);
  for (uint8_t& byte : data) {
    byte = static_cast<uint8_t>(random.Rand(255));
  }
  EXPECT_EQ(NeuralResidualEchoModel::Create(std::move(data)), nullptr);
}

TEST(NeuralResidualEchoModelTest, RejectsTruncatedModel) {
  std::vector<uint8_t> data = ReadTestModel();
  ASSERT_GT(data.size(), 64u);
  data.resize(data.size() / 2);
  EXPECT_EQ(NeuralResidualEchoModel::Create(std::move(data)), nullptr);
}

TEST(NeuralResidualEchoModelTest, CreatesOneEstimatorPerCall) {
  scoped_refptr<NeuralResidualEchoModel> model =
      NeuralResidualEchoModel::Create(ReadTestModel());
  ASSERT_NE(model, nullptr);
  std::unique_ptr<NeuralResidualEchoEstimator> first = model->CreateEstimator();
  std::unique_ptr<NeuralResidualEchoEstimator> second =
      model->CreateEstimator();
  ASSERT_NE(first, nullptr);
  ASSERT_NE(second, nullptr);
  EXPECT_NE(first.get(), second.get());
}

// The audio processing module owns the estimator. Dropping the last external
// reference to the model must not invalidate it.
TEST(NeuralResidualEchoModelTest, EstimatorKeepsModelAliveInsideApm) {
  scoped_refptr<NeuralResidualEchoModel> model =
      NeuralResidualEchoModel::Create(ReadTestModel());
  ASSERT_NE(model, nullptr);
  std::unique_ptr<NeuralResidualEchoEstimator> estimator =
      model->CreateEstimator();
  ASSERT_NE(estimator, nullptr);
  model = nullptr;

  scoped_refptr<AudioProcessing> apm =
      BuiltinAudioProcessingBuilder()
          .SetNeuralResidualEchoEstimator(std::move(estimator))
          .Build(CreateEnvironment());
  ASSERT_NE(apm, nullptr);
  AudioProcessing::Config config;
  config.echo_canceller.enabled = true;
  apm->ApplyConfig(config);

  constexpr int kSampleRateHz = 16000;
  constexpr size_t kFrameSize = kSampleRateHz / 100;
  const StreamConfig stream_config(kSampleRateHz, /*num_channels=*/1);
  std::array<float, kFrameSize> render;
  std::array<float, kFrameSize> capture;
  float* render_channels[] = {render.data()};
  float* capture_channels[] = {capture.data()};
  Random random(7);
  // Enough frames for AEC3 to converge and start using the estimator.
  for (int frame = 0; frame < 300; ++frame) {
    for (size_t i = 0; i < kFrameSize; ++i) {
      render[i] = random.Gaussian(0, 3000);
      capture[i] = 0.1f * render[i];
    }
    ASSERT_EQ(apm->ProcessReverseStream(render_channels, stream_config,
                                        stream_config, render_channels),
              AudioProcessing::kNoError);
    ASSERT_EQ(apm->ProcessStream(capture_channels, stream_config, stream_config,
                                 capture_channels),
              AudioProcessing::kNoError);
  }
}

}  // namespace
}  // namespace webrtc
