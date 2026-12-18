/*
 *  Copyright 2018 The WebRTC project authors. All Rights Reserved.
 *
 *  Use of this source code is governed by a BSD-style license
 *  that can be found in the LICENSE file in the root of the source
 *  tree. An additional intellectual property rights grant can be found
 *  in the file PATENTS.  All contributing project authors may
 *  be found in the AUTHORS file in the root of the source tree.
 */

#import <Foundation/Foundation.h>
#import <XCTest/XCTest.h>

#include "sdk/objc/native/src/objc_video_track_source.h"

#import "api/video_frame_buffer/RTCNativeI420Buffer+Private.h"
#import "base/RTCFrameMetadata.h"
#import "base/RTCVideoFrame.h"
#import "base/RTCVideoFrameBuffer.h"
#import "components/video_frame_buffer/RTCCVPixelBuffer.h"
#import "frame_buffer_helpers.h"

#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "api/environment/environment_factory.h"
#include "api/frame_metadata/frame_metadata_transformer.h"
#include "api/make_ref_counted.h"
#include "api/scoped_refptr.h"
#include "api/test/mock_transformable_video_frame.h"
#include "api/units/timestamp.h"
#include "common_video/libyuv/include/webrtc_libyuv.h"
#include "media/base/fake_video_renderer.h"
#include "rtc_base/time_utils.h"
#include "sdk/objc/native/api/video_frame.h"
#include "sdk/objc/native/src/objc_video_frame.h"

typedef void (^VideoSinkCallback)(RTC_OBJC_TYPE(RTCVideoFrame) *);

namespace {

class ObjCCallbackVideoSink
    : public webrtc::VideoSinkInterface<webrtc::VideoFrame> {
 public:
  ObjCCallbackVideoSink(VideoSinkCallback callback) : callback_(callback) {}

  void OnFrame(const webrtc::VideoFrame &frame) override {
    callback_(NativeToObjCVideoFrame(frame));
  }

 private:
  VideoSinkCallback callback_;
};

class RecordingCallback : public webrtc::TransformedFrameCallback {
 public:
  void OnTransformedFrame(
      std::unique_ptr<webrtc::TransformableFrameInterface> frame) override {
    std::span<const uint8_t> data = frame->GetData();
    last_data_.assign(data.begin(), data.end());
  }

  const std::vector<uint8_t> &last_data() const { return last_data_; }

 private:
  std::vector<uint8_t> last_data_;
};

// The metadata a send transformer writes on an encoded frame with this capture
// time, which is how the encoder reports a frame's capture time.
std::optional<webrtc::FrameMetadata> SentMetadata(
    const webrtc::scoped_refptr<webrtc::FrameMetadataTransformer> &transformer,
    int64_t capture_time_ms) {
  auto callback = webrtc::make_ref_counted<RecordingCallback>();
  transformer->RegisterTransformedFrameCallback(callback);

  auto frame =
      std::make_unique<::testing::NiceMock<webrtc::MockTransformableVideoFrame>>();
  auto data = std::make_shared<std::vector<uint8_t>>(
      std::vector<uint8_t>{0x10, 0x20, 0x30, 0x40});
  ON_CALL(*frame, GetData).WillByDefault([data] {
    return std::span<const uint8_t>(*data);
  });
  ON_CALL(*frame, SetData).WillByDefault([data](std::span<const uint8_t> bytes) {
    data->assign(bytes.begin(), bytes.end());
  });
  ON_CALL(*frame, CaptureTime)
      .WillByDefault(::testing::Return(
          std::optional<webrtc::Timestamp>(webrtc::Timestamp::Millis(capture_time_ms))));
  transformer->Transform(std::move(frame));
  transformer->UnregisterTransformedFrameCallback();

  std::vector<uint8_t> stripped;
  return webrtc::frame_metadata::ExtractTrailer(callback->last_data(), stripped,
                                                /*is_av1=*/false);
}

NSData *MakeUserData(size_t size) {
  return [NSMutableData dataWithLength:size];
}

}  // namespace

@interface ObjCVideoTrackSourceTests : XCTestCase
@end

@implementation ObjCVideoTrackSourceTests {
  webrtc::scoped_refptr<webrtc::ObjCVideoTrackSource> _video_source;
}

