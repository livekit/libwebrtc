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
#import <XCTest/XCTest.h>

#import "api/peerconnection/RTCConfiguration.h"
#import "api/peerconnection/RTCFrameCryptor+Private.h"
#import "api/peerconnection/RTCFrameCryptorKeyProvider.h"
#import "api/peerconnection/RTCFrameMetadataTransformer.h"
#import "api/peerconnection/RTCFrameTransformerChain.h"
#import "api/peerconnection/RTCMediaConstraints.h"
#import "api/peerconnection/RTCPeerConnection.h"
#import "api/peerconnection/RTCPeerConnectionFactory.h"
#import "api/peerconnection/RTCRtpReceiver.h"
#import "api/peerconnection/RTCRtpSender.h"
#import "api/peerconnection/RTCRtpTransceiver.h"
#import "api/peerconnection/RTCVideoSource.h"
#import "api/peerconnection/RTCVideoTrack.h"
#import "api/video_frame_buffer/RTCNativeI420Buffer.h"
#import "base/RTCFrameMetadata.h"
#import "base/RTCVideoFrame.h"

#include "api/crypto/frame_crypto_transformer.h"

// Conforms to the public protocol without being one of the framework's types.
@interface RTCFrameMetadataTestsForeignTransformer
    : NSObject <RTC_OBJC_TYPE (RTCFrameTransformer)>
@end

@implementation RTCFrameMetadataTestsForeignTransformer
@end

namespace {

// Whether only the cryptor object itself references its native transformer,
// that is, nothing has installed it.
bool IsOnlyReferencedByItsCryptor(RTC_OBJC_TYPE(RTCFrameCryptor) * cryptor) {
  webrtc::FrameCryptorTransformer *transformer =
      static_cast<webrtc::FrameCryptorTransformer *>(
          [cryptor nativeFrameTransformer].get());
  return transformer->HasOneRef();
}

}  // namespace

@interface RTCFrameMetadataTests : XCTestCase
@end

@implementation RTCFrameMetadataTests {
  RTC_OBJC_TYPE(RTCPeerConnectionFactory) * _factory;
  RTC_OBJC_TYPE(RTCPeerConnection) * _peerConnection;
  RTC_OBJC_TYPE(RTCRtpTransceiver) * _videoTransceiver;
}

- (void)setUp {
  _factory = [[RTC_OBJC_TYPE(RTCPeerConnectionFactory) alloc] init];
  RTC_OBJC_TYPE(RTCConfiguration) *config =
      [[RTC_OBJC_TYPE(RTCConfiguration) alloc] init];
  config.sdpSemantics = RTC_OBJC_TYPE(RTCSdpSemanticsUnifiedPlan);
  RTC_OBJC_TYPE(RTCMediaConstraints) *constraints =
      [[RTC_OBJC_TYPE(RTCMediaConstraints) alloc]
          initWithMandatoryConstraints:@{}
                   optionalConstraints:nil];
  _peerConnection = [_factory peerConnectionWithConfiguration:config
                                                  constraints:constraints
                                                     delegate:nil];
  _videoTransceiver = [_peerConnection
      addTransceiverOfType:RTC_OBJC_TYPE(RTCRtpMediaTypeVideo)];
}

- (void)tearDown {
  [_peerConnection close];
  _videoTransceiver = nil;
  _peerConnection = nil;
  _factory = nil;
}

- (RTC_OBJC_TYPE(RTCFrameMetadata) *)makeMetadata {
  const uint8_t bytes[] = {1, 2, 3};
  return [[RTC_OBJC_TYPE(RTCFrameMetadata) alloc]
      initWithUserTimestampUs:123
                      frameId:7
                     userData:[NSData dataWithBytes:bytes
                                             length:sizeof(bytes)]];
}

- (RTC_OBJC_TYPE(RTCVideoFrame) *)makeFrame {
  RTC_OBJC_TYPE(RTCI420Buffer) *buffer =
      [[RTC_OBJC_TYPE(RTCI420Buffer) alloc] initWithWidth:16 height:16];
  RTC_OBJC_TYPE(RTCVideoFrame) *frame = [[RTC_OBJC_TYPE(RTCVideoFrame) alloc]
      initWithBuffer:buffer
            rotation:RTC_OBJC_TYPE(RTCVideoRotation_90)
         timeStampNs:1000];
  frame.timeStamp = 42;
  return frame;
}

- (RTC_OBJC_TYPE(RTCFrameCryptorKeyProvider) *)makeKeyProvider {
  return [[RTC_OBJC_TYPE(RTCFrameCryptorKeyProvider) alloc]
      initWithRatchetSalt:[@"salt" dataUsingEncoding:NSUTF8StringEncoding]
        ratchetWindowSize:16
            sharedKeyMode:YES
      uncryptedMagicBytes:nil];
}

- (RTC_OBJC_TYPE(RTCFrameMetadataTransformer) *)makeSendTransformer {
  return [[RTC_OBJC_TYPE(RTCFrameMetadataTransformer) alloc]
      initWithDirection:RTC_OBJC_TYPE(
                            RTCFrameMetadataTransformerDirectionSend)];
}

