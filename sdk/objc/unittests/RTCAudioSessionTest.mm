/*
 *  Copyright 2016 The WebRTC project authors. All Rights Reserved.
 *
 *  Use of this source code is governed by a BSD-style license
 *  that can be found in the LICENSE file in the root of the source
 *  tree. An additional intellectual property rights grant can be found
 *  in the file PATENTS.  All contributing project authors may
 *  be found in the AUTHORS file in the root of the source tree.
 */

#import <Foundation/Foundation.h>
#import <OCMock/OCMock.h>
#import <XCTest/XCTest.h>

#include "rtc_base/thread.h"
#include "test/gtest.h"

#include <vector>

#include "rtc_base/event.h"

#import "components/audio/RTCAudioSession+Private.h"

#import "components/audio/RTCAudioSession.h"
#import "components/audio/RTCAudioSessionConfiguration.h"

@interface RTC_OBJC_TYPE (RTCAudioSession)
(UnitTesting)

    @property(nonatomic, readonly)
        std::vector<__weak id<RTC_OBJC_TYPE(RTCAudioSessionDelegate)> >
            delegates;

- (instancetype)initWithAudioSession:(id)audioSession;
- (int)incrementActivationCount;
- (NSInteger)decrementActivationCount;
- (void)handleInterruptionNotification:(NSNotification *)notification;
- (void)handleMediaServicesWereLost:(NSNotification *)notification;
- (void)handleMediaServicesWereReset:(NSNotification *)notification;
- (void)handleApplicationDidBecomeActive:(NSNotification *)notification;

@end

@interface MockAVAudioSession : NSObject

@property(nonatomic, readwrite, assign) float outputVolume;

@end

@implementation MockAVAudioSession
@synthesize outputVolume = _outputVolume;
@end

// Records the activation changes RTCAudioSession makes on the system session.
@interface RecordingAVAudioSession : MockAVAudioSession

@property(nonatomic, readonly) NSMutableArray<NSNumber *> *setActiveCalls;
@property(nonatomic, readonly) NSMutableArray<NSNumber *> *setActiveOptions;
@property(nonatomic, strong) NSError *setActiveError;

- (BOOL)setActive:(BOOL)active
      withOptions:(AVAudioSessionSetActiveOptions)options
            error:(NSError **)outError;

@end

@implementation RecordingAVAudioSession

@synthesize setActiveCalls = _setActiveCalls;
@synthesize setActiveOptions = _setActiveOptions;
@synthesize setActiveError = _setActiveError;

- (instancetype)init {
  self = [super init];
  if (self) {
    _setActiveCalls = [NSMutableArray array];
    _setActiveOptions = [NSMutableArray array];
  }
  return self;
}

- (BOOL)setActive:(BOOL)active
      withOptions:(AVAudioSessionSetActiveOptions)options
            error:(NSError **)outError {
  [_setActiveCalls addObject:@(active)];
  [_setActiveOptions addObject:@(options)];
  if (_setActiveError) {
    if (outError) {
      *outError = _setActiveError;
    }
    return NO;
  }
  return YES;
}

@end

// Counts the interruption ends and media services events RTCAudioSession
// reports.
@interface RTCAudioSessionEventCounter
    : NSObject <RTC_OBJC_TYPE (RTCAudioSessionDelegate)>

@property(nonatomic, readonly) int interruptionEnds;
@property(nonatomic, readonly) int mediaServicesLosses;
@property(nonatomic, readonly) int mediaServicesResets;
@property(nonatomic, readonly) BOOL activeAtReset;

@end

@implementation RTCAudioSessionEventCounter

@synthesize interruptionEnds = _interruptionEnds;
@synthesize mediaServicesLosses = _mediaServicesLosses;
@synthesize mediaServicesResets = _mediaServicesResets;
@synthesize activeAtReset = _activeAtReset;

- (void)audioSessionDidEndInterruption:(RTC_OBJC_TYPE(RTCAudioSession) *)session
                   shouldResumeSession:(BOOL)shouldResumeSession {
  _interruptionEnds++;
}

- (void)audioSessionMediaServerTerminated:(RTC_OBJC_TYPE(RTCAudioSession) *)session {
  _mediaServicesLosses++;
}

- (void)audioSessionMediaServerReset:(RTC_OBJC_TYPE(RTCAudioSession) *)session {
  _mediaServicesResets++;
  _activeAtReset = session.isActive;
}

@end

static NSNotification *InterruptionNotification(AVAudioSessionInterruptionType type) {
  NSMutableDictionary *userInfo =
      [NSMutableDictionary dictionaryWithObject:@(type) forKey:AVAudioSessionInterruptionTypeKey];
  if (type == AVAudioSessionInterruptionTypeEnded) {
    userInfo[AVAudioSessionInterruptionOptionKey] = @(AVAudioSessionInterruptionOptionShouldResume);
  }
  return [NSNotification notificationWithName:AVAudioSessionInterruptionNotification
                                        object:nil
                                      userInfo:userInfo];
}

@interface RTCAudioSessionTestDelegate
    : NSObject <RTC_OBJC_TYPE (RTCAudioSessionDelegate)>

@property(nonatomic, readonly) float outputVolume;

@end

@implementation RTCAudioSessionTestDelegate

@synthesize outputVolume = _outputVolume;

- (instancetype)init {
  self = [super init];
  if (self) {
    _outputVolume = -1;
  }
  return self;
}

