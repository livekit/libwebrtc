/*
 *  Copyright 2026 The WebRTC project authors. All Rights Reserved.
 *
 *  Use of this source code is governed by a BSD-style license
 *  that can be found in the LICENSE file in the root of the source
 *  tree. An additional intellectual property rights grant can be found
 *  in the file PATENTS.  All contributing project authors may
 *  be found in the AUTHORS file in the root of the source tree.
 */

#import <Foundation/Foundation.h>
#import <XCTest/XCTest.h>

#include <atomic>
#include <deque>
#include <mutex>
#include <string>

#include "api/data_channel_interface.h"
#include "api/make_ref_counted.h"

#import "api/peerconnection/RTCDataChannel+Private.h"
#import "api/peerconnection/RTCDataChannel.h"

namespace {

// Stands in for SctpDataChannel: queues received messages while no observer
// is registered and delivers them when one registers. Everything runs under
// one lock, as the native channel runs it on the network thread, so a newer
// message never overtakes a queued one.
class FakeDataChannel : public webrtc::DataChannelInterface {
 public:
  void RegisterObserver(webrtc::DataChannelObserver *observer) override {
    ++register_count;
    if (on_register) {
      on_register();
    }
    std::lock_guard<std::mutex> lock(mutex_);
    while (!queued_.empty()) {
      observer->OnMessage(queued_.front());
      queued_.pop_front();
    }
    observer_ = observer;
  }

  void UnregisterObserver() override {
    ++unregister_count;
    std::lock_guard<std::mutex> lock(mutex_);
    observer_ = nullptr;
  }

  void Receive(const std::string &text) {
    webrtc::DataBuffer buffer(text);
    std::lock_guard<std::mutex> lock(mutex_);
    if (observer_) {
      observer_->OnMessage(buffer);
    } else {
      queued_.push_back(buffer);
    }
  }

  std::string label() const override { return "fake"; }
  bool reliable() const override { return true; }
  int id() const override { return 0; }
  DataState state() const override { return kOpen; }
  uint32_t messages_sent() const override { return 0; }
  uint64_t bytes_sent() const override { return 0; }
  uint32_t messages_received() const override { return 0; }
  uint64_t bytes_received() const override { return 0; }
  uint64_t buffered_amount() const override { return 0; }
  void Close() override {}

  std::atomic<int> register_count{0};
  std::atomic<int> unregister_count{0};
  // Runs at the start of RegisterObserver, before queued messages are
  // delivered.
  dispatch_block_t on_register = nil;

 private:
  std::mutex mutex_;
  webrtc::DataChannelObserver *observer_ = nullptr;
  std::deque<webrtc::DataBuffer> queued_;
};

dispatch_time_t Timeout() {
  return dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC);
}

}  // namespace

@interface RTCDataChannelTestDelegate
    : NSObject <RTC_OBJC_TYPE (RTCDataChannelDelegate)>
@property(nonatomic, readonly) NSArray<NSString *> *messages;
@end

@implementation RTCDataChannelTestDelegate {
  NSMutableArray<NSString *> *_messages;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _messages = [NSMutableArray array];
  }
  return self;
}

- (NSArray<NSString *> *)messages {
  @synchronized(self) {
    return [_messages copy];
  }
}

- (void)dataChannelDidChangeState:(RTC_OBJC_TYPE(RTCDataChannel) *)dataChannel {
}

- (void)dataChannel:(RTC_OBJC_TYPE(RTCDataChannel) *)dataChannel
    didReceiveMessageWithBuffer:(RTC_OBJC_TYPE(RTCDataBuffer) *)buffer {
  NSString *text = [[NSString alloc] initWithData:buffer.data
                                         encoding:NSUTF8StringEncoding];
  @synchronized(self) {
    [_messages addObject:text];
  }
}

@end

@interface RTCDataChannelTest : XCTestCase
@end

@implementation RTCDataChannelTest

- (RTC_OBJC_TYPE(RTCDataChannel) *)channelFor:
    (const webrtc::scoped_refptr<FakeDataChannel> &)native {
  RTC_OBJC_TYPE(RTCPeerConnectionFactory) *factory = nil;
  return [[RTC_OBJC_TYPE(RTCDataChannel) alloc] initWithFactory:factory
                                              nativeDataChannel:native];
}

