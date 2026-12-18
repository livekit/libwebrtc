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

#import "RTCFrameTransformer.h"

#include "api/frame_transformer_interface.h"
#include "api/scoped_refptr.h"

NS_ASSUME_NONNULL_BEGIN

// Adopted by this framework's transformers. Public headers can't hold C++
// types, so the native transformer is only reachable through this protocol.
// clang-format off
@protocol RTC_OBJC_TYPE(RTCNativeFrameTransformer) <RTC_OBJC_TYPE(RTCFrameTransformer)>

@property(nonatomic, readonly)
    webrtc::scoped_refptr<webrtc::FrameTransformerInterface> nativeFrameTransformer;

@end
// clang-format on

NS_ASSUME_NONNULL_END

namespace webrtc {

// The native transformer behind `transformer`, or null if it isn't one of this
// framework's types.
inline scoped_refptr<FrameTransformerInterface> NativeFrameTransformerFor(
    id<RTC_OBJC_TYPE(RTCFrameTransformer)> _Nullable transformer) {
  if (![transformer conformsToProtocol:@protocol(RTC_OBJC_TYPE(
                                           RTCNativeFrameTransformer))]) {
    return nullptr;
  }
  return [(id<RTC_OBJC_TYPE(RTCNativeFrameTransformer)>)
          transformer nativeFrameTransformer];
}

}  // namespace webrtc