- (void)audioSessionDidBeginInterruption:
    (RTC_OBJC_TYPE(RTCAudioSession) *)session {
}

- (void)audioSessionDidEndInterruption:(RTC_OBJC_TYPE(RTCAudioSession) *)session
                   shouldResumeSession:(BOOL)shouldResumeSession {
}

- (void)audioSessionDidChangeRoute:(RTC_OBJC_TYPE(RTCAudioSession) *)session
                            reason:(AVAudioSessionRouteChangeReason)reason
                     previousRoute:
                         (AVAudioSessionRouteDescription *)previousRoute {
}

- (void)audioSessionMediaServerTerminated:
    (RTC_OBJC_TYPE(RTCAudioSession) *)session {
}

- (void)audioSessionMediaServerReset:(RTC_OBJC_TYPE(RTCAudioSession) *)session {
}

- (void)audioSessionShouldConfigure:(RTC_OBJC_TYPE(RTCAudioSession) *)session {
}

- (void)audioSessionShouldUnconfigure:
    (RTC_OBJC_TYPE(RTCAudioSession) *)session {
}

- (void)audioSession:(RTC_OBJC_TYPE(RTCAudioSession) *)audioSession
    didChangeOutputVolume:(float)outputVolume {
  _outputVolume = outputVolume;
}

@end

// A delegate that adds itself to the audio session on init and removes itself
// in its dealloc.
@interface RTCTestRemoveOnDeallocDelegate : RTCAudioSessionTestDelegate
@end

@implementation RTCTestRemoveOnDeallocDelegate

- (instancetype)init {
  self = [super init];
  if (self) {
    RTC_OBJC_TYPE(RTCAudioSession) *session =
        [RTC_OBJC_TYPE(RTCAudioSession) sharedInstance];
    [session addDelegate:self];
  }
  return self;
}

- (void)dealloc {
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [RTC_OBJC_TYPE(RTCAudioSession) sharedInstance];
  [session removeDelegate:self];
}

@end

@interface RTCAudioSessionTest : XCTestCase

@end

@implementation RTCAudioSessionTest

- (void)testAddAndRemoveDelegates {
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [RTC_OBJC_TYPE(RTCAudioSession) sharedInstance];
  NSMutableArray *delegates = [NSMutableArray array];
  const size_t count = 5;
  for (size_t i = 0; i < count; ++i) {
    RTCAudioSessionTestDelegate *delegate =
        [[RTCAudioSessionTestDelegate alloc] init];
    [session addDelegate:delegate];
    [delegates addObject:delegate];
    EXPECT_EQ(i + 1, session.delegates.size());
  }
  [delegates enumerateObjectsUsingBlock:^(
                 RTCAudioSessionTestDelegate *obj, NSUInteger idx, BOOL *stop) {
    [session removeDelegate:obj];
  }];
  EXPECT_EQ(0u, session.delegates.size());
}

- (void)testPushDelegate {
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [RTC_OBJC_TYPE(RTCAudioSession) sharedInstance];
  NSMutableArray *delegates = [NSMutableArray array];
  const size_t count = 2;
  for (size_t i = 0; i < count; ++i) {
    RTCAudioSessionTestDelegate *delegate =
        [[RTCAudioSessionTestDelegate alloc] init];
    [session addDelegate:delegate];
    [delegates addObject:delegate];
  }
  // Test that it gets added to the front of the list.
  RTCAudioSessionTestDelegate *pushedDelegate =
      [[RTCAudioSessionTestDelegate alloc] init];
  [session pushDelegate:pushedDelegate];
  EXPECT_TRUE(pushedDelegate == session.delegates[0]);

  // Test that it stays at the front of the list.
  for (size_t i = 0; i < count; ++i) {
    RTCAudioSessionTestDelegate *delegate =
        [[RTCAudioSessionTestDelegate alloc] init];
    [session addDelegate:delegate];
    [delegates addObject:delegate];
  }
  EXPECT_TRUE(pushedDelegate == session.delegates[0]);

  // Test that the next one goes to the front too.
  pushedDelegate = [[RTCAudioSessionTestDelegate alloc] init];
  [session pushDelegate:pushedDelegate];
  EXPECT_TRUE(pushedDelegate == session.delegates[0]);
}

// Tests that delegates added to the audio session properly zero out. This is
// checking an implementation detail (that vectors of __weak work as expected).
- (void)testZeroingWeakDelegate {
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [RTC_OBJC_TYPE(RTCAudioSession) sharedInstance];
  @autoreleasepool {
    // Add a delegate to the session. There should be one delegate at this
    // point.
    RTCAudioSessionTestDelegate *delegate =
        [[RTCAudioSessionTestDelegate alloc] init];
    [session addDelegate:delegate];
    EXPECT_EQ(1u, session.delegates.size());
    EXPECT_TRUE(session.delegates[0]);
  }
  // The previously created delegate should've de-alloced, leaving a nil ptr.
  EXPECT_FALSE(session.delegates[0]);
  RTCAudioSessionTestDelegate *delegate =
      [[RTCAudioSessionTestDelegate alloc] init];
  [session addDelegate:delegate];
  // On adding a new delegate, nil ptrs should've been cleared.
  EXPECT_EQ(1u, session.delegates.size());
  EXPECT_TRUE(session.delegates[0]);
}