- (void)setUp {
  _video_source = webrtc::make_ref_counted<webrtc::ObjCVideoTrackSource>(
      webrtc::CreateEnvironment(), /*is_screencast=*/false);
}

- (void)tearDown {
  _video_source = NULL;
}

- (void)testOnCapturedFrameAdaptsFrame {
  CVPixelBufferRef pixelBufferRef = NULL;
  CVPixelBufferCreate(NULL,
                      720,
                      1280,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      NULL,
                      &pixelBufferRef);

  RTC_OBJC_TYPE(RTCCVPixelBuffer) *buffer = [[RTC_OBJC_TYPE(RTCCVPixelBuffer)
      alloc] initWithPixelBuffer:pixelBufferRef];

  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  webrtc::FakeVideoRenderer *video_renderer = new webrtc::FakeVideoRenderer();
  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(video_renderer, video_sink_wants);

  _video_source->OnOutputFormatRequest(640, 360, 30);
  _video_source->OnCapturedFrame(frame);

  XCTAssertEqual(video_renderer->num_rendered_frames(), 1);
  XCTAssertEqual(video_renderer->width(), 360);
  XCTAssertEqual(video_renderer->height(), 640);

  CVBufferRelease(pixelBufferRef);
}

- (void)testOnCapturedFrameAdaptsFrameWithAlignment {
  // Requesting to adapt 1280x720 to 912x514 gives 639x360 without alignment.
  // The 639 causes issues with some hardware encoders (e.g. HEVC) so in this
  // test we verify that the alignment is set and respected.

  CVPixelBufferRef pixelBufferRef = NULL;
  CVPixelBufferCreate(NULL,
                      720,
                      1280,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      NULL,
                      &pixelBufferRef);

  RTC_OBJC_TYPE(RTCCVPixelBuffer) *buffer = [[RTC_OBJC_TYPE(RTCCVPixelBuffer)
      alloc] initWithPixelBuffer:pixelBufferRef];

  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  webrtc::FakeVideoRenderer *video_renderer = new webrtc::FakeVideoRenderer();
  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(video_renderer, video_sink_wants);

  _video_source->OnOutputFormatRequest(912, 514, 30);
  _video_source->OnCapturedFrame(frame);

  XCTAssertEqual(video_renderer->num_rendered_frames(), 1);
  XCTAssertEqual(video_renderer->width(), 360);
  XCTAssertEqual(video_renderer->height(), 640);

  CVBufferRelease(pixelBufferRef);
}

- (void)testOnCapturedFrameAdaptationResultsInCommonResolutions {
  // Some of the most common resolutions used in the wild are 640x360, 480x270
  // and 320x180. Make sure that we properly scale down to exactly these
  // resolutions.
  CVPixelBufferRef pixelBufferRef = NULL;
  CVPixelBufferCreate(NULL,
                      720,
                      1280,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      NULL,
                      &pixelBufferRef);

  RTC_OBJC_TYPE(RTCCVPixelBuffer) *buffer = [[RTC_OBJC_TYPE(RTCCVPixelBuffer)
      alloc] initWithPixelBuffer:pixelBufferRef];

  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  webrtc::FakeVideoRenderer *video_renderer = new webrtc::FakeVideoRenderer();
  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(video_renderer, video_sink_wants);

  _video_source->OnOutputFormatRequest(640, 360, 30);
  _video_source->OnCapturedFrame(frame);

  XCTAssertEqual(video_renderer->num_rendered_frames(), 1);
  XCTAssertEqual(video_renderer->width(), 360);
  XCTAssertEqual(video_renderer->height(), 640);

  _video_source->OnOutputFormatRequest(480, 270, 30);
  _video_source->OnCapturedFrame(frame);

  XCTAssertEqual(video_renderer->num_rendered_frames(), 2);
  XCTAssertEqual(video_renderer->width(), 270);
  XCTAssertEqual(video_renderer->height(), 480);

  _video_source->OnOutputFormatRequest(320, 180, 30);
  _video_source->OnCapturedFrame(frame);

  XCTAssertEqual(video_renderer->num_rendered_frames(), 3);
  XCTAssertEqual(video_renderer->width(), 180);
  XCTAssertEqual(video_renderer->height(), 320);

  CVBufferRelease(pixelBufferRef);
}