- (nullable RTC_OBJC_TYPE(RTCFrameTransformerChain) *)
    chainOf:(id<RTC_OBJC_TYPE(RTCFrameTransformer)>)first
       then:(id<RTC_OBJC_TYPE(RTCFrameTransformer)>)second {
  return [[RTC_OBJC_TYPE(RTCFrameTransformerChain) alloc] initWithFirst:first
                                                                 second:second];
}

#pragma mark - RTCVideoFrame

- (void)testFrameWithMetadataCopiesEveryField {
  RTC_OBJC_TYPE(RTCVideoFrame) *frame = [self makeFrame];
  XCTAssertNil(frame.metadata);
  RTC_OBJC_TYPE(RTCFrameMetadata) *metadata = [self makeMetadata];

  RTC_OBJC_TYPE(RTCVideoFrame) *copy = [frame frameWithMetadata:metadata];

  XCTAssertNotEqual(copy, frame);
  XCTAssertEqual(copy.metadata, metadata);
  XCTAssertEqual(copy.buffer, frame.buffer);
  XCTAssertEqual(copy.rotation, frame.rotation);
  XCTAssertEqual(copy.timeStampNs, frame.timeStampNs);
  XCTAssertEqual(copy.timeStamp, frame.timeStamp);
  XCTAssertNil([copy frameWithMetadata:nil].metadata);
}

- (void)testNewI420VideoFrameKeepsMetadataAndTimeStamp {
  RTC_OBJC_TYPE(RTCVideoFrame) *frame =
      [[self makeFrame] frameWithMetadata:[self makeMetadata]];

  RTC_OBJC_TYPE(RTCVideoFrame) *i420Frame = [frame newI420VideoFrame];

  XCTAssertEqual(i420Frame.metadata, frame.metadata);
  XCTAssertEqual(i420Frame.timeStamp, 42);
  XCTAssertEqual(i420Frame.timeStampNs, 1000);
}

#pragma mark - Installing

- (void)testSenderInstallsOnlyTheFrameworksTransformers {
  RTC_OBJC_TYPE(RTCRtpSender) *sender = _videoTransceiver.sender;
  XCTAssertFalse([sender
      setFrameTransformer:[[RTCFrameMetadataTestsForeignTransformer alloc]
                              init]]);
  XCTAssertTrue([sender
      setFrameTransformer:
          [[RTC_OBJC_TYPE(RTCFrameMetadataTransformer) alloc]
              initWithDirection:
                  RTC_OBJC_TYPE(RTCFrameMetadataTransformerDirectionSend)]]);
}

- (void)testReceiverInstallsOnlyTheFrameworksTransformers {
  RTC_OBJC_TYPE(RTCRtpReceiver) *receiver = _videoTransceiver.receiver;
  XCTAssertFalse([receiver
      setFrameTransformer:[[RTCFrameMetadataTestsForeignTransformer alloc]
                              init]]);
  XCTAssertTrue([receiver
      setFrameTransformer:
          [[RTC_OBJC_TYPE(RTCFrameMetadataTransformer) alloc]
              initWithDirection:
                  RTC_OBJC_TYPE(RTCFrameMetadataTransformerDirectionReceive)]]);
}

- (void)testChainRejectsAForeignStage {
  XCTAssertNil([self
      chainOf:[self makeSendTransformer]
         then:[[RTCFrameMetadataTestsForeignTransformer alloc] init]]);
}

- (void)testChainNestsDistinctStages {
  RTC_OBJC_TYPE(RTCFrameTransformerChain) *nested =
      [self chainOf:[self chainOf:[self makeSendTransformer]
                             then:[self makeSendTransformer]]
               then:[self makeSendTransformer]];
  XCTAssertNotNil(nested);
  XCTAssertTrue([_videoTransceiver.sender setFrameTransformer:nested]);
}

// A transformer has one output, so one that appears twice would loop frames.
- (void)testChainRejectsATransformerThatAppearsTwice {
  RTC_OBJC_TYPE(RTCFrameMetadataTransformer) *a = [self makeSendTransformer];
  RTC_OBJC_TYPE(RTCFrameMetadataTransformer) *b = [self makeSendTransformer];
  RTC_OBJC_TYPE(RTCFrameMetadataTransformer) *c = [self makeSendTransformer];
  RTC_OBJC_TYPE(RTCFrameTransformerChain) *ab = [self chainOf:a then:b];
  RTC_OBJC_TYPE(RTCFrameTransformerChain) *bc = [self chainOf:b then:c];
  XCTAssertNotNil(ab);
  XCTAssertNotNil(bc);

  XCTAssertNil([self chainOf:a then:a]);
  XCTAssertNil([self chainOf:a then:ab]);
  XCTAssertNil([self chainOf:ab then:a]);
  XCTAssertNil([self chainOf:ab then:bc]);
  XCTAssertNil([self chainOf:ab then:ab]);
}