// Tests that we don't crash when removing delegates in dealloc.
// Added as a regression test.
- (void)testRemoveDelegateOnDealloc {
  @autoreleasepool {
    RTCTestRemoveOnDeallocDelegate *delegate =
        [[RTCTestRemoveOnDeallocDelegate alloc] init];
    EXPECT_TRUE(delegate);
  }
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [RTC_OBJC_TYPE(RTCAudioSession) sharedInstance];
  EXPECT_EQ(0u, session.delegates.size());
}

- (void)testAudioSessionActivation {
  RTC_OBJC_TYPE(RTCAudioSession) *audioSession =
      [RTC_OBJC_TYPE(RTCAudioSession) sharedInstance];
  EXPECT_EQ(0, audioSession.activationCount);
  [audioSession audioSessionDidActivate:[AVAudioSession sharedInstance]];
  EXPECT_EQ(1, audioSession.activationCount);
  [audioSession audioSessionDidDeactivate:[AVAudioSession sharedInstance]];
  EXPECT_EQ(0, audioSession.activationCount);
}

// TODO(b/298960678): Fix crash when running the test on simulators.
- (void)DISABLED_testConfigureWebRTCSession {
  NSError *error = nil;

  void (^setActiveBlock)(NSInvocation *invocation) =
      ^(NSInvocation *invocation) {
        __autoreleasing NSError **retError;
        [invocation getArgument:&retError atIndex:4];
        *retError = [NSError
            errorWithDomain:@"AVAudioSession"
                       code:AVAudioSessionErrorCodeCannotInterruptOthers
                   userInfo:nil];
        BOOL failure = NO;
        [invocation setReturnValue:&failure];
      };

  id mockAVAudioSession = OCMPartialMock([AVAudioSession sharedInstance]);
  OCMStub([[mockAVAudioSession ignoringNonObjectArgs]
                setActive:YES
              withOptions:0
                    error:([OCMArg anyObjectRef])])
      .andDo(setActiveBlock);

  id mockAudioSession =
      OCMPartialMock([RTC_OBJC_TYPE(RTCAudioSession) sharedInstance]);
  OCMStub([mockAudioSession session]).andReturn(mockAVAudioSession);

  RTC_OBJC_TYPE(RTCAudioSession) *audioSession = mockAudioSession;
  EXPECT_EQ(0, audioSession.activationCount);
  [audioSession lockForConfiguration];
  // configureWebRTCSession is forced to fail in the above mock interface,
  // so activationCount should remain 0
  OCMExpect([[mockAVAudioSession ignoringNonObjectArgs]
                  setActive:YES
                withOptions:0
                      error:([OCMArg anyObjectRef])])
      .andDo(setActiveBlock);
  OCMExpect([mockAudioSession session]).andReturn(mockAVAudioSession);
  EXPECT_FALSE([audioSession configureWebRTCSession:&error]);
  EXPECT_EQ(0, audioSession.activationCount);

  id session = audioSession.session;
  EXPECT_EQ(session, mockAVAudioSession);
  EXPECT_EQ(NO, [mockAVAudioSession setActive:YES withOptions:0 error:&error]);
  [audioSession unlockForConfiguration];

  // The -Wunused-value is a workaround for
  // https://bugs.llvm.org/show_bug.cgi?id=45245
  _Pragma("clang diagnostic push")
      _Pragma("clang diagnostic ignored \"-Wunused-value\"");
  OCMVerify([mockAudioSession session]);
  OCMVerify([[mockAVAudioSession ignoringNonObjectArgs] setActive:YES
                                                      withOptions:0
                                                            error:&error]);
  OCMVerify([[mockAVAudioSession ignoringNonObjectArgs] setActive:NO
                                                      withOptions:0
                                                            error:&error]);
  _Pragma("clang diagnostic pop");

  [mockAVAudioSession stopMocking];
  [mockAudioSession stopMocking];
}

// TODO(b/298960678): Fix crash when running the test on simulators.
- (void)DISABLED_testConfigureWebRTCSessionWithoutLocking {
  NSError *error = nil;

  id mockAVAudioSession = OCMPartialMock([AVAudioSession sharedInstance]);
  id mockAudioSession =
      OCMPartialMock([RTC_OBJC_TYPE(RTCAudioSession) sharedInstance]);
  OCMStub([mockAudioSession session]).andReturn(mockAVAudioSession);

  RTC_OBJC_TYPE(RTCAudioSession) *audioSession = mockAudioSession;

  std::unique_ptr<webrtc::Thread> thread = webrtc::Thread::Create();
  EXPECT_TRUE(thread);
  EXPECT_TRUE(thread->Start());

  webrtc::Event waitLock;
  webrtc::Event waitCleanup;
  constexpr webrtc::TimeDelta timeout = webrtc::TimeDelta::Seconds(5);
  thread->PostTask([audioSession, &waitLock, &waitCleanup, timeout] {
    [audioSession lockForConfiguration];
    waitLock.Set();
    waitCleanup.Wait(timeout);
    [audioSession unlockForConfiguration];
  });

  waitLock.Wait(timeout);
  [audioSession setCategory:AVAudioSessionCategoryPlayAndRecord
                withOptions:0
                      error:&error];
  EXPECT_TRUE(error != nil);
  EXPECT_EQ(error.domain, RTC_CONSTANT_TYPE(RTCAudioSessionErrorDomain));
  EXPECT_EQ(error.code, RTC_CONSTANT_TYPE(RTCAudioSessionErrorLockRequired));
  waitCleanup.Set();
  thread->Stop();

  [mockAVAudioSession stopMocking];
  [mockAudioSession stopMocking];
}