- (void)testOnCapturedFrameWithoutAdaptation {
  CVPixelBufferRef pixelBufferRef = NULL;
  CVPixelBufferCreate(NULL,
                      360,
                      640,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      NULL,
                      &pixelBufferRef);

  RTC_OBJC_TYPE(RTCCVPixelBuffer) *buffer = [[RTC_OBJC_TYPE(RTCCVPixelBuffer)
      alloc] initWithPixelBuffer:pixelBufferRef];
  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  XCTestExpectation *callbackExpectation =
      [self expectationWithDescription:@"videoSinkCallback"];
  ObjCCallbackVideoSink callback_video_sink(
      ^void(RTC_OBJC_TYPE(RTCVideoFrame) * outputFrame) {
        XCTAssertEqual(frame.width, outputFrame.width);
        XCTAssertEqual(frame.height, outputFrame.height);

        RTC_OBJC_TYPE(RTCCVPixelBuffer) *outputBuffer = outputFrame.buffer;
        XCTAssertEqual(buffer.cropX, outputBuffer.cropX);
        XCTAssertEqual(buffer.cropY, outputBuffer.cropY);
        XCTAssertEqual(buffer.pixelBuffer, outputBuffer.pixelBuffer);

        [callbackExpectation fulfill];
      });

  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(&callback_video_sink,
                                          video_sink_wants);

  _video_source->OnOutputFormatRequest(640, 360, 30);
  _video_source->OnCapturedFrame(frame);

  [self waitForExpectations:@[ callbackExpectation ] timeout:10.0];
  CVBufferRelease(pixelBufferRef);
}

- (void)testOnCapturedFrameCVPixelBufferNeedsAdaptation {
  CVPixelBufferRef pixelBufferRef = NULL;
  CVPixelBufferCreate(NULL,
                      720,
                      1280,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      NULL,
                      &pixelBufferRef);

  RTC_OBJC_TYPE(RTCCVPixelBuffer) *buffer = [[RTC_OBJC_TYPE(RTCCVPixelBuffer)
      alloc] initWithPixelBuffer:pixelBufferRef];
  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  XCTestExpectation *callbackExpectation =
      [self expectationWithDescription:@"videoSinkCallback"];
  ObjCCallbackVideoSink callback_video_sink(
      ^void(RTC_OBJC_TYPE(RTCVideoFrame) * outputFrame) {
        XCTAssertEqual(outputFrame.width, 360);
        XCTAssertEqual(outputFrame.height, 640);

        RTC_OBJC_TYPE(RTCCVPixelBuffer) *outputBuffer = outputFrame.buffer;
        XCTAssertEqual(outputBuffer.cropX, 0);
        XCTAssertEqual(outputBuffer.cropY, 0);
        XCTAssertEqual(buffer.pixelBuffer, outputBuffer.pixelBuffer);

        [callbackExpectation fulfill];
      });

  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(&callback_video_sink,
                                          video_sink_wants);

  _video_source->OnOutputFormatRequest(640, 360, 30);
  _video_source->OnCapturedFrame(frame);

  [self waitForExpectations:@[ callbackExpectation ] timeout:10.0];
  CVBufferRelease(pixelBufferRef);
}

- (void)testOnCapturedFrameCVPixelBufferNeedsCropping {
  CVPixelBufferRef pixelBufferRef = NULL;
  CVPixelBufferCreate(NULL,
                      380,
                      640,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      NULL,
                      &pixelBufferRef);

  RTC_OBJC_TYPE(RTCCVPixelBuffer) *buffer = [[RTC_OBJC_TYPE(RTCCVPixelBuffer)
      alloc] initWithPixelBuffer:pixelBufferRef];
  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  XCTestExpectation *callbackExpectation =
      [self expectationWithDescription:@"videoSinkCallback"];
  ObjCCallbackVideoSink callback_video_sink(
      ^void(RTC_OBJC_TYPE(RTCVideoFrame) * outputFrame) {
        XCTAssertEqual(outputFrame.width, 360);
        XCTAssertEqual(outputFrame.height, 640);

        RTC_OBJC_TYPE(RTCCVPixelBuffer) *outputBuffer = outputFrame.buffer;
        XCTAssertEqual(outputBuffer.cropX, 10);
        XCTAssertEqual(outputBuffer.cropY, 0);
        XCTAssertEqual(buffer.pixelBuffer, outputBuffer.pixelBuffer);

        [callbackExpectation fulfill];
      });

  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(&callback_video_sink,
                                          video_sink_wants);

  _video_source->OnOutputFormatRequest(640, 360, 30);
  _video_source->OnCapturedFrame(frame);

  [self waitForExpectations:@[ callbackExpectation ] timeout:10.0];
  CVBufferRelease(pixelBufferRef);
}

