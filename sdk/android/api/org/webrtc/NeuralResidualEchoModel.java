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

package org.webrtc;

import androidx.annotation.Nullable;

/**
 * A model for the neural residual echo estimator. The estimator helps the software echo canceller
 * suppress echo that is left over after linear echo cancellation.
 *
 * <p>Pass a model to {@link ExternalAudioProcessingFactory}. It only takes effect while software
 * echo cancellation runs. It has no effect while the platform echo canceller is used.
 */
public class NeuralResidualEchoModel {
  private long nativeModel;

  private NeuralResidualEchoModel(long nativeModel) {
    this.nativeModel = nativeModel;
  }

  /**
   * Whether this build includes the neural residual echo estimator. When false, {@link
   * #create(byte[])} returns null.
   */
  public static boolean isSupported() {
    return nativeIsSupported();
  }

  /**
   * Loads a TFLite residual echo model. Returns null if this build doesn't include the estimator
   * or {@code data} is not a valid model.
   */
  @Nullable
  public static NeuralResidualEchoModel create(byte[] data) {
    if (data == null) {
      throw new IllegalArgumentException("data must not be null");
    }
    long nativeModel = nativeCreate(data);
    return nativeModel == 0 ? null : new NeuralResidualEchoModel(nativeModel);
  }

  /**
   * Releases this handle. Audio processing modules that already use the model keep it alive.
   */
  public void dispose() {
    if (nativeModel != 0) {
      JniCommon.nativeReleaseRef(nativeModel);
      nativeModel = 0;
    }
  }

  /**
   * Creates a native estimator for one audio processing module and transfers its ownership to the
   * caller. Returns 0 if the model can't be run.
   */
  long createNativeEstimator() {
    if (nativeModel == 0) {
      throw new IllegalStateException("NeuralResidualEchoModel has been disposed.");
    }
    return nativeCreateEstimator(/* modelPointer= */ nativeModel);
  }

  private static native boolean nativeIsSupported();
  private static native long nativeCreate(byte[] data);
  // Not named nativeModel, which would make the JNI generator call a method on a
  // C++ class named Model.
  private static native long nativeCreateEstimator(long modelPointer);
}