// At activation count 0 the app manages the session's activation, so the
// system events leave it alone. Delegates still hear of every event.
- (void)testInterruptionEndAtActivationCountZeroDoesNotDeactivate {
  RecordingAVAudioSession *avSession = [[RecordingAVAudioSession alloc] init];
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [[RTC_OBJC_TYPE(RTCAudioSession) alloc] initWithAudioSession:avSession];
  RTCAudioSessionEventCounter *counter = [[RTCAudioSessionEventCounter alloc] init];
  [session addDelegate:counter];
  XCTAssertEqual(session.activationCount, 0);

  [session handleInterruptionNotification:InterruptionNotification(
                                              AVAudioSessionInterruptionTypeBegan)];
  [session handleInterruptionNotification:InterruptionNotification(
                                              AVAudioSessionInterruptionTypeEnded)];

  XCTAssertEqual(avSession.setActiveCalls.count, 0u);
  XCTAssertEqual(counter.interruptionEnds, 1);
  XCTAssertFalse(session.isInterrupted);
}

- (void)testMediaServicesEventsAtActivationCountZeroDoNotDeactivate {
  RecordingAVAudioSession *avSession = [[RecordingAVAudioSession alloc] init];
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [[RTC_OBJC_TYPE(RTCAudioSession) alloc] initWithAudioSession:avSession];
  RTCAudioSessionEventCounter *counter = [[RTCAudioSessionEventCounter alloc] init];
  [session addDelegate:counter];

  NSNotification *note = [NSNotification notificationWithName:@"" object:nil];
  [session handleMediaServicesWereLost:note];
  [session handleMediaServicesWereReset:note];

  XCTAssertEqual(avSession.setActiveCalls.count, 0u);
  XCTAssertEqual(counter.mediaServicesLosses, 1);
  XCTAssertEqual(counter.mediaServicesResets, 1);
}

- (void)testAppActiveWhileInterruptedAtActivationCountZeroDoesNotDeactivate {
  RecordingAVAudioSession *avSession = [[RecordingAVAudioSession alloc] init];
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [[RTC_OBJC_TYPE(RTCAudioSession) alloc] initWithAudioSession:avSession];
  RTCAudioSessionEventCounter *counter = [[RTCAudioSessionEventCounter alloc] init];
  [session addDelegate:counter];

  [session handleInterruptionNotification:InterruptionNotification(
                                              AVAudioSessionInterruptionTypeBegan)];
  [session handleApplicationDidBecomeActive:[NSNotification notificationWithName:@"" object:nil]];

  XCTAssertEqual(avSession.setActiveCalls.count, 0u);
  XCTAssertEqual(counter.interruptionEnds, 1);
  XCTAssertFalse(session.isInterrupted);
}

// An unbalanced deactivation takes the count below 0. That still means no
// activation through RTCAudioSession, so the session is left alone.
- (void)testInterruptionEndAtNegativeActivationCountDoesNotDeactivate {
  RecordingAVAudioSession *avSession = [[RecordingAVAudioSession alloc] init];
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [[RTC_OBJC_TYPE(RTCAudioSession) alloc] initWithAudioSession:avSession];
  [session decrementActivationCount];
  XCTAssertEqual(session.activationCount, -1);

  [session handleInterruptionNotification:InterruptionNotification(
                                              AVAudioSessionInterruptionTypeBegan)];
  [session handleInterruptionNotification:InterruptionNotification(
                                              AVAudioSessionInterruptionTypeEnded)];

  XCTAssertEqual(avSession.setActiveCalls.count, 0u);
}

// With an activation through RTCAudioSession, the session is activated again
// after the event, as before.
- (void)testInterruptionEndWithAnActivationReactivates {
  RecordingAVAudioSession *avSession = [[RecordingAVAudioSession alloc] init];
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [[RTC_OBJC_TYPE(RTCAudioSession) alloc] initWithAudioSession:avSession];
  [session incrementActivationCount];

  [session handleInterruptionNotification:InterruptionNotification(
                                              AVAudioSessionInterruptionTypeBegan)];
  [session handleInterruptionNotification:InterruptionNotification(
                                              AVAudioSessionInterruptionTypeEnded)];

  XCTAssertEqualObjects(avSession.setActiveCalls, @[ @YES ]);
  XCTAssertEqualObjects(avSession.setActiveOptions, @[ @0 ]);
  XCTAssertEqual(session.activationCount, 1);
  XCTAssertTrue(session.isActive);
}

- (void)testMediaServicesResetReactivatesBeforeNotifyingDelegates {
  RecordingAVAudioSession *avSession = [[RecordingAVAudioSession alloc] init];
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [[RTC_OBJC_TYPE(RTCAudioSession) alloc] initWithAudioSession:avSession];
  RTCAudioSessionEventCounter *counter =
      [[RTCAudioSessionEventCounter alloc] init];
  [session addDelegate:counter];
  [session incrementActivationCount];

  NSNotification *note = [NSNotification notificationWithName:@"" object:nil];
  [session handleMediaServicesWereReset:note];

  XCTAssertEqualObjects(avSession.setActiveCalls, @[ @YES ]);
  XCTAssertEqualObjects(avSession.setActiveOptions, @[ @0 ]);
  XCTAssertEqual(session.activationCount, 1);
  XCTAssertEqual(counter.mediaServicesResets, 1);
  XCTAssertTrue(counter.activeAtReset);
}