- (void)testOnCapturedFramePreAdaptedCVPixelBufferNeedsAdaptation {
  CVPixelBufferRef pixelBufferRef = NULL;
  CVPixelBufferCreate(NULL,
                      720,
                      1280,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      NULL,
                      &pixelBufferRef);

  // Create a frame that's already adapted down.
  RTC_OBJC_TYPE(RTCCVPixelBuffer) *buffer = [[RTC_OBJC_TYPE(RTCCVPixelBuffer)
      alloc] initWithPixelBuffer:pixelBufferRef
                    adaptedWidth:640
                   adaptedHeight:360
                       cropWidth:720
                      cropHeight:1280
                           cropX:0
                           cropY:0];
  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  XCTestExpectation *callbackExpectation =
      [self expectationWithDescription:@"videoSinkCallback"];
  ObjCCallbackVideoSink callback_video_sink(
      ^void(RTC_OBJC_TYPE(RTCVideoFrame) * outputFrame) {
        XCTAssertEqual(outputFrame.width, 480);
        XCTAssertEqual(outputFrame.height, 270);

        RTC_OBJC_TYPE(RTCCVPixelBuffer) *outputBuffer = outputFrame.buffer;
        XCTAssertEqual(outputBuffer.cropX, 0);
        XCTAssertEqual(outputBuffer.cropY, 0);
        XCTAssertEqual(outputBuffer.cropWidth, 640);
        XCTAssertEqual(outputBuffer.cropHeight, 360);
        XCTAssertEqual(buffer.pixelBuffer, outputBuffer.pixelBuffer);

        [callbackExpectation fulfill];
      });

  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(&callback_video_sink,
                                          video_sink_wants);

  _video_source->OnOutputFormatRequest(480, 270, 30);
  _video_source->OnCapturedFrame(frame);

  [self waitForExpectations:@[ callbackExpectation ] timeout:10.0];
  CVBufferRelease(pixelBufferRef);
}

- (void)testOnCapturedFramePreCroppedCVPixelBufferNeedsCropping {
  CVPixelBufferRef pixelBufferRef = NULL;
  CVPixelBufferCreate(NULL,
                      380,
                      640,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      NULL,
                      &pixelBufferRef);

  RTC_OBJC_TYPE(RTCCVPixelBuffer) *buffer = [[RTC_OBJC_TYPE(RTCCVPixelBuffer)
      alloc] initWithPixelBuffer:pixelBufferRef
                    adaptedWidth:370
                   adaptedHeight:640
                       cropWidth:370
                      cropHeight:640
                           cropX:10
                           cropY:0];
  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  XCTestExpectation *callbackExpectation =
      [self expectationWithDescription:@"videoSinkCallback"];
  ObjCCallbackVideoSink callback_video_sink(
      ^void(RTC_OBJC_TYPE(RTCVideoFrame) * outputFrame) {
        XCTAssertEqual(outputFrame.width, 360);
        XCTAssertEqual(outputFrame.height, 640);

        RTC_OBJC_TYPE(RTCCVPixelBuffer) *outputBuffer = outputFrame.buffer;
        XCTAssertEqual(outputBuffer.cropX, 14);
        XCTAssertEqual(outputBuffer.cropY, 0);
        XCTAssertEqual(outputBuffer.cropWidth, 360);
        XCTAssertEqual(outputBuffer.cropHeight, 640);
        XCTAssertEqual(buffer.pixelBuffer, outputBuffer.pixelBuffer);

        [callbackExpectation fulfill];
      });

  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(&callback_video_sink,
                                          video_sink_wants);

  _video_source->OnOutputFormatRequest(640, 360, 30);
  _video_source->OnCapturedFrame(frame);

  [self waitForExpectations:@[ callbackExpectation ] timeout:10.0];
  CVBufferRelease(pixelBufferRef);
}

