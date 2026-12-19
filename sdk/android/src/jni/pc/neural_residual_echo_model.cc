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

#include <jni.h>

#include <cstdint>
#include <vector>

#include "sdk/android/generated_peerconnection_jni/NeuralResidualEchoModel_jni.h"
#include "sdk/android/native_api/jni/java_types.h"
#include "sdk/android/native_api/jni/scoped_java_ref.h"
#include "sdk/android/src/jni/jni_helpers.h"

#if defined(WEBRTC_USE_NEURAL_RESIDUAL_ECHO_ESTIMATOR)
#include "api/audio/neural_residual_echo_estimator.h"
#include "api/scoped_refptr.h"
#include "modules/audio_processing/aec3/neural_residual_echo_estimator/neural_residual_echo_model.h"
#endif

namespace webrtc {
namespace jni {

static jboolean JNI_NeuralResidualEchoModel_IsSupported(JNIEnv* env) {
#if defined(WEBRTC_USE_NEURAL_RESIDUAL_ECHO_ESTIMATOR)
  return true;
#else
  return false;
#endif
}

// Returns an owning pointer to a NeuralResidualEchoModel, released from Java
// with JniCommon.nativeReleaseRef(), or 0 on failure.
static jlong JNI_NeuralResidualEchoModel_Create(
    JNIEnv* env,
    const JavaParamRef<jbyteArray>& j_data) {
#if defined(WEBRTC_USE_NEURAL_RESIDUAL_ECHO_ESTIMATOR)
  std::vector<int8_t> data = JavaToNativeByteArray(env, j_data);
  scoped_refptr<NeuralResidualEchoModel> model =
      NeuralResidualEchoModel::Create(
          std::vector<uint8_t>(data.begin(), data.end()));
  return model ? jlongFromPointer(model.release()) : 0;
#else
  return 0;
#endif
}

// Returns an owning pointer to a NeuralResidualEchoEstimator, or 0 if the
// model can't be run.
static jlong JNI_NeuralResidualEchoModel_CreateEstimator(
    JNIEnv* env,
    jlong j_model_pointer) {
#if defined(WEBRTC_USE_NEURAL_RESIDUAL_ECHO_ESTIMATOR)
  const NeuralResidualEchoModel* model =
      reinterpret_cast<const NeuralResidualEchoModel*>(j_model_pointer);
  return jlongFromPointer(model->CreateEstimator().release());
#else
  return 0;
#endif
}

}  // namespace jni
}  // namespace webrtc