- (void)testMediaServicesResetStillNotifiesWhenReactivationFails {
  RecordingAVAudioSession *avSession = [[RecordingAVAudioSession alloc] init];
  avSession.setActiveError =
      [NSError errorWithDomain:@"AVAudioSession"
                          code:AVAudioSessionErrorCodeCannotInterruptOthers
                      userInfo:nil];
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [[RTC_OBJC_TYPE(RTCAudioSession) alloc] initWithAudioSession:avSession];
  RTCAudioSessionEventCounter *counter =
      [[RTCAudioSessionEventCounter alloc] init];
  [session addDelegate:counter];
  [session incrementActivationCount];

  NSNotification *note = [NSNotification notificationWithName:@"" object:nil];
  [session handleMediaServicesWereReset:note];

  XCTAssertEqualObjects(avSession.setActiveCalls, @[ @YES ]);
  XCTAssertEqualObjects(avSession.setActiveOptions, @[ @0 ]);
  XCTAssertEqual(session.activationCount, 1);
  XCTAssertEqual(counter.mediaServicesResets, 1);
  XCTAssertFalse(counter.activeAtReset);
  XCTAssertFalse(session.isActive);
}

- (void)testAppActiveWithoutInterruptionOnlyNotifies {
  RecordingAVAudioSession *avSession = [[RecordingAVAudioSession alloc] init];
  RTC_OBJC_TYPE(RTCAudioSession) *session =
      [[RTC_OBJC_TYPE(RTCAudioSession) alloc] initWithAudioSession:avSession];
  RTCAudioSessionEventCounter *counter =
      [[RTCAudioSessionEventCounter alloc] init];
  [session addDelegate:counter];
  [session incrementActivationCount];

  NSNotification *note = [NSNotification notificationWithName:@"" object:nil];
  [session handleApplicationDidBecomeActive:note];

  XCTAssertEqual(avSession.setActiveCalls.count, 0u);
  XCTAssertEqual(session.activationCount, 1);
  XCTAssertEqual(counter.interruptionEnds, 1);
}

- (void)testAudioVolumeDidNotify {
  MockAVAudioSession *mockAVAudioSession = [[MockAVAudioSession alloc] init];
  RTC_OBJC_TYPE(RTCAudioSession) *session = [[RTC_OBJC_TYPE(RTCAudioSession)
      alloc] initWithAudioSession:mockAVAudioSession];
  RTCAudioSessionTestDelegate *delegate =
      [[RTCAudioSessionTestDelegate alloc] init];
  [session addDelegate:delegate];

  float expectedVolume = 0.75;
  mockAVAudioSession.outputVolume = expectedVolume;

  EXPECT_EQ(expectedVolume, delegate.outputVolume);
}

@end

@interface RTC_OBJC_TYPE (RTCAudioSession)
(MediaServicesTesting)
- (void)handleMediaServicesWereLost:(NSNotification *)notification;
- (void)handleMediaServicesWereReset:(NSNotification *)notification;
- (void)updateAudioSessionAfterEvent;
@end

@interface MediaServicesAudioSession : MockAVAudioSession
@property(nonatomic, readonly) BOOL active;
@property(nonatomic, readonly) NSUInteger activationAttempts;
@property(nonatomic, readonly) NSUInteger deactivationAttempts;
@property(nonatomic, readonly) AVAudioSessionSetActiveOptions deactivationOptions;
@property(nonatomic, copy) BOOL (^activate)(void);
@property(nonatomic, copy) void (^didDeactivate)(void);
@end

@implementation MediaServicesAudioSession
@synthesize active = _active;
@synthesize activationAttempts = _activationAttempts;
@synthesize deactivationAttempts = _deactivationAttempts;
@synthesize deactivationOptions = _deactivationOptions;
@synthesize activate = _activate;
@synthesize didDeactivate = _didDeactivate;

- (BOOL)setActive:(BOOL)active
      withOptions:(AVAudioSessionSetActiveOptions)options
            error:(NSError **)outError {
  if (!active) {
    ++_deactivationAttempts;
    _deactivationOptions = options;
    if (_didDeactivate) _didDeactivate();
    _active = NO;
    return YES;
  }
  ++_activationAttempts;
  if (!_activate || _activate()) {
    _active = YES;
    return YES;
  }
  if (outError) {
    *outError =
        [NSError errorWithDomain:@"AVAudioSession"
                            code:AVAudioSessionErrorCodeCannotStartPlaying
                        userInfo:nil];
  }
  return NO;
}
@end

@interface RTCAudioSessionMediaServicesTest
    : XCTestCase <RTC_OBJC_TYPE (RTCAudioSessionDelegate)>
@end

@implementation RTCAudioSessionMediaServicesTest {
  MediaServicesAudioSession *_avSession;
  RTC_OBJC_TYPE(RTCAudioSession) *_session;
  NSNumber *_activeAtLoss;
  NSNumber *_activeAtReset;
  BOOL _resetOnRelease;
  NSMutableArray<NSNumber *> *_observedStates;
}

- (BOOL)setActive:(BOOL)active {
  [_session lockForConfiguration];
  BOOL success = [_session setActive:active error:nil];
  [_session unlockForConfiguration];
  return success;
}

- (void)setUp {
  [super setUp];
  _avSession = [[MediaServicesAudioSession alloc] init];
  _session = [[RTC_OBJC_TYPE(RTCAudioSession) alloc]
      initWithAudioSession:_avSession];
  [_session addDelegate:self];
  // Exercise the public API so both the count and the cached state are set.
  XCTAssertTrue([self setActive:YES]);
  XCTAssertTrue(_session.isActive);
  XCTAssertEqual(_session.activationCount, 1);
  XCTAssertEqual(_avSession.activationAttempts, 1u);
}

