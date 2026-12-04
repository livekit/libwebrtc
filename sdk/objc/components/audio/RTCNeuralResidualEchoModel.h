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

#import <Foundation/Foundation.h>

#import "RTCMacros.h"

NS_ASSUME_NONNULL_BEGIN

/**
 * A model for the neural residual echo estimator. The estimator helps the
 * software echo canceller suppress echo that is left over after linear echo
 * cancellation.
 *
 * Pass a model to RTCDefaultAudioProcessingModule. It only takes effect while
 * software echo cancellation runs. It has no effect while the platform voice
 * processing path cancels echo.
 *
 * A model can be shared by several audio processing modules.
 */
RTC_OBJC_EXPORT
@interface RTC_OBJC_TYPE (RTCNeuralResidualEchoModel) : NSObject

/**
 * Whether this build includes the neural residual echo estimator. When NO,
 * the initializers return nil.
 */
@property(class, nonatomic, readonly, getter=isSupported) BOOL supported;

- (instancetype)init NS_UNAVAILABLE;

/**
 * Loads a TFLite residual echo model. Returns nil if this build doesn't
 * include the estimator or `data` is not a valid model.
 */
- (nullable instancetype)initWithData:(NSData *)data NS_DESIGNATED_INITIALIZER;

@end

NS_ASSUME_NONNULL_END
