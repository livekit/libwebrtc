/*
 *  Copyright (c) 2017 The WebRTC project authors. All Rights Reserved.
 *
 *  Use of this source code is governed by a BSD-style license
 *  that can be found in the LICENSE file in the root of the source
 *  tree. An additional intellectual property rights grant can be found
 *  in the file PATENTS.  All contributing project authors may
 *  be found in the AUTHORS file in the root of the source tree.
 */

#ifndef SDK_OBJC_CLASSES_VIDEO_OBJC_VIDEO_TRACK_SOURCE_H_
#define SDK_OBJC_CLASSES_VIDEO_OBJC_VIDEO_TRACK_SOURCE_H_

#import "base/RTCVideoCapturer.h"

#include <vector>

#include "api/environment/environment.h"
#include "api/frame_metadata/frame_metadata_transformer.h"
#include "api/scoped_refptr.h"
#include "media/base/adapted_video_track_source.h"
#include "rtc_base/synchronization/mutex.h"
#include "rtc_base/thread_annotations.h"
#include "rtc_base/timestamp_aligner.h"
#include "sdk/objc/base/RTCMacros.h"

RTC_FWD_DECL_OBJC_CLASS(RTC_OBJC_TYPE(RTCVideoFrame));

@interface RTC_OBJC_TYPE(RTCObjCVideoSourceAdapter) : NSObject <RTC_OBJC_TYPE (RTCVideoCapturerDelegate)>
@end

namespace webrtc {

class ObjCVideoTrackSource : public AdaptedVideoTrackSource {
 public:
  ObjCVideoTrackSource(const Environment& env, bool is_screencast);
  ObjCVideoTrackSource(const Environment& env,
                       RTC_OBJC_TYPE(RTCObjCVideoSourceAdapter)* adapter);

  bool is_screencast() const override;

  // Indicates that the encoder should denoise video before encoding it.
  // If it is not set, the default configuration is used which is different
  // depending on video codec.
  std::optional<bool> needs_denoising() const override;

  SourceState state() const override;

  bool remote() const override;

  void OnCapturedFrame(RTC_OBJC_TYPE(RTCVideoFrame) * frame);

  // Called by RTCVideoSource.
  void OnOutputFormatRequest(int width, int height, int fps);

  // Links a send transformer to this source. The metadata of frames delivered
  // to OnCapturedFrame() is stored in every linked transformer.
  void AddFrameMetadataTransformer(
      scoped_refptr<FrameMetadataTransformer> transformer);
  void RemoveFrameMetadataTransformer(
      const scoped_refptr<FrameMetadataTransformer>& transformer);

 private:
  const Environment env_;
  VideoBroadcaster broadcaster_;
  TimestampAligner timestamp_aligner_;

  RTC_OBJC_TYPE(RTCObjCVideoSourceAdapter)* adapter_;
  bool is_screencast_;

  Mutex frame_metadata_mutex_;
  std::vector<scoped_refptr<FrameMetadataTransformer>>
      frame_metadata_transformers_ RTC_GUARDED_BY(frame_metadata_mutex_);
};

}  // namespace webrtc

#endif  // SDK_OBJC_CLASSES_VIDEO_OBJC_VIDEO_TRACK_SOURCE_H_