- (void)tearDown {
  [_session removeDelegate:self];
  _avSession.activate = nil;
  _avSession.didDeactivate = nil;
  for (int i = _session.activationCount; i > 0; --i) {
    [self setActive:NO];
  }
  _session = nil;
  _avSession = nil;
  [super tearDown];
}

- (void)audioSessionMediaServerTerminated:
    (RTC_OBJC_TYPE(RTCAudioSession) *)session {
  _activeAtLoss = @(session.isActive);
}

- (void)audioSessionMediaServerReset:(RTC_OBJC_TYPE(RTCAudioSession) *)session {
  _activeAtReset = @(session.isActive);
}

- (void)loseMediaServices {
  NSNotificationName name = AVAudioSessionMediaServicesWereLostNotification;
  [_session handleMediaServicesWereLost:
      [NSNotification notificationWithName:name object:_avSession]];
}

- (void)resetMediaServices {
  NSNotificationName name = AVAudioSessionMediaServicesWereResetNotification;
  [_session handleMediaServicesWereReset:
      [NSNotification notificationWithName:name object:_avSession]];
}

- (void)testFailedActivationOnLossInvalidatesCachedState {
  _avSession.activate = ^BOOL { return NO; };
  [self loseMediaServices];
  XCTAssertEqualObjects(_activeAtLoss, @NO);
  XCTAssertFalse(_session.isActive);
  XCTAssertEqual(_session.activationCount, 1);
  XCTAssertEqual(_avSession.activationAttempts, 2u);
}

- (void)testFailedResetWithoutLossAllowsRetry {
  _avSession.activate = ^BOOL { return NO; };
  [self resetMediaServices];
  XCTAssertEqualObjects(_activeAtReset, @NO);
  XCTAssertFalse(_session.isActive);
  XCTAssertEqual(_session.activationCount, 1);
  XCTAssertEqual(_avSession.activationAttempts, 2u);

  _avSession.activate = nil;
  XCTAssertTrue([self setActive:YES]);
  XCTAssertEqual(_avSession.activationAttempts, 3u);
  XCTAssertTrue(_session.isActive);
  XCTAssertEqual(_session.activationCount, 2);
}

- (void)testFailedRetryAfterLossAndResetDoesNotAcquireAnActivation {
  _avSession.activate = ^BOOL { return NO; };
  [self loseMediaServices];
  [self resetMediaServices];
  XCTAssertFalse([self setActive:YES]);
  XCTAssertEqual(_avSession.activationAttempts, 4u);
  XCTAssertFalse(_session.isActive);
  XCTAssertEqual(_session.activationCount, 1);
}

- (void)testSuccessfulResetAfterLossRestoresActiveStateBeforeNotification {
  _avSession.activate = ^BOOL { return NO; };
  [self loseMediaServices];
  _avSession.activate = nil;
  [self resetMediaServices];
  XCTAssertEqualObjects(_activeAtReset, @YES);
  XCTAssertEqual(_session.activationCount, 1);
  XCTAssertTrue(_session.isActive);
  XCTAssertTrue([self setActive:YES]);
  XCTAssertEqual(_avSession.activationAttempts, 3u);
  XCTAssertEqual(_session.activationCount, 2);
}

- (void)testExternalActivationDuringFailedResetWins {
  // Simulate an activation arriving while the system call is in flight.
  RTC_OBJC_TYPE(RTCAudioSession) *session = _session;
  _avSession.activate = ^BOOL {
    [session audioSessionDidActivate:session.session];
    return NO;
  };
  [self resetMediaServices];
  XCTAssertEqualObjects(_activeAtReset, @YES);
  XCTAssertTrue(_session.isActive);
  XCTAssertEqual(_session.activationCount, 2);
  XCTAssertEqual(_avSession.activationAttempts, 2u);
  [session audioSessionDidDeactivate:session.session];
  XCTAssertEqual(_session.activationCount, 1);
}

// Have the owner release on a worker before the system call returns.
// A notification handler must not hold the configuration lock here.
- (void)releaseDuringResetWithResult:(BOOL)result {
  RTC_OBJC_TYPE(RTCAudioSession) *session = _session;
  __block BOOL released = NO;
  __block BOOL completed = NO;
  _avSession.activate = ^BOOL {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      [session lockForConfiguration];
      released = [session setActive:NO error:nil];
      [session unlockForConfiguration];
      dispatch_semaphore_signal(done);
    });
    long timeout = dispatch_semaphore_wait(
        done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    completed = timeout == 0;
    return completed && result;
  };
  [self resetMediaServices];
  _avSession.activate = nil;
  XCTAssertTrue(completed && released);
}

- (void)testLastReleaseDuringSuccessfulResetDeactivatesOnce {
  [self releaseDuringResetWithResult:YES];
  XCTAssertEqual(_session.activationCount, 0);
  XCTAssertEqualObjects(_activeAtReset, @NO);
  XCTAssertFalse(_session.isActive);
  XCTAssertEqual(_avSession.deactivationAttempts, 1u);
  XCTAssertEqual(_avSession.deactivationOptions,
                 AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation);
  XCTAssertTrue([self setActive:YES]);
  XCTAssertEqual(_avSession.activationAttempts, 3u);
}

