/*
 * Copyright 2026 LiveKit, Inc.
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

#import "RTCFrameTransformer.h"
#import "sdk/objc/base/RTCMacros.h"

NS_ASSUME_NONNULL_BEGIN

/**
 * Runs every frame through two transformers in the order given. It doesn't
 * know what its stages are, so the caller sets the order: with end-to-end
 * encryption, the cryptor and then the metadata transformer on send, and the
 * reverse on receive. A chain is itself a transformer, so chains can nest.
 */
RTC_OBJC_EXPORT
@interface RTC_OBJC_TYPE (RTCFrameTransformerChain) : NSObject <RTC_OBJC_TYPE(RTCFrameTransformer)>

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

/**
 * Returns nil if either stage isn't one of this framework's transformers, or
 * if a transformer would appear in the chain more than once, at any depth. A
 * transformer has one output, so a second appearance would loop frames.
 */
- (nullable instancetype)
    initWithFirst:(id<RTC_OBJC_TYPE(RTCFrameTransformer)>)first
           second:(id<RTC_OBJC_TYPE(RTCFrameTransformer)>)second
    NS_DESIGNATED_INITIALIZER;

@end

NS_ASSUME_NONNULL_END