- (void)testNoDelegateNeverRegistersOrUnregisters {
  auto native = webrtc::make_ref_counted<FakeDataChannel>();
  @autoreleasepool {
    RTC_OBJC_TYPE(RTCDataChannel) *channel = [self channelFor:native];
    channel.delegate = nil;
    XCTAssertEqual(native->register_count.load(), 0);
  }
  XCTAssertEqual(native->register_count.load(), 0);
  XCTAssertEqual(native->unregister_count.load(), 0);
}

- (void)testRegistersOnceOnFirstDelegateAndKeepsRegistrationOnNil {
  auto native = webrtc::make_ref_counted<FakeDataChannel>();
  RTCDataChannelTestDelegate *first = [[RTCDataChannelTestDelegate alloc] init];
  @autoreleasepool {
    RTC_OBJC_TYPE(RTCDataChannel) *channel = [self channelFor:native];
    XCTAssertEqual(native->register_count.load(), 0);
    channel.delegate = first;
    XCTAssertEqual(native->register_count.load(), 1);
    channel.delegate = nil;
    XCTAssertEqual(native->unregister_count.load(), 0);

    native->Receive("dropped");
    channel.delegate = first;
    native->Receive("delivered");
    XCTAssertEqual(native->register_count.load(), 1);
  }
  XCTAssertEqual(native->unregister_count.load(), 1);
  XCTAssertEqualObjects(first.messages, (@[ @"delivered" ]));
}

- (void)testMessagesQueuedBeforeDelegateReachIt {
  auto native = webrtc::make_ref_counted<FakeDataChannel>();
  RTCDataChannelTestDelegate *delegate =
      [[RTCDataChannelTestDelegate alloc] init];
  RTC_OBJC_TYPE(RTCDataChannel) *channel = [self channelFor:native];
  native->Receive("1");
  native->Receive("2");
  channel.delegate = delegate;
  native->Receive("3");
  XCTAssertEqualObjects(delegate.messages, (@[ @"1", @"2", @"3" ]));
}

- (void)testReplacementDelegateGetsLaterMessages {
  auto native = webrtc::make_ref_counted<FakeDataChannel>();
  RTCDataChannelTestDelegate *first = [[RTCDataChannelTestDelegate alloc] init];
  RTCDataChannelTestDelegate *second =
      [[RTCDataChannelTestDelegate alloc] init];
  RTC_OBJC_TYPE(RTCDataChannel) *channel = [self channelFor:native];
  channel.delegate = first;
  native->Receive("1");
  channel.delegate = second;
  native->Receive("2");
  XCTAssertEqual(native->register_count.load(), 1);
  XCTAssertEqualObjects(first.messages, (@[ @"1" ]));
  XCTAssertEqualObjects(second.messages, (@[ @"2" ]));
}

- (void)testMessagesAfterDelegateDeallocatesAreDropped {
  auto native = webrtc::make_ref_counted<FakeDataChannel>();
  RTC_OBJC_TYPE(RTCDataChannel) *channel = [self channelFor:native];
  __weak RTCDataChannelTestDelegate *weakDelegate;
  @autoreleasepool {
    RTCDataChannelTestDelegate *delegate =
        [[RTCDataChannelTestDelegate alloc] init];
    weakDelegate = delegate;
    channel.delegate = delegate;
    native->Receive("1");
    XCTAssertEqualObjects(delegate.messages, (@[ @"1" ]));
  }
  XCTAssertNil(weakDelegate);
  XCTAssertNil(channel.delegate);
  native->Receive("2");
  XCTAssertEqual(native->register_count.load(), 1);
}

- (void)testFirstDelegateIsInPlaceWhenRegistrationStarts {
  auto native = webrtc::make_ref_counted<FakeDataChannel>();
  RTCDataChannelTestDelegate *delegate =
      [[RTCDataChannelTestDelegate alloc] init];
  RTC_OBJC_TYPE(RTCDataChannel) *channel = [self channelFor:native];
  __weak RTC_OBJC_TYPE(RTCDataChannel) *weakChannel = channel;
  __block id seen = nil;
  native->on_register = ^{
    seen = weakChannel.delegate;
  };
  channel.delegate = delegate;
  XCTAssertTrue(seen == delegate);
}