- (void)testVideoSourceLinksOnlySendTransformers {
  RTC_OBJC_TYPE(RTCVideoSource) *source = [_factory videoSource];
  RTC_OBJC_TYPE(RTCFrameMetadataTransformer) *send =
      [[RTC_OBJC_TYPE(RTCFrameMetadataTransformer) alloc]
          initWithDirection:RTC_OBJC_TYPE(
                                RTCFrameMetadataTransformerDirectionSend)];
  RTC_OBJC_TYPE(RTCFrameMetadataTransformer) *receive =
      [[RTC_OBJC_TYPE(RTCFrameMetadataTransformer) alloc]
          initWithDirection:RTC_OBJC_TYPE(
                                RTCFrameMetadataTransformerDirectionReceive)];

  XCTAssertFalse([source addFrameMetadataTransformer:receive]);
  XCTAssertTrue([source addFrameMetadataTransformer:send]);
  [source removeFrameMetadataTransformer:send];
  // Removing one that isn't linked does nothing.
  [source removeFrameMetadataTransformer:receive];

  RTC_OBJC_TYPE(RTCFrameMetadataTransformer) *none = nil;
  XCTAssertFalse([source addFrameMetadataTransformer:none]);
  [source removeFrameMetadataTransformer:none];
}

- (void)testVideoSourceRejectsSourcesItDidNotMake {
  RTC_OBJC_TYPE(RTCFrameMetadataTransformer) *send =
      [[RTC_OBJC_TYPE(RTCFrameMetadataTransformer) alloc]
          initWithDirection:RTC_OBJC_TYPE(
                                RTCFrameMetadataTransformerDirectionSend)];
  _videoTransceiver.sender.track =
      [_factory videoTrackWithSource:[_factory videoSource] trackId:@"video"];

  // Each of these wraps a source that isn't an ObjCVideoTrackSource.
  RTC_OBJC_TYPE(RTCVideoSource) *senderSource =
      ((RTC_OBJC_TYPE(RTCVideoTrack) *)_videoTransceiver.sender.track).source;
  RTC_OBJC_TYPE(RTCVideoSource) *remoteSource =
      ((RTC_OBJC_TYPE(RTCVideoTrack) *)_videoTransceiver.receiver.track).source;
  XCTAssertNotNil(senderSource);
  XCTAssertNotNil(remoteSource);
  XCTAssertFalse([senderSource addFrameMetadataTransformer:send]);
  XCTAssertFalse([remoteSource addFrameMetadataTransformer:send]);
  [senderSource removeFrameMetadataTransformer:send];
  [remoteSource removeFrameMetadataTransformer:send];
}

#pragma mark - Cryptors that don't install

- (void)testUninstalledSendCryptorWorksWithoutATrackAndInstallsNothing {
  RTC_OBJC_TYPE(RTCRtpSender) *sender = _videoTransceiver.sender;
  XCTAssertNil(sender.track);
  // The installing initializer needs a track.
  XCTAssertNil([[RTC_OBJC_TYPE(RTCFrameCryptor) alloc]
      initWithFactory:_factory
            rtpSender:sender
        participantId:@"participant"
            algorithm:RTC_OBJC_TYPE(RTCCryptorAlgorithmAesGcm)
          keyProvider:[self makeKeyProvider]]);

  RTC_OBJC_TYPE(RTCFrameCryptor) *cryptor = [[RTC_OBJC_TYPE(RTCFrameCryptor)
      alloc] initUninstalledWithFactory:_factory
                              rtpSender:sender
                          participantId:@"participant"
                              algorithm:RTC_OBJC_TYPE(RTCCryptorAlgorithmAesGcm)
                            keyProvider:[self makeKeyProvider]];
  XCTAssertEqualObjects(cryptor.participantId, @"participant");
  XCTAssertFalse(cryptor.enabled);
  XCTAssertTrue(IsOnlyReferencedByItsCryptor(cryptor));

  // Installing it gives the sender a reference, which shows the check above can
  // fail.
  XCTAssertTrue([sender setFrameTransformer:cryptor]);
  XCTAssertFalse(IsOnlyReferencedByItsCryptor(cryptor));
}

- (void)testUninstalledReceiveCryptorInstallsNothing {
  RTC_OBJC_TYPE(RTCRtpReceiver) *receiver = _videoTransceiver.receiver;

  RTC_OBJC_TYPE(RTCFrameCryptor) *cryptor = [[RTC_OBJC_TYPE(RTCFrameCryptor)
      alloc] initUninstalledWithFactory:_factory
                            rtpReceiver:receiver
                          participantId:@"participant"
                              algorithm:RTC_OBJC_TYPE(RTCCryptorAlgorithmAesGcm)
                            keyProvider:[self makeKeyProvider]];
  XCTAssertFalse(cryptor.enabled);
  XCTAssertTrue(IsOnlyReferencedByItsCryptor(cryptor));

  XCTAssertTrue([receiver setFrameTransformer:cryptor]);
  XCTAssertFalse(IsOnlyReferencedByItsCryptor(cryptor));
}

@end
