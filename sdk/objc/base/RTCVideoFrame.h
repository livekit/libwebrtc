/*
 *  Copyright 2015 The WebRTC project authors. All Rights Reserved.
 *
 *  Use of this source code is governed by a BSD-style license
 *  that can be found in the LICENSE file in the root of the source
 *  tree. An additional intellectual property rights grant can be found
 *  in the file PATENTS.  All contributing project authors may
 *  be found in the AUTHORS file in the root of the source tree.
 */

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

#import "sdk/objc/base/RTCFrameMetadata.h"
#import "sdk/objc/base/RTCMacros.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, RTC_OBJC_TYPE(RTCVideoRotation)) {
  RTC_OBJC_TYPE(RTCVideoRotation_0) = 0,
  RTC_OBJC_TYPE(RTCVideoRotation_90) = 90,
  RTC_OBJC_TYPE(RTCVideoRotation_180) = 180,
  RTC_OBJC_TYPE(RTCVideoRotation_270) = 270,
};

@protocol RTC_OBJC_TYPE
(RTCVideoFrameBuffer);

// RTCVideoFrame is an ObjectiveC version of webrtc::VideoFrame.
RTC_OBJC_EXPORT
@interface RTC_OBJC_TYPE (RTCVideoFrame) : NSObject

/** Width without rotation applied. */
@property(nonatomic, readonly) int width;

/** Height without rotation applied. */
@property(nonatomic, readonly) int height;
@property(nonatomic, readonly) RTC_OBJC_TYPE(RTCVideoRotation) rotation;

/** Timestamp in nanoseconds. */
@property(nonatomic, readonly) int64_t timeStampNs;

/** Timestamp 90 kHz. */
@property(nonatomic, assign) int32_t timeStamp;

@property(nonatomic, readonly) id<RTC_OBJC_TYPE(RTCVideoFrameBuffer)> buffer;

/** Packet trailer values for a captured frame, written by the
 *  RTCFrameMetadataTransformers linked to the RTCVideoSource it's delivered to.
 *  nil on received frames.
 */
@property(nonatomic, readonly, nullable) RTC_OBJC_TYPE(RTCFrameMetadata) *
    metadata;

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)new NS_UNAVAILABLE;

/** Initialize an RTCVideoFrame from a pixel buffer, rotation, and timestamp.
 *  Deprecated - initialize with a RTCCVPixelBuffer instead
 */
- (instancetype)initWithPixelBuffer:(CVPixelBufferRef)pixelBuffer
                           rotation:(RTC_OBJC_TYPE(RTCVideoRotation))rotation
                        timeStampNs:(int64_t)timeStampNs
    DEPRECATED_MSG_ATTRIBUTE("use initWithBuffer instead");

/** Initialize an RTCVideoFrame from a pixel buffer combined with cropping and
 *  scaling. Cropping will be applied first on the pixel buffer, followed by
 *  scaling to the final resolution of scaledWidth x scaledHeight.
 */
- (instancetype)initWithPixelBuffer:(CVPixelBufferRef)pixelBuffer
                        scaledWidth:(int)scaledWidth
                       scaledHeight:(int)scaledHeight
                          cropWidth:(int)cropWidth
                         cropHeight:(int)cropHeight
                              cropX:(int)cropX
                              cropY:(int)cropY
                           rotation:(RTC_OBJC_TYPE(RTCVideoRotation))rotation
                        timeStampNs:(int64_t)timeStampNs
    DEPRECATED_MSG_ATTRIBUTE("use initWithBuffer instead");

/** Initialize an RTCVideoFrame from a frame buffer, rotation, and timestamp.
 */
- (instancetype)initWithBuffer:(id<RTC_OBJC_TYPE(RTCVideoFrameBuffer)>)frameBuffer
                      rotation:(RTC_OBJC_TYPE(RTCVideoRotation))rotation
                   timeStampNs:(int64_t)timeStampNs;

/** Initialize an RTCVideoFrame from a frame buffer, rotation, timestamp and
 *  packet trailer values.
 */
- (instancetype)initWithBuffer:(id<RTC_OBJC_TYPE(RTCVideoFrameBuffer)>)frameBuffer
                      rotation:(RTC_OBJC_TYPE(RTCVideoRotation))rotation
                   timeStampNs:(int64_t)timeStampNs
                      metadata:(nullable RTC_OBJC_TYPE(RTCFrameMetadata) *)metadata;

/** Return a frame that is guaranteed to be I420, i.e. it is possible to access
 *  the YUV data on it. It keeps the metadata and timeStamp.
 */
- (RTC_OBJC_TYPE(RTCVideoFrame) *)newI420VideoFrame;

/** Return a copy of this frame, sharing its buffer, with `metadata` in place of
 *  its own.
 */
- (RTC_OBJC_TYPE(RTCVideoFrame) *)frameWithMetadata:
    (nullable RTC_OBJC_TYPE(RTCFrameMetadata) *)metadata;

@end

NS_ASSUME_NONNULL_END
