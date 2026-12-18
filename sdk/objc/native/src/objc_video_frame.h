/*
 *  Copyright 2018 The WebRTC project authors. All Rights Reserved.
 *
 *  Use of this source code is governed by a BSD-style license
 *  that can be found in the LICENSE file in the root of the source
 *  tree. An additional intellectual property rights grant can be found
 *  in the file PATENTS.  All contributing project authors may
 *  be found in the AUTHORS file in the root of the source tree.
 */

#ifndef SDK_OBJC_NATIVE_SRC_OBJC_VIDEO_FRAME_H_
#define SDK_OBJC_NATIVE_SRC_OBJC_VIDEO_FRAME_H_

#include "api/frame_metadata/frame_metadata_transformer.h"
#include "api/video/video_frame.h"
#import "base/RTCFrameMetadata.h"
#import "base/RTCVideoFrame.h"

namespace webrtc {

RTC_OBJC_TYPE(RTCVideoFrame) * ToObjCVideoFrame(const VideoFrame& frame);

// Drops user data longer than frame_metadata::kMaxUserDataSize without copying
// it, since it can never fit in a trailer, and keeps the other fields.
FrameMetadata ToNativeFrameMetadata(RTC_OBJC_TYPE(RTCFrameMetadata) * metadata);

}  // namespace webrtc

#endif  // SDK_OBJC_NATIVE_SRC_OBJC_VIDEO_FRAME_H_