- (void)testLastReleaseDuringResetAfterFailedLoss {
  _avSession.activate = ^BOOL { return NO; };
  [self loseMediaServices];
  XCTAssertFalse(_session.isActive);
  [self releaseDuringResetWithResult:YES];
  XCTAssertEqual(_session.activationCount, 0);
  XCTAssertEqualObjects(_activeAtReset, @NO);
  XCTAssertEqual(_avSession.deactivationAttempts, 1u);
}

- (void)testLastReleaseDuringFailedResetDoesNotDeactivate {
  [self releaseDuringResetWithResult:NO];
  XCTAssertEqual(_session.activationCount, 0);
  XCTAssertEqualObjects(_activeAtReset, @NO);
  XCTAssertEqual(_avSession.deactivationAttempts, 0u);
}

- (void)testCleanupDoesNotWaitForConfigurationOnNotificationThread {
  XCTestExpectation *done = [self expectationWithDescription:@"release"];
  _avSession.didDeactivate = ^{ [done fulfill]; };
  RTC_OBJC_TYPE(RTCAudioSession) *session = _session;
  _avSession.activate = ^BOOL {
    [session setActive:NO error:nil];
    return YES;
  };
  // Simulate a reset delivered inside an existing configuration scope.
  [session lockForConfiguration];
  [self resetMediaServices];
  [session unlockForConfiguration];
  [self waitForExpectationsWithTimeout:3 handler:nil];
  XCTAssertEqual(_session.activationCount, 0);
  XCTAssertFalse(_session.isActive);
  XCTAssertEqual(_avSession.deactivationAttempts, 1u);
}

- (void)testAsyncCleanupSkippedAfterExplicitReacquireAndRelease {
  RTC_OBJC_TYPE(RTCAudioSession) *session = _session;
  _avSession.activate = ^BOOL {
    [session setActive:NO error:nil];
    return YES;
  };
  [session lockForConfiguration];
  [self resetMediaServices];
  _avSession.activate = nil;
  // A new explicit activation and release before unlock supersede the queued cleanup.
  XCTAssertTrue([session setActive:YES error:nil]);
  XCTAssertTrue([session setActive:NO error:nil]);
  XCTAssertEqual(_avSession.deactivationAttempts, 1u);
  [session unlockForConfiguration];

  XCTestExpectation *settled = [self expectationWithDescription:@"settled"];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC),
                 dispatch_get_main_queue(),
                 ^{
                   [session lockForConfiguration];
                   [session unlockForConfiguration];
                   [settled fulfill];
                 });
  [self waitForExpectationsWithTimeout:3 handler:nil];
  XCTAssertEqual(_avSession.deactivationAttempts, 1u);
  XCTAssertEqual(_session.activationCount, 0);
  XCTAssertFalse(_session.isActive);
  XCTAssertFalse(_avSession.active);
}

- (void)testNonFinalReleaseDuringResetKeepsRemainingActivation {
  XCTAssertTrue([self setActive:YES]);
  [self releaseDuringResetWithResult:YES];
  XCTAssertEqual(_session.activationCount, 1);
  XCTAssertEqualObjects(_activeAtReset, @YES);
  XCTAssertEqual(_avSession.deactivationAttempts, 0u);
}

- (void)testExternalDeactivationDuringSuccessfulResetWins {
  RTC_OBJC_TYPE(RTCAudioSession) *session = _session;
  XCTAssertTrue([self setActive:NO]);
  [session audioSessionDidActivate:session.session];
  _avSession.activate = ^BOOL {
    [session audioSessionDidDeactivate:session.session];
    return YES;
  };
  [self resetMediaServices];
  _avSession.activate = nil;
  XCTAssertEqualObjects(_activeAtReset, @NO);
  XCTAssertEqual(_session.activationCount, 0);
  // Only the explicit release above called the system.
  XCTAssertEqual(_avSession.deactivationAttempts, 1u);
  XCTAssertTrue([self setActive:YES]);
  XCTAssertEqual(_avSession.activationAttempts, 3u);
}

- (void)testExternalActivationAfterLastReleaseSupersedesCleanup {
  RTC_OBJC_TYPE(RTCAudioSession) *session = _session;
  _avSession.activate = ^BOOL {
    [session lockForConfiguration];
    [session setActive:NO error:nil];
    [session unlockForConfiguration];
    [session audioSessionDidActivate:session.session];
    return YES;
  };
  [self resetMediaServices];
  XCTAssertEqual(_session.activationCount, 1);
  XCTAssertEqualObjects(_activeAtReset, @YES);
  XCTAssertEqual(_avSession.deactivationAttempts, 0u);
  [session audioSessionDidDeactivate:session.session];
}

- (void)audioSession:(RTC_OBJC_TYPE(RTCAudioSession) *)session
        didSetActive:(BOOL)active {
  if (!active && _resetOnRelease) [self resetMediaServices];
}

- (void)testResetDuringFinalReleaseNotificationSeesNoOwner {
  _resetOnRelease = YES;
  XCTAssertTrue([self setActive:NO]);
  XCTAssertEqual(_session.activationCount, 0);
  XCTAssertEqualObjects(_activeAtReset, @NO);
  XCTAssertEqual(_avSession.activationAttempts, 1u);
  XCTAssertFalse(_avSession.active);
}