- (void)testOnCapturedFrameSmallerPreCroppedCVPixelBufferNeedsCropping {
  CVPixelBufferRef pixelBufferRef = NULL;
  CVPixelBufferCreate(NULL,
                      380,
                      640,
                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      NULL,
                      &pixelBufferRef);

  RTC_OBJC_TYPE(RTCCVPixelBuffer) *buffer = [[RTC_OBJC_TYPE(RTCCVPixelBuffer)
      alloc] initWithPixelBuffer:pixelBufferRef
                    adaptedWidth:300
                   adaptedHeight:640
                       cropWidth:300
                      cropHeight:640
                           cropX:40
                           cropY:0];
  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  XCTestExpectation *callbackExpectation =
      [self expectationWithDescription:@"videoSinkCallback"];
  ObjCCallbackVideoSink callback_video_sink(
      ^void(RTC_OBJC_TYPE(RTCVideoFrame) * outputFrame) {
        XCTAssertEqual(outputFrame.width, 300);
        XCTAssertEqual(outputFrame.height, 534);

        RTC_OBJC_TYPE(RTCCVPixelBuffer) *outputBuffer = outputFrame.buffer;
        XCTAssertEqual(outputBuffer.cropX, 40);
        XCTAssertEqual(outputBuffer.cropY, 52);
        XCTAssertEqual(outputBuffer.cropWidth, 300);
        XCTAssertEqual(outputBuffer.cropHeight, 534);
        XCTAssertEqual(buffer.pixelBuffer, outputBuffer.pixelBuffer);

        [callbackExpectation fulfill];
      });

  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(&callback_video_sink,
                                          video_sink_wants);

  _video_source->OnOutputFormatRequest(640, 360, 30);
  _video_source->OnCapturedFrame(frame);

  [self waitForExpectations:@[ callbackExpectation ] timeout:10.0];
  CVBufferRelease(pixelBufferRef);
}

- (void)testOnCapturedFrameI420BufferNeedsAdaptation {
  webrtc::scoped_refptr<webrtc::I420Buffer> i420Buffer =
      CreateI420Gradient(720, 1280);
  RTC_OBJC_TYPE(RTCI420Buffer) *buffer =
      [[RTC_OBJC_TYPE(RTCI420Buffer) alloc] initWithFrameBuffer:i420Buffer];
  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  XCTestExpectation *callbackExpectation =
      [self expectationWithDescription:@"videoSinkCallback"];
  ObjCCallbackVideoSink callback_video_sink(^void(RTC_OBJC_TYPE(RTCVideoFrame) *
                                                  outputFrame) {
    XCTAssertEqual(outputFrame.width, 360);
    XCTAssertEqual(outputFrame.height, 640);

    RTC_OBJC_TYPE(RTCI420Buffer) *outputBuffer =
        (RTC_OBJC_TYPE(RTCI420Buffer) *)outputFrame.buffer;

    double psnr =
        I420PSNR(*[buffer nativeI420Buffer], *[outputBuffer nativeI420Buffer]);
    XCTAssertEqual(psnr, webrtc::kPerfectPSNR);

    [callbackExpectation fulfill];
  });

  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(&callback_video_sink,
                                          video_sink_wants);

  _video_source->OnOutputFormatRequest(640, 360, 30);
  _video_source->OnCapturedFrame(frame);

  [self waitForExpectations:@[ callbackExpectation ] timeout:10.0];
}

