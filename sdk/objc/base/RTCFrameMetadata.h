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

#import "sdk/objc/base/RTCMacros.h"

NS_ASSUME_NONNULL_BEGIN

/**
 * Per-frame values carried in a LiveKit packet trailer. To send them, attach
 * them to a captured RTCVideoFrame. To read them on receive, use
 * RTCFrameMetadataTransformer's lookupWithRtpTimestamp:.
 */
RTC_OBJC_EXPORT
@interface RTC_OBJC_TYPE (RTCFrameMetadata) : NSObject

/** 0 means unset. */
@property(nonatomic, readonly) uint64_t userTimestampUs;

/** 0 means unset. */
@property(nonatomic, readonly) uint32_t frameId;

/**
 * Free-form bytes, or nil for none. The trailer isn't encrypted, even with
 * end-to-end encryption. The bytes are dropped if they don't fit, or if they
 * would put an H.264 start code in the trailer.
 */
@property(nonatomic, readonly, copy, nullable) NSData *userData;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (instancetype)initWithUserTimestampUs:(uint64_t)userTimestampUs
                                frameId:(uint32_t)frameId
                               userData:(nullable NSData *)userData
    NS_DESIGNATED_INITIALIZER;

@end

NS_ASSUME_NONNULL_END
