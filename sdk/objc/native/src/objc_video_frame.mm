/*
 *  Copyright 2018 The WebRTC project authors. All Rights Reserved.
 *
 *  Use of this source code is governed by a BSD-style license
 *  that can be found in the LICENSE file in the root of the source
 *  tree. An additional intellectual property rights grant can be found
 *  in the file PATENTS.  All contributing project authors may
 *  be found in the AUTHORS file in the root of the source tree.
 */

#include "sdk/objc/native/src/objc_video_frame.h"

#include <cstdint>

#include "rtc_base/logging.h"
#include "rtc_base/time_utils.h"
#include "sdk/objc/native/src/objc_frame_buffer.h"

namespace webrtc {

RTC_OBJC_TYPE(RTCVideoFrame) * ToObjCVideoFrame(const VideoFrame &frame) {
  RTC_OBJC_TYPE(
      RTCVideoFrame) *videoFrame = [[RTC_OBJC_TYPE(RTCVideoFrame) alloc]
      initWithBuffer:ToObjCVideoFrameBuffer(frame.video_frame_buffer())
            rotation:RTC_OBJC_TYPE(RTCVideoRotation)(frame.rotation())
         timeStampNs:frame.timestamp_us() * webrtc::kNumNanosecsPerMicrosec];
  videoFrame.timeStamp = frame.rtp_timestamp();

  return videoFrame;
}

FrameMetadata ToNativeFrameMetadata(RTC_OBJC_TYPE(RTCFrameMetadata) * metadata) {
  FrameMetadata native_metadata;
  native_metadata.user_timestamp_us = metadata.userTimestampUs;
  native_metadata.frame_id = metadata.frameId;
  NSData *user_data = metadata.userData;
  if (user_data.length > frame_metadata::kMaxUserDataSize) {
    RTC_LOG(LS_WARNING) << "Dropping frame metadata user data: "
                        << user_data.length << " bytes exceeds the maximum of "
                        << frame_metadata::kMaxUserDataSize << " bytes.";
  } else if (user_data.length > 0) {
    const uint8_t *bytes = static_cast<const uint8_t *>(user_data.bytes);
    native_metadata.user_data.assign(bytes, bytes + user_data.length);
  }
  return native_metadata;
}

}  // namespace webrtc
