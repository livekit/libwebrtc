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

#import "RTCFrameMetadataTransformer+Private.h"

#include <optional>

#include "api/make_ref_counted.h"

@implementation RTC_OBJC_TYPE (RTCFrameMetadataTransformer) {
  webrtc::scoped_refptr<webrtc::FrameMetadataTransformer>
      _nativeFrameMetadataTransformer;
}

@synthesize direction = _direction;

- (instancetype)initWithDirection:
    (RTC_OBJC_TYPE(RTCFrameMetadataTransformerDirection))direction {
  self = [super init];
  if (self) {
    _direction = direction;
    _nativeFrameMetadataTransformer =
        webrtc::make_ref_counted<webrtc::FrameMetadataTransformer>(
            direction ==
                    RTC_OBJC_TYPE(RTCFrameMetadataTransformerDirectionSend) ?
                webrtc::FrameMetadataTransformer::Direction::kSend :
                webrtc::FrameMetadataTransformer::Direction::kReceive);
  }
  return self;
}

- (BOOL)enabled {
  return _nativeFrameMetadataTransformer->enabled();
}

- (void)setEnabled:(BOOL)enabled {
  _nativeFrameMetadataTransformer->SetEnabled(enabled);
}

- (nullable RTC_OBJC_TYPE(RTCFrameMetadata) *)lookupWithRtpTimestamp:
    (uint32_t)rtpTimestamp {
  const std::optional<webrtc::FrameMetadata> metadata =
      _nativeFrameMetadataTransformer->Lookup(rtpTimestamp);
  if (!metadata.has_value()) {
    return nil;
  }
  NSData *userData = metadata->user_data.empty() ?
      nil :
      [NSData dataWithBytes:metadata->user_data.data()
                     length:metadata->user_data.size()];
  return [[RTC_OBJC_TYPE(RTCFrameMetadata) alloc]
      initWithUserTimestampUs:metadata->user_timestamp_us
                      frameId:metadata->frame_id
                     userData:userData];
}

#pragma mark - Private

- (webrtc::scoped_refptr<webrtc::FrameMetadataTransformer>)
    nativeFrameMetadataTransformer {
  return _nativeFrameMetadataTransformer;
}

- (webrtc::scoped_refptr<webrtc::FrameTransformerInterface>)
    nativeFrameTransformer {
  return _nativeFrameMetadataTransformer;
}

@end
