/*
 *  Copyright (c) 2017 The WebRTC project authors. All Rights Reserved.
 *
 *  Use of this source code is governed by a BSD-style license
 *  that can be found in the LICENSE file in the root of the source
 *  tree. An additional intellectual property rights grant can be found
 *  in the file PATENTS.  All contributing project authors may
 *  be found in the AUTHORS file in the root of the source tree.
 */

#include "sdk/objc/native/src/objc_video_track_source.h"

#import "base/RTCFrameMetadata.h"
#import "base/RTCVideoFrame.h"
#import "base/RTCVideoFrameBuffer.h"
#import "components/video_frame_buffer/RTCCVPixelBuffer.h"

#include <algorithm>
#include <cstdint>
#include <utility>

#include "api/video/i420_buffer.h"
#include "rtc_base/time_utils.h"
#include "sdk/objc/native/src/objc_frame_buffer.h"
#include "sdk/objc/native/src/objc_video_frame.h"

@interface RTC_OBJC_TYPE(RTCObjCVideoSourceAdapter) ()
@property(nonatomic) webrtc::ObjCVideoTrackSource *objCVideoTrackSource;
@end

@implementation RTC_OBJC_TYPE(RTCObjCVideoSourceAdapter)

@synthesize objCVideoTrackSource = _objCVideoTrackSource;

- (void)capturer:(RTC_OBJC_TYPE(RTCVideoCapturer) *)capturer
    didCaptureVideoFrame:(RTC_OBJC_TYPE(RTCVideoFrame) *)frame {
  _objCVideoTrackSource->OnCapturedFrame(frame);
}

@end

namespace webrtc {

ObjCVideoTrackSource::ObjCVideoTrackSource(const Environment &env,
                                           bool is_screencast)
    : AdaptedVideoTrackSource(/* required resolution alignment */ 2),
      env_(env),
      is_screencast_(is_screencast) {}

ObjCVideoTrackSource::ObjCVideoTrackSource(const Environment &env,
                                           RTC_OBJC_TYPE(RTCObjCVideoSourceAdapter) *adapter)
    : env_(env), adapter_(adapter), is_screencast_(false) {
  adapter_.objCVideoTrackSource = this;
}

bool ObjCVideoTrackSource::is_screencast() const {
  return is_screencast_;
}

std::optional<bool> ObjCVideoTrackSource::needs_denoising() const {
  return false;
}

MediaSourceInterface::SourceState ObjCVideoTrackSource::state() const {
  return SourceState::kLive;
}

bool ObjCVideoTrackSource::remote() const {
  return false;
}

void ObjCVideoTrackSource::OnOutputFormatRequest(int width,
                                                 int height,
                                                 int fps) {
  webrtc::VideoFormat format(
      width, height, webrtc::VideoFormat::FpsToInterval(fps), 0);
  video_adapter()->OnOutputFormatRequest(format);
}

void ObjCVideoTrackSource::AddFrameMetadataTransformer(
    scoped_refptr<FrameMetadataTransformer> transformer) {
  MutexLock lock(&frame_metadata_mutex_);
  if (std::find(frame_metadata_transformers_.begin(),
                frame_metadata_transformers_.end(),
                transformer) == frame_metadata_transformers_.end()) {
    frame_metadata_transformers_.push_back(std::move(transformer));
  }
}

void ObjCVideoTrackSource::RemoveFrameMetadataTransformer(
    const scoped_refptr<FrameMetadataTransformer> &transformer) {
  MutexLock lock(&frame_metadata_mutex_);
  std::erase(frame_metadata_transformers_, transformer);
}

void ObjCVideoTrackSource::OnCapturedFrame(RTC_OBJC_TYPE(RTCVideoFrame) *
                                           frame) {
  const int64_t timestamp_us =
      frame.timeStampNs / webrtc::kNumNanosecsPerMicrosec;
  const int64_t translated_timestamp_us = timestamp_aligner_.TranslateTimestamp(
      timestamp_us, env_.clock().TimeInMicroseconds());

  int adapted_width;
  int adapted_height;
  int crop_width;
  int crop_height;
  int crop_x;
  int crop_y;
  if (!AdaptFrame(frame.width,
                  frame.height,
                  timestamp_us,
                  &adapted_width,
                  &adapted_height,
                  &crop_width,
                  &crop_height,
                  &crop_x,
                  &crop_y)) {
    return;
  }

  webrtc::scoped_refptr<VideoFrameBuffer> buffer;
  if (adapted_width == frame.width && adapted_height == frame.height) {
    // No adaption - optimized path.
    buffer = webrtc::make_ref_counted<ObjCFrameBuffer>(frame.buffer);
  } else if ([frame.buffer
                 isKindOfClass:[RTC_OBJC_TYPE(RTCCVPixelBuffer) class]]) {
    // Adapted CVPixelBuffer frame.
    RTC_OBJC_TYPE(RTCCVPixelBuffer) *rtcPixelBuffer =
        (RTC_OBJC_TYPE(RTCCVPixelBuffer) *)frame.buffer;
    buffer = webrtc::make_ref_counted<ObjCFrameBuffer>(
        [[RTC_OBJC_TYPE(RTCCVPixelBuffer) alloc]
            initWithPixelBuffer:rtcPixelBuffer.pixelBuffer
                   adaptedWidth:adapted_width
                  adaptedHeight:adapted_height
                      cropWidth:crop_width
                     cropHeight:crop_height
                          cropX:crop_x + rtcPixelBuffer.cropX
                          cropY:crop_y + rtcPixelBuffer.cropY]);
  } else {
    // Adapted I420 frame.
    // TODO(magjed): Optimize this I420 path.
    webrtc::scoped_refptr<I420Buffer> i420_buffer =
        I420Buffer::Create(adapted_width, adapted_height);
    buffer = webrtc::make_ref_counted<ObjCFrameBuffer>(frame.buffer);
    i420_buffer->CropAndScaleFrom(
        *buffer->ToI420(), crop_x, crop_y, crop_width, crop_height);
    buffer = i420_buffer;
  }

  // Applying rotation is only supported for legacy reasons and performance is
  // not critical here.
  VideoRotation rotation = static_cast<VideoRotation>(frame.rotation);
  if (apply_rotation() && rotation != kVideoRotation_0) {
    buffer = I420Buffer::Rotate(*buffer->ToI420(), rotation);
    rotation = kVideoRotation_0;
  }

  // Stored only for frames AdaptFrame() kept.
  RTC_OBJC_TYPE(RTCFrameMetadata) *metadata = frame.metadata;
  if (metadata != nil) {
    MutexLock lock(&frame_metadata_mutex_);
    if (!frame_metadata_transformers_.empty()) {
      const FrameMetadata native_metadata = ToNativeFrameMetadata(metadata);
      // The transformer finds these by the encoded frame's capture time, which
      // WebRTC truncates to milliseconds from the timestamp below.
      const int64_t capture_time_ms =
          translated_timestamp_us / kNumMicrosecsPerMillisec;
      for (const auto &transformer : frame_metadata_transformers_) {
        transformer->StoreFrameMetadata(capture_time_ms, native_metadata);
      }
    }
  }

  OnFrame(VideoFrame::Builder()
              .set_video_frame_buffer(buffer)
              .set_rotation(rotation)
              .set_timestamp_us(translated_timestamp_us)
              .build());
}

}  // namespace webrtc