- (void)testOnCapturedFrameI420BufferNeedsCropping {
  webrtc::scoped_refptr<webrtc::I420Buffer> i420Buffer =
      CreateI420Gradient(380, 640);
  RTC_OBJC_TYPE(RTCI420Buffer) *buffer =
      [[RTC_OBJC_TYPE(RTCI420Buffer) alloc] initWithFrameBuffer:i420Buffer];
  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                  rotation:RTCVideoRotation_0
                                               timeStampNs:0];

  XCTestExpectation *callbackExpectation =
      [self expectationWithDescription:@"videoSinkCallback"];
  ObjCCallbackVideoSink callback_video_sink(^void(RTC_OBJC_TYPE(RTCVideoFrame) *
                                                  outputFrame) {
    XCTAssertEqual(outputFrame.width, 360);
    XCTAssertEqual(outputFrame.height, 640);

    RTC_OBJC_TYPE(RTCI420Buffer) *outputBuffer =
        (RTC_OBJC_TYPE(RTCI420Buffer) *)outputFrame.buffer;

    double psnr =
        I420PSNR(*[buffer nativeI420Buffer], *[outputBuffer nativeI420Buffer]);
    XCTAssertGreaterThanOrEqual(psnr, 40);

    [callbackExpectation fulfill];
  });

  const webrtc::VideoSinkWants video_sink_wants;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface =
      _video_source.get();
  video_source_interface->AddOrUpdateSink(&callback_video_sink,
                                          video_sink_wants);

  _video_source->OnOutputFormatRequest(640, 360, 30);
  _video_source->OnCapturedFrame(frame);

  [self waitForExpectations:@[ callbackExpectation ] timeout:10.0];
}

#pragma mark - Frame metadata

- (RTC_OBJC_TYPE(RTCVideoFrame) *)frameWithMetadata:(RTC_OBJC_TYPE(RTCFrameMetadata) *)metadata {
  RTC_OBJC_TYPE(RTCI420Buffer) *buffer =
      [[RTC_OBJC_TYPE(RTCI420Buffer) alloc] initWithFrameBuffer:CreateI420Gradient(640, 360)];
  return [[RTC_OBJC_TYPE(RTCVideoFrame) alloc] initWithBuffer:buffer
                                                     rotation:RTC_OBJC_TYPE(RTCVideoRotation_0)
                                                  timeStampNs:5 * webrtc::kNumNanosecsPerSec
                                                     metadata:metadata];
}

- (webrtc::scoped_refptr<webrtc::FrameMetadataTransformer>)linkedSendTransformer {
  auto transformer = webrtc::make_ref_counted<webrtc::FrameMetadataTransformer>(
      webrtc::FrameMetadataTransformer::Direction::kSend);
  _video_source->AddFrameMetadataTransformer(transformer);
  return transformer;
}

- (void)testFrameMetadataIsStoredUnderTheAlignedCaptureTimeInMs {
  webrtc::scoped_refptr<webrtc::FrameMetadataTransformer> transformer = [self linkedSendTransformer];
  webrtc::FakeVideoRenderer renderer;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface = _video_source.get();
  video_source_interface->AddOrUpdateSink(&renderer, webrtc::VideoSinkWants());

  const uint8_t bytes[] = {1, 2, 3};
  _video_source->OnCapturedFrame([self
      frameWithMetadata:[[RTC_OBJC_TYPE(RTCFrameMetadata) alloc]
                            initWithUserTimestampUs:123
                                            frameId:7
                                           userData:[NSData dataWithBytes:bytes length:sizeof(bytes)]]]);
  video_source_interface->RemoveSink(&renderer);

  XCTAssertEqual(renderer.num_rendered_frames(), 1);
  // The aligned timestamp of the frame the source delivered, truncated to ms
  // as WebRTC does for the encoded frame's capture time.
  const int64_t captureTimeMs = renderer.timestamp_us() / webrtc::kNumMicrosecsPerMillisec;
  std::optional<webrtc::FrameMetadata> sent = SentMetadata(transformer, captureTimeMs);
  XCTAssertTrue(sent.has_value());
  if (sent.has_value()) {
    XCTAssertEqual(sent->user_timestamp_us, 123u);
    XCTAssertEqual(sent->frame_id, 7u);
    XCTAssertTrue(sent->user_data == std::vector<uint8_t>({1, 2, 3}));
  }
  XCTAssertFalse(SentMetadata(transformer, captureTimeMs + 1).has_value());
}

