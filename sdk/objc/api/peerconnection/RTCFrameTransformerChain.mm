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

#import "RTCFrameTransformerChain.h"

#import "RTCFrameTransformer+Private.h"

#include <algorithm>
#include <vector>

#include "api/frame_metadata/frame_metadata_transformer.h"
#include "api/make_ref_counted.h"

// clang-format off
@interface RTC_OBJC_TYPE(RTCFrameTransformerChain) () <RTC_OBJC_TYPE(RTCNativeFrameTransformer)>

// The native transformers of the stages that aren't chains, at any depth. The
// native chain holds them, so none is freed, and its address reused, while this
// chain exists.
@property(nonatomic, readonly)
    std::vector<webrtc::FrameTransformerInterface *> leaves;

@end
// clang-format on

static std::vector<webrtc::FrameTransformerInterface *> LeavesOf(
    id<RTC_OBJC_TYPE(RTCFrameTransformer)> stage,
    webrtc::FrameTransformerInterface *nativeStage) {
  if ([stage isKindOfClass:[RTC_OBJC_TYPE(RTCFrameTransformerChain) class]]) {
    return ((RTC_OBJC_TYPE(RTCFrameTransformerChain) *)stage).leaves;
  }
  return {nativeStage};
}

@implementation RTC_OBJC_TYPE (RTCFrameTransformerChain) {
  webrtc::scoped_refptr<webrtc::FrameTransformerInterface>
      _nativeFrameTransformer;
}

- (nullable instancetype)
    initWithFirst:(id<RTC_OBJC_TYPE(RTCFrameTransformer)>)first
           second:(id<RTC_OBJC_TYPE(RTCFrameTransformer)>)second {
  webrtc::scoped_refptr<webrtc::FrameTransformerInterface> nativeFirst =
      webrtc::NativeFrameTransformerFor(first);
  webrtc::scoped_refptr<webrtc::FrameTransformerInterface> nativeSecond =
      webrtc::NativeFrameTransformerFor(second);
  if (nativeFirst == nullptr || nativeSecond == nullptr) {
    return nil;
  }
  // Each chain built here has distinct leaves, so a transformer can only appear
  // twice if it's in both stages.
  std::vector<webrtc::FrameTransformerInterface *> leaves =
      LeavesOf(first, nativeFirst.get());
  for (webrtc::FrameTransformerInterface *leaf :
       LeavesOf(second, nativeSecond.get())) {
    // A transformer has one output, so one that appears twice feeds frames back
    // into itself.
    if (std::find(leaves.begin(), leaves.end(), leaf) != leaves.end()) {
      return nil;
    }
    leaves.push_back(leaf);
  }
  self = [super init];
  if (self) {
    _leaves = std::move(leaves);
    _nativeFrameTransformer =
        webrtc::make_ref_counted<webrtc::FrameTransformerChain>(nativeFirst,
                                                                nativeSecond);
  }
  return self;
}

- (webrtc::scoped_refptr<webrtc::FrameTransformerInterface>)
    nativeFrameTransformer {
  return _nativeFrameTransformer;
}

@end