// Holds the registration that `first` starts on a background thread and sets
// `replacement` from another thread meanwhile. Only the test releases the
// hold, after the second setter returned or timed out, and it waits for both
// setters to finish before reading what they recorded. Returns whether the
// second setter returned while registration was held, and stores the delegate
// the channel had when registration started in `seen`.
- (BOOL)setDelegate:(RTCDataChannelTestDelegate *)replacement
    whileRegistering:(RTCDataChannelTestDelegate *)first
                  on:(RTC_OBJC_TYPE(RTCDataChannel) *)channel
              native:(const webrtc::scoped_refptr<FakeDataChannel> &)native
                seen:(id *)seen {
  __weak RTC_OBJC_TYPE(RTCDataChannel) *weakChannel = channel;
  dispatch_semaphore_t entered = dispatch_semaphore_create(0);
  dispatch_semaphore_t release = dispatch_semaphore_create(0);
  dispatch_semaphore_t firstDone = dispatch_semaphore_create(0);
  dispatch_semaphore_t replacementDone = dispatch_semaphore_create(0);
  __block id seenAtRegistration = nil;
  native->on_register = ^{
    seenAtRegistration = weakChannel.delegate;
    dispatch_semaphore_signal(entered);
    dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
  };
  dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
  dispatch_async(queue, ^{
    channel.delegate = first;
    dispatch_semaphore_signal(firstDone);
  });
  XCTAssertEqual(dispatch_semaphore_wait(entered, Timeout()),
                 0,
                 @"registration did not start");
  dispatch_async(queue, ^{
    channel.delegate = replacement;
    dispatch_semaphore_signal(replacementDone);
  });
  BOOL returned = dispatch_semaphore_wait(replacementDone, Timeout()) == 0;
  dispatch_semaphore_signal(release);
  BOOL finished = dispatch_semaphore_wait(firstDone, Timeout()) == 0 &&
      (returned || dispatch_semaphore_wait(replacementDone, Timeout()) == 0);
  XCTAssertTrue(finished, @"a setter did not finish after the release");
  *seen = finished ? seenAtRegistration : nil;
  return returned;
}

- (void)testDelegateSetDuringRegistrationReceivesQueuedMessages {
  auto native = webrtc::make_ref_counted<FakeDataChannel>();
  RTCDataChannelTestDelegate *first = [[RTCDataChannelTestDelegate alloc] init];
  RTCDataChannelTestDelegate *second =
      [[RTCDataChannelTestDelegate alloc] init];
  RTC_OBJC_TYPE(RTCDataChannel) *channel = [self channelFor:native];
  native->Receive("1");
  id seen = nil;
  BOOL returned = [self setDelegate:second
                   whileRegistering:first
                                 on:channel
                             native:native
                               seen:&seen];
  XCTAssertTrue(returned, @"the setter waited for a registration in progress");
  XCTAssertTrue(seen == first);
  XCTAssertEqual(native->register_count.load(), 1);
  XCTAssertEqual(first.messages.count, 0u);
  XCTAssertEqualObjects(second.messages, (@[ @"1" ]));
}

- (void)testNilSetDuringRegistrationDropsQueuedMessages {
  auto native = webrtc::make_ref_counted<FakeDataChannel>();
  RTCDataChannelTestDelegate *first = [[RTCDataChannelTestDelegate alloc] init];
  RTCDataChannelTestDelegate *later = [[RTCDataChannelTestDelegate alloc] init];
  RTC_OBJC_TYPE(RTCDataChannel) *channel = [self channelFor:native];
  native->Receive("1");
  id seen = nil;
  BOOL returned = [self setDelegate:nil
                   whileRegistering:first
                                 on:channel
                             native:native
                               seen:&seen];
  XCTAssertTrue(returned, @"the setter waited for a registration in progress");
  XCTAssertTrue(seen == first);
  XCTAssertEqual(first.messages.count, 0u);

  channel.delegate = later;
  native->Receive("2");
  XCTAssertEqual(native->register_count.load(), 1);
  XCTAssertEqualObjects(later.messages, (@[ @"2" ]));
}

@end