- (void)testFrameMetadataOfADroppedFrameIsNotStored {
  webrtc::scoped_refptr<webrtc::FrameMetadataTransformer> transformer = [self linkedSendTransformer];
  webrtc::FakeVideoRenderer renderer;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface = _video_source.get();
  video_source_interface->AddOrUpdateSink(&renderer, webrtc::VideoSinkWants());

  // No pixels allowed, so AdaptFrame() drops every frame.
  _video_source->OnOutputFormatRequest(0, 0, 30);
  _video_source->OnCapturedFrame([self
      frameWithMetadata:[[RTC_OBJC_TYPE(RTCFrameMetadata) alloc] initWithUserTimestampUs:0
                                                                                 frameId:0
                                                                                userData:MakeUserData(10)]]);
  video_source_interface->RemoveSink(&renderer);

  XCTAssertEqual(renderer.num_rendered_frames(), 0);
  XCTAssertEqual(transformer->RetainedUserDataBytesForTesting(), 0u);
}

- (void)testRemovedTransformerStoresNothing {
  webrtc::scoped_refptr<webrtc::FrameMetadataTransformer> transformer = [self linkedSendTransformer];
  _video_source->RemoveFrameMetadataTransformer(transformer);
  // The source drops every frame while nothing is listening.
  webrtc::FakeVideoRenderer renderer;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface = _video_source.get();
  video_source_interface->AddOrUpdateSink(&renderer, webrtc::VideoSinkWants());

  _video_source->OnCapturedFrame([self
      frameWithMetadata:[[RTC_OBJC_TYPE(RTCFrameMetadata) alloc] initWithUserTimestampUs:0
                                                                                 frameId:0
                                                                                userData:MakeUserData(10)]]);
  video_source_interface->RemoveSink(&renderer);

  XCTAssertEqual(renderer.num_rendered_frames(), 1);
  XCTAssertEqual(transformer->RetainedUserDataBytesForTesting(), 0u);
}

// The counterpart of JNI's JavaToNativeFrameMetadata check. End to end this
// looks the same as the transformer dropping the data, so only this shows that
// the source doesn't copy it.
- (void)testUserDataOverTheMaximumIsDroppedBeforeItsCopied {
  const size_t maximum = webrtc::frame_metadata::kMaxUserDataSize;
  XCTAssertEqual(maximum, 248u);

  webrtc::FrameMetadata oversized = webrtc::ToNativeFrameMetadata([[RTC_OBJC_TYPE(RTCFrameMetadata) alloc]
      initWithUserTimestampUs:5
                      frameId:6
                     userData:MakeUserData(maximum + 1)]);
  XCTAssertTrue(oversized.user_data.empty());
  XCTAssertEqual(oversized.user_timestamp_us, 5u);
  XCTAssertEqual(oversized.frame_id, 6u);

  webrtc::FrameMetadata largest = webrtc::ToNativeFrameMetadata([[RTC_OBJC_TYPE(RTCFrameMetadata) alloc]
      initWithUserTimestampUs:0
                      frameId:0
                     userData:MakeUserData(maximum)]);
  XCTAssertEqual(largest.user_data.size(), maximum);
}

- (void)testLargestUserDataIsStored {
  webrtc::scoped_refptr<webrtc::FrameMetadataTransformer> transformer = [self linkedSendTransformer];
  // The source drops every frame while nothing is listening.
  webrtc::FakeVideoRenderer renderer;
  webrtc::VideoSourceInterface<webrtc::VideoFrame> *video_source_interface = _video_source.get();
  video_source_interface->AddOrUpdateSink(&renderer, webrtc::VideoSinkWants());

  // Alone in the trailer, so the whole maximum fits.
  _video_source->OnCapturedFrame([self
      frameWithMetadata:[[RTC_OBJC_TYPE(RTCFrameMetadata) alloc]
                            initWithUserTimestampUs:0
                                            frameId:0
                                           userData:MakeUserData(webrtc::frame_metadata::kMaxUserDataSize)]]);
  video_source_interface->RemoveSink(&renderer);

  XCTAssertEqual(renderer.num_rendered_frames(), 1);
  XCTAssertGreaterThanOrEqual(transformer->RetainedUserDataBytesForTesting(),
                              webrtc::frame_metadata::kMaxUserDataSize);
}

@end
