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

#import "RTCFrameMetadata.h"
#import "RTCFrameTransformer.h"
#import "sdk/objc/base/RTCMacros.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger,
                RTC_OBJC_TYPE(RTCFrameMetadataTransformerDirection)) {
  RTC_OBJC_TYPE(RTCFrameMetadataTransformerDirectionSend) = 0,
  RTC_OBJC_TYPE(RTCFrameMetadataTransformerDirectionReceive),
};

/**
 * Writes (send) or strips (receive) LiveKit packet trailers on video frames.
 * Meant for video: LiveKit receivers only strip trailers on video tracks.
 *
 * Creating a transformer doesn't install it. Install it with
 * setFrameTransformer: on an RTCRtpSender or RTCRtpReceiver, alone or in an
 * RTCFrameTransformerChain. A send transformer only writes the metadata of
 * frames from an RTCVideoSource it was added to, and generates no values
 * itself.
 *
 * An installed transformer keeps running after this object is released, until
 * the sender or receiver is destroyed or another transformer replaces it.
 */
RTC_OBJC_EXPORT
@interface RTC_OBJC_TYPE (RTCFrameMetadataTransformer) : NSObject <RTC_OBJC_TYPE(RTCFrameTransformer)>

@property(nonatomic, readonly) RTC_OBJC_TYPE(RTCFrameMetadataTransformerDirection) direction;

/**
 * When disabled, frames pass through untouched. A disabled receive transformer
 * doesn't strip trailers, so don't disable one while frames carrying trailers
 * can still arrive.
 */
@property(nonatomic, assign) BOOL enabled;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (instancetype)initWithDirection:
    (RTC_OBJC_TYPE(RTCFrameMetadataTransformerDirection))direction
    NS_DESIGNATED_INITIALIZER;

/**
 * Receive side: the metadata of the frame with this RTP timestamp, or nil if it
 * isn't cached. The entry stays cached, so any number of renderers can look up
 * the same frame.
 */
- (nullable RTC_OBJC_TYPE(RTCFrameMetadata) *)lookupWithRtpTimestamp:
    (uint32_t)rtpTimestamp;

@end

NS_ASSUME_NONNULL_END