- (void)testResetCompletesAfterReleaseReacquireAndRelease {
  RTC_OBJC_TYPE(RTCAudioSession) *session = _session;
  __block BOOL first = YES;
  _avSession.activate = ^BOOL {
    if (first) {
      first = NO;
      [session lockForConfiguration];
      [session setActive:NO error:nil];
      [session setActive:YES error:nil];
      [session setActive:NO error:nil];
      [session unlockForConfiguration];
    }
    return YES;
  };
  [self resetMediaServices];
  XCTAssertEqual(_session.activationCount, 0);
  XCTAssertFalse(_session.isActive);
  XCTAssertFalse(_avSession.active);
  XCTAssertEqual(_avSession.activationAttempts, 3u);
  XCTAssertEqual(_avSession.deactivationAttempts, 2u);
}

// Simulate an external owner arriving after cleanup checked the count but
// before the system accepted deactivation.
- (void)activateDuringCleanupWithRestoreResult:(BOOL)result {
  RTC_OBJC_TYPE(RTCAudioSession) *session = _session;
  __block BOOL first = YES;
  _avSession.activate = ^BOOL {
    if (!first) return result;
    first = NO;
    [session lockForConfiguration];
    [session setActive:NO error:nil];
    [session unlockForConfiguration];
    return YES;
  };
  _avSession.didDeactivate = ^{
    [session audioSessionDidActivate:session.session];
  };
  [self resetMediaServices];
  _avSession.activate = nil;
  _avSession.didDeactivate = nil;
  XCTAssertEqual(_session.activationCount, 1);
  XCTAssertEqual(_avSession.activationAttempts, 3u);
  XCTAssertEqual(_avSession.deactivationAttempts, 1u);
  XCTAssertEqual(_session.isActive, result);
  XCTAssertEqual(_avSession.active, result);
}

- (void)testExternalActivationDuringCleanupIsRestored {
  [self activateDuringCleanupWithRestoreResult:YES];
  [_session audioSessionDidDeactivate:_session.session];
}

- (void)testFailedRestoreAllowsExplicitRetry {
  [self activateDuringCleanupWithRestoreResult:NO];
  XCTAssertTrue([self setActive:YES]);
  XCTAssertEqual(_avSession.activationAttempts, 4u);
  XCTAssertEqual(_session.activationCount, 2);
  [_session audioSessionDidDeactivate:_session.session];
}

- (void)testFailedRestorePreservesNewerSuccessfulRecovery {
  RTC_OBJC_TYPE(RTCAudioSession) *session = _session;
  _avSession.didDeactivate = ^{
    [session audioSessionDidActivate:session.session];
  };
  __block BOOL restoring = YES;
  _avSession.activate = ^BOOL {
    if (!restoring) return YES;
    restoring = NO;
    // An interruption ends before the failed restore returns.
    [session updateAudioSessionAfterEvent];
    return NO;
  };
  XCTAssertTrue([self setActive:NO]);
  XCTAssertEqual(_avSession.activationAttempts, 3u);
  XCTAssertEqual(_session.activationCount, 1);
  XCTAssertTrue(_session.isActive);
  XCTAssertTrue(_avSession.active);
  [session audioSessionDidDeactivate:session.session];
}

- (void)activateDuringEvent:(void (^)(void))event {
  XCTAssertTrue([self setActive:NO]);
  _avSession.activate = ^BOOL {
    event();
    return YES;
  };
  XCTAssertTrue([self setActive:YES]);
  _avSession.activate = nil;
  XCTAssertEqual(_session.activationCount, 1);
  XCTAssertFalse(_session.isActive);
  XCTAssertTrue(_avSession.active);
}

- (void)testLossDuringExplicitActivationInvalidatesItsResult {
  [self activateDuringEvent:^{
    [self loseMediaServices];
  }];
  XCTAssertTrue([self setActive:YES]);
  XCTAssertEqual(_avSession.activationAttempts, 3u);
}

- (void)testFinalReleaseAfterResetDuringExplicitActivation {
  [self activateDuringEvent:^{
    [self resetMediaServices];
  }];
  NSUInteger releases = _avSession.deactivationAttempts;
  XCTAssertTrue([self setActive:NO]);
  XCTAssertEqual(_avSession.deactivationAttempts, releases + 1);
  XCTAssertEqual(_session.activationCount, 0);
  XCTAssertFalse(_session.isActive);
  XCTAssertFalse(_avSession.active);
}

- (void)testFailedRetryPreservesReleaseAfterLossDuringExplicitActivation {
  [self activateDuringEvent:^{
    [self loseMediaServices];
  }];
  _avSession.activate = ^BOOL {
    return NO;
  };
  XCTAssertFalse([self setActive:YES]);
  XCTAssertEqual(_session.activationCount, 1);
  XCTAssertTrue([self setActive:NO]);
  XCTAssertFalse(_avSession.active);
  XCTAssertEqual(_session.activationCount, 0);
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
  [_observedStates addObject:change[NSKeyValueChangeNewKey]];
}

- (void)testActiveStateObserversSeeResetAndExternalChanges {
  _observedStates = [NSMutableArray array];
  [_session addObserver:self
             forKeyPath:@"isActive"
                options:NSKeyValueObservingOptionNew
                context:nil];
  [self resetMediaServices];
  [_session audioSessionDidDeactivate:_session.session];
  [_session audioSessionDidActivate:_session.session];
  [_session removeObserver:self forKeyPath:@"isActive"];
  XCTAssertEqualObjects(_observedStates, (@[ @NO, @YES, @NO, @YES ]));
}
@end
