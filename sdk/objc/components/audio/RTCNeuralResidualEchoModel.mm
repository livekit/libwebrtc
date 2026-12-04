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

#import "RTCNeuralResidualEchoModel+Private.h"

#import "base/RTCLogging.h"

#if defined(WEBRTC_USE_NEURAL_RESIDUAL_ECHO_ESTIMATOR)
#include <cstdint>
#include <utility>
#include <vector>

#include "api/scoped_refptr.h"
#include "modules/audio_processing/aec3/neural_residual_echo_estimator/neural_residual_echo_model.h"
#endif

@implementation RTC_OBJC_TYPE (RTCNeuralResidualEchoModel) {
#if defined(WEBRTC_USE_NEURAL_RESIDUAL_ECHO_ESTIMATOR)
  webrtc::scoped_refptr<webrtc::NeuralResidualEchoModel> _nativeModel;
#endif
}

+ (BOOL)isSupported {
#if defined(WEBRTC_USE_NEURAL_RESIDUAL_ECHO_ESTIMATOR)
  return YES;
#else
  return NO;
#endif
}

- (nullable instancetype)initWithData:(NSData *)data {
#if defined(WEBRTC_USE_NEURAL_RESIDUAL_ECHO_ESTIMATOR)
  const uint8_t *bytes = static_cast<const uint8_t *>(data.bytes);
  webrtc::scoped_refptr<webrtc::NeuralResidualEchoModel> nativeModel =
      webrtc::NeuralResidualEchoModel::Create(
          std::vector<uint8_t>(bytes, bytes + data.length));
  if (nativeModel == nullptr) {
    RTCLogError(@"Neural residual echo model data is not a valid model.");
    return nil;
  }
  self = [super init];
  if (self) {
    _nativeModel = std::move(nativeModel);
  }
  return self;
#else
  RTCLogWarning(
      @"This build does not include the neural residual echo estimator.");
  return nil;
#endif
}

- (std::unique_ptr<webrtc::NeuralResidualEchoEstimator>)createNativeEstimator {
#if defined(WEBRTC_USE_NEURAL_RESIDUAL_ECHO_ESTIMATOR)
  return _nativeModel->CreateEstimator();
#else
  return nullptr;
#endif
}

@end
