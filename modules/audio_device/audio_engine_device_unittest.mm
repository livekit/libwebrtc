/*
 * Copyright 2026 LiveKit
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

#import <AVFAudio/AVFAudio.h>

#include <map>
#include <memory>
#include <string>
#include <vector>

#include "api/audio/audio_device.h"
#include "api/environment/environment_factory.h"
#include "api/make_ref_counted.h"
#include "api/scoped_refptr.h"
#include "modules/audio_device/audio_engine_device.h"
#include "test/run_loop.h"
#include "test/gmock.h"
#include "test/gtest.h"

// Drives AudioEngineDevice through the transitions that the observer hooks and
// the fault injector can make fail, and checks the hook order, the committed
// state and that no hook receives a nil engine. Tests that request device input
// reject setup before accessing the microphone. Skips without an output device.

namespace webrtc {
namespace {

using ::testing::ElementsAre;
using ::testing::IsEmpty;

constexpr int32_t kHookError = -1234;

class RecordingObserver : public AudioDeviceObserver {
 public:
  // Fails the next call of `hook` with kHookError.
  void FailOnce(const std::string& hook) { fail_once_[hook] = true; }

  std::vector<std::string> TakeCalls() {
    std::vector<std::string> calls;
    calls.swap(calls_);
    return calls;
  }

  int nil_engine_calls() const { return nil_engine_calls_; }

  void SetRecordSessionEvents(bool record) { record_session_events_ = record; }

  int32_t OnEngineDidCreate(AVAudioEngine* engine) override {
    return Record("DidCreate", engine);
  }
  int32_t OnEngineWillEnable(AVAudioEngine* engine, bool playout_enabled,
                             bool recording_enabled, bool voice_processing_enabled) override {
    return Record(Name("WillEnable", playout_enabled, recording_enabled), engine, "WillEnable");
  }
  int32_t OnEngineWillStart(AVAudioEngine* engine, bool playout_enabled,
                            bool recording_enabled) override {
    return Record(Name("WillStart", playout_enabled, recording_enabled), engine, "WillStart");
  }
  int32_t OnEngineDidStop(AVAudioEngine* engine, bool playout_enabled,
                          bool recording_enabled) override {
    return Record(Name("DidStop", playout_enabled, recording_enabled), engine, "DidStop");
  }
  int32_t OnEngineDidDisable(AVAudioEngine* engine, bool playout_enabled,
                             bool recording_enabled) override {
    return Record(Name("DidDisable", playout_enabled, recording_enabled), engine, "DidDisable");
  }
  int32_t OnEngineWillRelease(AVAudioEngine* engine) override {
    return Record("WillRelease", engine);
  }
  int32_t OnEngineWillConnectOutput(AVAudioEngine* engine, AVAudioNode* src, AVAudioNode* dst,
                                    AVAudioFormat* format, NSDictionary* context) override {
    return Record("WillConnectOutput", engine);
  }
  int32_t OnEngineWillConnectInput(AVAudioEngine* engine, AVAudioNode* src, AVAudioNode* dst,
                                   AVAudioFormat* format, NSDictionary* context) override {
    return Record("WillConnectInput", engine);
  }
  void OnAudioSessionInterruptionBegan(uint32_t reason) override {
    if (record_session_events_) {
      calls_.push_back("InterruptionBegan");
    }
  }
  void OnAudioSessionInterruptionEnded(bool should_resume) override {
    if (record_session_events_) {
      calls_.push_back(should_resume ? "InterruptionEnded(1)" : "InterruptionEnded(0)");
    }
  }
  void OnAudioSessionMediaServicesReset() override {
    if (record_session_events_) {
      calls_.push_back("MediaServicesReset");
    }
  }

 private:
  static std::string Name(const char* hook, bool playout, bool recording) {
    return std::string(hook) + "(" + (playout ? "1" : "0") + "," + (recording ? "1" : "0") + ")";
  }

  int32_t Record(const std::string& call, AVAudioEngine* engine, const std::string& hook = "") {
    const std::string key = hook.empty() ? call : hook;
    if (engine == nil) {
      nil_engine_calls_++;
      calls_.push_back(call + "[nil]");
    } else {
      calls_.push_back(call);
    }
    auto it = fail_once_.find(key);
    if (it != fail_once_.end() && it->second) {
      it->second = false;
      calls_.back() += "!";
      return kHookError;
    }
    return 0;
  }

  std::vector<std::string> calls_;
  std::map<std::string, bool> fail_once_;
  int nil_engine_calls_ = 0;
  bool record_session_events_ = false;
};

// Keep permission tests independent of the host's privacy settings. Tests
// simulating a grant reject a setup hook before opening the microphone.
class TestAudioEngineDevice : public AudioEngineDevice {
 public:
  using AudioEngineDevice::AudioEngineDevice;
  bool microphone_authorized = false;

  void StopEngineForConfigurationChangeTest() {
    [engine_device_for_testing() stop];
  }

  void TriggerConfigurationChange(AVAudioEngine* engine) {
    OnEngineConfigurationChange(engine);
  }

  AVAudioEngine* EngineDevice() const { return engine_device_for_testing(); }

  void SetMockRouteSnapshot(const RouteFormatSnapshot& snapshot) {
    mock_route_snapshot_ = snapshot;
  }

 private:
  bool IsMicrophonePermissionAuthorized() override { return microphone_authorized; }
  RouteFormatSnapshot QueryCurrentRouteFormatSnapshot() const override {
    if (mock_route_snapshot_.has_value()) {
      return *mock_route_snapshot_;
    }
    return AudioEngineDevice::QueryCurrentRouteFormatSnapshot();
  }

  std::optional<RouteFormatSnapshot> mock_route_snapshot_;
};

class AudioEngineDeviceTest : public ::testing::Test {
 protected:
  void SetUp() override {
    adm_ = make_ref_counted<TestAudioEngineDevice>(env_, /*voice_processing_bypassed=*/false);
    ASSERT_EQ(adm_->Init(), 0);
    adm_->SetObserver(&observer_);
  }

  void TearDown() override {
    adm_->SetFaultInjectorForTesting(nullptr);
    adm_ = nullptr;
    EXPECT_EQ(observer_.nil_engine_calls(), 0);
  }

  // Starts playout, or skips the test when the host has no output device.
  void StartPlayoutOrSkip() {
    int32_t init = adm_->InitPlayout();
    if (init == kAudioEnginePlayoutDeviceNotAvailableError) {
      GTEST_SKIP() << "No output device";
    }
    ASSERT_EQ(init, 0);
    ASSERT_EQ(adm_->StartPlayout(), 0);
    ASSERT_TRUE(adm_->IsEngineRunning());
    observer_.TakeCalls();
  }

  AudioEngineDevice::EngineState State() {
    AudioEngineDevice::EngineState state;
    adm_->GetEngineState(&state);
    return state;
  }

  // A default output device change recreates the engine while playout runs.
  int32_t RecreateForDefaultDeviceChange() {
    AudioEngineDevice::EngineState state = State();
    state.default_output_device_update_count++;
    return adm_->SetEngineState(state);
  }

  void FailEngineStartOnce() {
    auto remaining = std::make_shared<int>(1);
    adm_->SetFaultInjectorForTesting(
        [remaining](AudioEngineDevice::FaultPoint point) -> int32_t {
          if (point == AudioEngineDevice::FaultPoint::kStartEngine && *remaining > 0) {
            (*remaining)--;
            return kAudioEnginePlayoutStartError;
          }
          return 0;
        });
  }

  void ProcessPendingTasks() { run_loop_.Flush(); }

  // Makes the test thread the current thread, the ADM thread.
  test::RunLoop run_loop_;
  const Environment env_ = CreateEnvironment();
  scoped_refptr<TestAudioEngineDevice> adm_;
  RecordingObserver observer_;
};

TEST_F(AudioEngineDeviceTest, PlayoutStartAndStop) {
  int32_t init = adm_->InitPlayout();
  if (init == kAudioEnginePlayoutDeviceNotAvailableError) {
    GTEST_SKIP() << "No output device";
  }
  ASSERT_EQ(init, 0);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput"));

  ASSERT_EQ(adm_->StartPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("WillStart(1,0)"));
  EXPECT_TRUE(adm_->IsEngineRunning());
  EXPECT_TRUE(adm_->Playing());

  ASSERT_EQ(adm_->StopPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidStop(0,0)", "DidDisable(0,0)", "WillRelease"));
  EXPECT_FALSE(adm_->IsEngineRunning());
  EXPECT_FALSE(adm_->Playing());
}

// A failure before any step that stops or releases something rolls back and
// commits nothing.
TEST_F(AudioEngineDeviceTest, FailedEnableRollsBackAndCommitsNothing) {
  observer_.FailOnce("WillEnable");
  int32_t init = adm_->InitPlayout();
  if (init == kAudioEnginePlayoutDeviceNotAvailableError) {
    GTEST_SKIP() << "No output device";
  }
  EXPECT_EQ(init, kHookError);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)!", "WillRelease"));
  EXPECT_FALSE(adm_->PlayoutIsInitialized());
  EXPECT_FALSE(State().output_enabled);

  // The same request is retried.
  int32_t retry = adm_->InitPlayout();
  if (retry == kAudioEnginePlayoutDeviceNotAvailableError) {
    GTEST_SKIP() << "No output device";
  }
  ASSERT_EQ(retry, 0);
  ASSERT_EQ(adm_->StartPlayout(), 0);
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, FailedStartFromIdleRollsBackTheEnable) {
  int32_t init = adm_->InitPlayout();
  if (init == kAudioEnginePlayoutDeviceNotAvailableError) {
    GTEST_SKIP() << "No output device";
  }
  ASSERT_EQ(init, 0);
  observer_.TakeCalls();

  FailEngineStartOnce();
  EXPECT_EQ(adm_->StartPlayout(), kAudioEnginePlayoutStartError);
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("WillStart(1,0)"));
  EXPECT_FALSE(adm_->Playing());
  EXPECT_FALSE(adm_->IsEngineRunning());

  ASSERT_EQ(adm_->StartPlayout(), 0);
  EXPECT_TRUE(adm_->IsEngineRunning());
}

// The session interruption has ended even if the engine fails to resume.
TEST_F(AudioEngineDeviceTest, FailedRestartAtInterruptionEnd) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("DidStop(1,0)"));
  EXPECT_TRUE(adm_->IsInterrupted());

  FailEngineStartOnce();
  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("WillStart(1,0)", "DidDisable(0,0)", "WillRelease"));
  EXPECT_FALSE(adm_->IsInterrupted());
  EXPECT_FALSE(adm_->Playing());
  EXPECT_FALSE(adm_->IsEngineRunning());

  // A second failure must not strand playout waiting for another end.
  observer_.FailOnce("WillStart");
  EXPECT_EQ(RecreateForDefaultDeviceChange(), kHookError);
  EXPECT_FALSE(adm_->IsInterrupted());
  EXPECT_EQ(adm_->StartPlayout(), 0);
  EXPECT_TRUE(adm_->Playing());
  EXPECT_FALSE(adm_->IsInterrupted());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, DeniedMicrophoneLeavesPlayoutRunning) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  const auto before = State();
  EXPECT_EQ(adm_->InitAndStartRecording(), kAudioEngineErrorInsufficientDevicePermission);
  EXPECT_EQ(State(), before);
  EXPECT_TRUE(adm_->IsEngineRunning());
  EXPECT_EQ(adm_->SetInitRecordingPersistentMode(true),
            kAudioEngineErrorInsufficientDevicePermission);
  EXPECT_EQ(adm_->StartPlayout(), 0);
  EXPECT_EQ(State(), before);
  EXPECT_TRUE(adm_->Playing());
  EXPECT_FALSE(adm_->Recording());
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
}

TEST_F(AudioEngineDeviceTest, DeniedDeviceInputKeepsManualGraph) {
  ASSERT_EQ(adm_->SetManualRenderingMode(true), 0);
  ASSERT_EQ(adm_->InitRecording(), 0);
  const auto before = State();
  observer_.TakeCalls();
  EXPECT_EQ(adm_->SetManualRenderingMode(false), kAudioEngineErrorInsufficientDevicePermission);
  EXPECT_EQ(State(), before);
  EXPECT_TRUE(adm_->RecordingIsInitialized());
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
}

TEST_F(AudioEngineDeviceTest, DeniedMicrophoneDuringInterruptionKeepsPendingPlayout) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  FailEngineStartOnce();
  ASSERT_EQ(RecreateForDefaultDeviceChange(), kAudioEnginePlayoutStartError);
  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();
  observer_.TakeCalls();
  EXPECT_EQ(adm_->InitAndStartRecording(), kAudioEngineErrorInsufficientDevicePermission);
  EXPECT_FALSE(State().input_enabled);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_TRUE(adm_->IsEngineRunning());
  EXPECT_FALSE(adm_->Recording());
}

// Failures during an engine recreate, after the running engine was stopped and
// released. The previous state cannot be restored, so the module tears down,
// commits the requested state with a rebuild pending and returns the error.
// The next request, even the committed one, rebuilds the engine.
struct RecreateFailure {
  const char* name;
  const char* hook;  // nullptr: the engine start fails
  std::vector<std::string> calls;
};

class AudioEngineDeviceRecreateFailureTest
    : public AudioEngineDeviceTest,
      public ::testing::WithParamInterface<RecreateFailure> {
 protected:
  // Fails the recreate the way the test parameter says.
  void FailRecreate() {
    const RecreateFailure& failure = GetParam();
    if (failure.hook != nullptr) {
      observer_.FailOnce(failure.hook);
    } else {
      FailEngineStartOnce();
    }
    EXPECT_NE(RecreateForDefaultDeviceChange(), 0);
    EXPECT_EQ(observer_.TakeCalls(), failure.calls);
  }
};

TEST_P(AudioEngineDeviceRecreateFailureTest, CommitsTheRequestAndTearsDown) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  const uint32_t count_before = State().default_output_device_update_count;

  FailRecreate();

  // The requested state is committed, and the getters report that nothing runs.
  EXPECT_EQ(State().default_output_device_update_count, count_before + 1);
  EXPECT_TRUE(State().output_running);
  EXPECT_FALSE(adm_->Playing());
  EXPECT_FALSE(adm_->PlayoutIsInitialized());
  EXPECT_FALSE(adm_->IsEngineRunning());
}

TEST_P(AudioEngineDeviceRecreateFailureTest, IdenticalRequestRebuilds) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  FailRecreate();

  EXPECT_EQ(adm_->StartPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)"));
  EXPECT_TRUE(adm_->IsEngineRunning());
  EXPECT_TRUE(adm_->Playing());

  // Back to normal: a repeat is a no-op again.
  EXPECT_EQ(adm_->StartPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
}

TEST_P(AudioEngineDeviceRecreateFailureTest, RepeatingTheFailedRequestRebuilds) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  FailRecreate();

  // The failed request is committed, so sending the same state again is an
  // identical request.
  EXPECT_EQ(adm_->SetEngineState(State()), 0);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)"));
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_P(AudioEngineDeviceRecreateFailureTest, StopAfterFailureReleasesNothing) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  FailRecreate();

  // The engine is already released, and the observer was told about the
  // disable, so a stop has nothing left to report.
  EXPECT_EQ(adm_->StopPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_FALSE(adm_->Playing());

  ASSERT_EQ(adm_->InitPlayout(), 0);
  ASSERT_EQ(adm_->StartPlayout(), 0);
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_P(AudioEngineDeviceRecreateFailureTest, TerminateAfterFailure) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  FailRecreate();

  EXPECT_EQ(adm_->Terminate(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
}
INSTANTIATE_TEST_SUITE_P(
    ,
    AudioEngineDeviceRecreateFailureTest,
    ::testing::Values(
        // The rollback of the new engine reports the disable on that engine,
        // before its release.
        RecreateFailure{"EngineStart",
                        nullptr,
                        {"DidStop(1,0)", "WillRelease", "DidCreate", "WillConnectOutput",
                         "WillStart(1,0)", "DidDisable(0,0)", "WillRelease"}},
        RecreateFailure{"WillStart",
                        "WillStart",
                        {"DidStop(1,0)", "WillRelease", "DidCreate", "WillConnectOutput",
                         "WillStart(1,0)!", "DidDisable(0,0)", "WillRelease"}},
        RecreateFailure{"WillConnectOutput",
                        "WillConnectOutput",
                        {"DidStop(1,0)", "WillRelease", "DidCreate", "WillConnectOutput!",
                         "DidDisable(0,0)", "WillRelease"}},
        // No call follows a failed OnEngineDidCreate, and the old engine is
        // released, so no engine is left to report the disable with. The
        // observer keeps its enable, and the rebuild enables again.
        RecreateFailure{"DidCreate", "DidCreate", {"DidStop(1,0)", "WillRelease", "DidCreate!"}}),
    [](const ::testing::TestParamInfo<RecreateFailure>& info) { return info.param.name; });

TEST_F(AudioEngineDeviceTest, FailedRecreateAfterEnableReportsOnlyFullDisable) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  auto next = State();
  // Changing VP recreates the engine. Fail the output connection before
  // input setup, with voice processing disabled on the replacement.
  next.voice_processing_enabled = false;
  next.input_enabled = true;
  adm_->microphone_authorized = true;
  observer_.FailOnce("WillConnectOutput");
  ASSERT_EQ(adm_->SetEngineState(next), kHookError);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidStop(1,1)", "WillRelease", "DidCreate", "WillEnable(1,1)",
                          "WillConnectOutput!", "DidDisable(0,0)", "WillRelease"));
  EXPECT_FALSE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, TerminateDoesNotRebuildPendingRecording) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  adm_->microphone_authorized = true;
  observer_.FailOnce("WillEnable");
  ASSERT_EQ(adm_->InitAndStartRecording(), kHookError);
  ASSERT_TRUE(State().input_running);
  observer_.TakeCalls();

  // Reject any unintended rebuild before it can touch the microphone.
  observer_.FailOnce("DidCreate");
  observer_.FailOnce("WillEnable");
  EXPECT_EQ(adm_->Terminate(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_FALSE(State().IsAnyEnabled());
  EXPECT_FALSE(adm_->Initialized());
}

TEST_F(AudioEngineDeviceTest, TerminateClearsPendingPreparedInput) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  adm_->microphone_authorized = true;
  observer_.FailOnce("WillEnable");
  ASSERT_EQ(adm_->SetInitRecordingPersistentMode(true), kHookError);
  ASSERT_TRUE(State().input_enabled_persistent_mode);
  observer_.TakeCalls();

  observer_.FailOnce("DidCreate");
  observer_.FailOnce("WillEnable");
  EXPECT_EQ(adm_->Terminate(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_FALSE(State().input_enabled_persistent_mode);
  EXPECT_FALSE(State().IsAnyEnabled());
}

TEST_F(AudioEngineDeviceTest, FailedPlayoutRebuildHonorsStopRecording) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  adm_->microphone_authorized = true;
  observer_.FailOnce("WillEnable");
  ASSERT_EQ(adm_->InitAndStartRecording(), kHookError);
  ASSERT_TRUE(State().input_running);
  observer_.TakeCalls();

  // The remaining playout fails to rebuild. Retrying must not reopen input.
  observer_.FailOnce("WillStart");
  EXPECT_EQ(adm_->StopRecording(), kHookError);
  ASSERT_FALSE(State().input_enabled);
  EXPECT_FALSE(State().input_running);
  EXPECT_TRUE(State().output_running);
  observer_.TakeCalls();
  EXPECT_EQ(adm_->StartPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)"));
  EXPECT_TRUE(adm_->Playing());
  EXPECT_FALSE(adm_->Recording());
}

TEST_F(AudioEngineDeviceTest, FailedDemandSwapCancelsLastPendingRequest) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  FailEngineStartOnce();
  ASSERT_EQ(RecreateForDefaultDeviceChange(), kAudioEnginePlayoutStartError);

  auto swap = State();
  swap.output_enabled = swap.output_running = false;
  swap.input_enabled = swap.input_running = true;
  ASSERT_EQ(adm_->SetEngineState(swap), kAudioEngineErrorInsufficientDevicePermission);
  const auto idle = State();
  ASSERT_FALSE(idle.IsAnyEnabled());

  // An idle graph has nothing pending. A failed fresh request must roll
  // back the entire change, including the change to input availability.
  auto next = idle;
  next.output_enabled = true;
  next.input_available = false;
  observer_.FailOnce("WillEnable");
  EXPECT_EQ(adm_->SetEngineState(next), kHookError);
  EXPECT_EQ(State(), idle);
}

// A failed retry of an identical request leaves the rebuild pending.
TEST_F(AudioEngineDeviceTest, FailedRebuildKeepsTheRebuildPending) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  FailEngineStartOnce();
  EXPECT_EQ(RecreateForDefaultDeviceChange(), kAudioEnginePlayoutStartError);
  observer_.TakeCalls();

  observer_.FailOnce("WillStart");
  EXPECT_EQ(adm_->StartPlayout(), kHookError);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)!",
                          "DidDisable(0,0)", "WillRelease"));
  EXPECT_FALSE(adm_->Playing());
  EXPECT_FALSE(adm_->IsEngineRunning());

  EXPECT_EQ(adm_->StartPlayout(), 0);
  EXPECT_TRUE(adm_->IsEngineRunning());
}

// An interruption begin while a rebuild is pending starts nothing. The end
// rebuilds.
TEST_F(AudioEngineDeviceTest, InterruptionWhileRebuildPending) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  FailEngineStartOnce();
  EXPECT_EQ(RecreateForDefaultDeviceChange(), kAudioEnginePlayoutStartError);
  observer_.TakeCalls();

  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_TRUE(adm_->IsInterrupted());
  EXPECT_FALSE(adm_->IsEngineRunning());

  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_FALSE(adm_->IsEngineRunning());

  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)"));
  EXPECT_FALSE(adm_->IsInterrupted());
  EXPECT_TRUE(adm_->IsEngineRunning());

  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
}

TEST_F(AudioEngineDeviceTest, InterruptedRebuildWaitsForEndAndUsesLatestRequest) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  FailEngineStartOnce();
  ASSERT_EQ(RecreateForDefaultDeviceChange(), kAudioEnginePlayoutStartError);
  observer_.TakeCalls();

  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();
  auto invalid = State();
  invalid.input_running = true;
  EXPECT_NE(adm_->SetEngineState(invalid), 0);
  EXPECT_FALSE(State().input_running);
  EXPECT_EQ(adm_->SetAdvancedDucking(true), 0);
  EXPECT_TRUE(State().advanced_ducking);
  EXPECT_EQ(adm_->SetEngineAvailability(false, false), 0);
  EXPECT_EQ(adm_->SetEngineAvailability(true, true), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_FALSE(adm_->IsEngineRunning());
  EXPECT_FALSE(adm_->Playing());

  EXPECT_EQ(adm_->StopPlayout(), 0);
  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_FALSE(State().output_enabled);
  EXPECT_FALSE(adm_->IsInterrupted());
}

TEST_F(AudioEngineDeviceTest, FullDisableDuringDeviceChangeReleasesOnce) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  auto stopped = State();
  stopped.output_running = false;
  stopped.output_enabled = false;
  stopped.default_output_device_update_count++;
  ASSERT_EQ(adm_->SetEngineState(stopped), 0);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidStop(0,0)", "DidDisable(0,0)", "WillRelease"));
  EXPECT_FALSE(adm_->Playing());
  EXPECT_FALSE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, FailedRebuildAtEndDoesNotRestoreTheInterruption) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;
  FailEngineStartOnce();
  ASSERT_EQ(RecreateForDefaultDeviceChange(), kAudioEnginePlayoutStartError);
  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();

  observer_.FailOnce("WillStart");
  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_FALSE(adm_->IsInterrupted());
  EXPECT_FALSE(adm_->IsEngineRunning());
  EXPECT_FALSE(adm_->Playing());
  EXPECT_EQ(adm_->StartPlayout(), 0);
  EXPECT_TRUE(adm_->IsEngineRunning());
  EXPECT_FALSE(adm_->IsInterrupted());
}

// Keep both graphs stopped. Manual rendering enables its input graph for
// output as well, but never uses a hardware microphone.
TEST_F(AudioEngineDeviceTest, FailedSwitchToManualRebuildsOnIdenticalRequest) {
  int32_t init = adm_->InitPlayout();
  if (init == kAudioEnginePlayoutDeviceNotAvailableError) {
    GTEST_SKIP() << "No output device";
  }
  ASSERT_EQ(init, 0);
  observer_.TakeCalls();
  observer_.FailOnce("WillConnectInput");
  EXPECT_EQ(adm_->SetManualRenderingMode(true), kHookError);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidDisable(0,0)", "WillRelease", "DidCreate", "WillEnable(1,1)",
                          "WillConnectInput!", "DidDisable(0,0)", "WillRelease"));
  EXPECT_FALSE(adm_->PlayoutIsInitialized());
  EXPECT_TRUE(State().output_enabled);
  EXPECT_EQ(State().render_mode, AudioEngineDevice::RenderMode::Manual);

  ASSERT_EQ(adm_->SetManualRenderingMode(true), 0);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,1)", "WillConnectInput"));
  EXPECT_TRUE(adm_->PlayoutIsInitialized());
  ASSERT_EQ(adm_->Terminate(), 0);
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("DidDisable(0,0)", "WillRelease"));
}

TEST_F(AudioEngineDeviceTest, FailedSwitchToDeviceCanBeCancelled) {
  ASSERT_EQ(adm_->SetManualRenderingMode(true), 0);
  ASSERT_EQ(adm_->InitPlayout(), 0);
  observer_.TakeCalls();
  observer_.FailOnce("WillEnable");
  EXPECT_EQ(adm_->SetManualRenderingMode(false), kHookError);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidDisable(0,0)", "WillRelease", "DidCreate", "WillEnable(1,0)!",
                          "WillRelease"));
  EXPECT_FALSE(adm_->PlayoutIsInitialized());
  EXPECT_TRUE(State().output_enabled);
  EXPECT_EQ(State().render_mode, AudioEngineDevice::RenderMode::Device);

  EXPECT_EQ(adm_->StopPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_FALSE(State().output_enabled);
}

TEST_F(AudioEngineDeviceTest, FailedSwitchFromIdleDoesNotCommitNewDemand) {
  auto requested = State();
  requested.output_enabled = true;
  requested.render_mode = AudioEngineDevice::RenderMode::Manual;
  observer_.FailOnce("WillEnable");
  EXPECT_EQ(adm_->SetEngineState(requested), kHookError);
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("DidCreate", "WillEnable(1,1)!", "WillRelease"));
  EXPECT_FALSE(State().output_enabled);
  EXPECT_EQ(State().render_mode, AudioEngineDevice::RenderMode::Device);
}

TEST_F(AudioEngineDeviceTest, MediaServicesResetAutomaticRebuildsAndNotifiesObserverBeforeTeardown) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  EXPECT_EQ(adm_->GetMediaServicesResetRecoveryPolicy(),
            AudioDeviceModule::MediaServicesResetRecoveryPolicy::kAutomatic);
  observer_.SetRecordSessionEvents(true);
  adm_->OnMediaServicesReset();
  ProcessPendingTasks();

  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("MediaServicesReset", "DidStop(0,0)", "DidDisable(0,0)", "WillRelease",
                          "DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)"));
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
  EXPECT_EQ(adm_->RecoverAudioEngine(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
}

TEST_F(AudioEngineDeviceTest, MediaServicesResetAutomaticUsesSingleStartAttempt) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  FailEngineStartOnce();
  adm_->OnMediaServicesReset();
  ProcessPendingTasks();

  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidStop(0,0)", "DidDisable(0,0)", "WillRelease", "DidCreate",
                          "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)",
                          "DidDisable(0,0)", "WillRelease"));
  EXPECT_FALSE(adm_->Playing());
  EXPECT_FALSE(adm_->IsEngineRunning());

  EXPECT_EQ(adm_->RecoverAudioEngine(), 0);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)"));
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, MediaServicesResetManualDefersRebuildUntilRecoverAudioEngine) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  ASSERT_EQ(adm_->SetMediaServicesResetRecoveryPolicy(
                AudioDeviceModule::MediaServicesResetRecoveryPolicy::kManual),
            0);
  EXPECT_EQ(adm_->GetMediaServicesResetRecoveryPolicy(),
            AudioDeviceModule::MediaServicesResetRecoveryPolicy::kManual);
  observer_.SetRecordSessionEvents(true);

  adm_->OnMediaServicesReset();
  ProcessPendingTasks();

  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("MediaServicesReset", "DidStop(0,0)", "DidDisable(0,0)", "WillRelease"));
  EXPECT_FALSE(adm_->Playing());
  EXPECT_FALSE(adm_->PlayoutIsInitialized());
  EXPECT_FALSE(adm_->IsEngineRunning());

  // Other state transitions do not rebuild while manual reset recovery is pending.
  EXPECT_EQ(adm_->StartPlayout(), 0);
  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("InterruptionEnded(1)"));
  EXPECT_FALSE(adm_->IsEngineRunning());

  // Failed RecoverAudioEngine under manual policy keeps reset_pending_ set.
  FailEngineStartOnce();
  EXPECT_EQ(adm_->RecoverAudioEngine(), kAudioEnginePlayoutStartError);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)",
                          "DidDisable(0,0)", "WillRelease"));
  EXPECT_EQ(adm_->StartPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());

  // Successful RecoverAudioEngine rebuilds and clears reset_pending_.
  EXPECT_EQ(adm_->RecoverAudioEngine(), 0);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)"));
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());

  // Calling RecoverAudioEngine again is idempotent.
  EXPECT_EQ(adm_->RecoverAudioEngine(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
}

TEST_F(AudioEngineDeviceTest, MediaServicesResetManualClearedWhenDemandDrops) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  ASSERT_EQ(adm_->SetMediaServicesResetRecoveryPolicy(
                AudioDeviceModule::MediaServicesResetRecoveryPolicy::kManual),
            0);
  adm_->OnMediaServicesReset();
  ProcessPendingTasks();
  observer_.TakeCalls();

  // Stopping playout drops demand and clears pending reset state.
  EXPECT_EQ(adm_->StopPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_EQ(adm_->RecoverAudioEngine(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());

  // Subsequent playout starts normally.
  ASSERT_EQ(adm_->InitPlayout(), 0);
  ASSERT_EQ(adm_->StartPlayout(), 0);
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, MediaServicesResetWhileIdleNotifiesObserverWithoutRebuild) {
  observer_.SetRecordSessionEvents(true);
  adm_->OnMediaServicesReset();
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("MediaServicesReset"));
  EXPECT_FALSE(adm_->IsEngineRunning());
  EXPECT_EQ(adm_->RecoverAudioEngine(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
}

TEST_F(AudioEngineDeviceTest, InterruptionRecoveryAutomaticWhenShouldResumeHoldsOnFalseAndRecovers) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  EXPECT_EQ(adm_->GetInterruptionRecoveryPolicy(),
            AudioDeviceModule::InterruptionRecoveryPolicy::kAutomatic);
  ASSERT_EQ(adm_->SetInterruptionRecoveryPolicy(
                AudioDeviceModule::InterruptionRecoveryPolicy::kAutomaticWhenShouldResume),
            0);
  EXPECT_EQ(adm_->GetInterruptionRecoveryPolicy(),
            AudioDeviceModule::InterruptionRecoveryPolicy::kAutomaticWhenShouldResume);
  observer_.SetRecordSessionEvents(true);

  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("InterruptionBegan", "DidStop(1,0)"));
  EXPECT_TRUE(adm_->IsInterrupted());

  adm_->OnInterruptionEnd(false);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("InterruptionEnded(0)", "DidDisable(0,0)", "WillRelease"));
  EXPECT_FALSE(adm_->IsInterrupted());
  EXPECT_FALSE(adm_->Playing());
  EXPECT_FALSE(adm_->IsEngineRunning());

  // Subsequent state requests stay deferred while held.
  EXPECT_EQ(adm_->StartPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_FALSE(adm_->IsEngineRunning());

  // Failed RecoverAudioEngine preserves the interruption hold.
  FailEngineStartOnce();
  EXPECT_EQ(adm_->RecoverAudioEngine(), kAudioEnginePlayoutStartError);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)",
                          "DidDisable(0,0)", "WillRelease"));
  EXPECT_EQ(adm_->StartPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());

  // Successful RecoverAudioEngine rebuilds and clears the hold.
  EXPECT_EQ(adm_->RecoverAudioEngine(), 0);
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidCreate", "WillEnable(1,0)", "WillConnectOutput", "WillStart(1,0)"));
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, InterruptionRecoveryAutomaticWhenShouldResumeAutoResumesOnTrue) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  ASSERT_EQ(adm_->SetInterruptionRecoveryPolicy(
                AudioDeviceModule::InterruptionRecoveryPolicy::kAutomaticWhenShouldResume),
            0);
  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("DidStop(1,0)"));

  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("WillStart(1,0)"));
  EXPECT_FALSE(adm_->IsInterrupted());
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, InterruptionRecoveryManualHoldsEvenWhenShouldResumeTrue) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  ASSERT_EQ(adm_->SetInterruptionRecoveryPolicy(
                AudioDeviceModule::InterruptionRecoveryPolicy::kManual),
            0);
  observer_.SetRecordSessionEvents(true);

  // Spurious interruption end while not interrupted must not tear down a running engine.
  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("InterruptionEnded(1)"));
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());

  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("InterruptionBegan", "DidStop(1,0)"));
  EXPECT_TRUE(adm_->IsInterrupted());

  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("InterruptionEnded(1)", "DidDisable(0,0)", "WillRelease"));
  EXPECT_FALSE(adm_->IsInterrupted());
  EXPECT_FALSE(adm_->Playing());
  EXPECT_FALSE(adm_->IsEngineRunning());

  // Dropping demand clears the hold cleanly.
  EXPECT_EQ(adm_->StopPlayout(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_EQ(adm_->RecoverAudioEngine(), 0);
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());

  ASSERT_EQ(adm_->InitPlayout(), 0);
  ASSERT_EQ(adm_->StartPlayout(), 0);
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, ConfigurationChangeRecreatesStoppedEngineWithoutCyclingSession) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  adm_->StopEngineForConfigurationChangeTest();
  ASSERT_FALSE(adm_->IsEngineRunning());

  adm_->TriggerConfigurationChange(adm_->EngineDevice());
  ProcessPendingTasks();

  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidStop(1,0)", "WillRelease", "DidCreate", "WillConnectOutput",
                          "WillStart(1,0)"));
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, ConfigurationChangeCoalescesAndIgnoresStaleRunningOrInterrupted) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  // Ignored while the live engine is still running.
  adm_->TriggerConfigurationChange(adm_->EngineDevice());
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());

  // Stop the engine, then ignore a stale/unrelated engine notification.
  adm_->StopEngineForConfigurationChangeTest();
  AVAudioEngine* unrelated_engine = [[AVAudioEngine alloc] init];
  adm_->TriggerConfigurationChange(unrelated_engine);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());

  // Rapid notifications for the live engine coalesce into a single recreate.
  AVAudioEngine* live_engine = adm_->EngineDevice();
  adm_->TriggerConfigurationChange(live_engine);
  adm_->TriggerConfigurationChange(live_engine);
  adm_->TriggerConfigurationChange(live_engine);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidStop(1,0)", "WillRelease", "DidCreate", "WillConnectOutput",
                          "WillStart(1,0)"));
  EXPECT_TRUE(adm_->IsEngineRunning());

  // Ignored during an interruption.
  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();
  observer_.TakeCalls();
  adm_->TriggerConfigurationChange(adm_->EngineDevice());
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());

  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("WillStart(1,0)"));
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, ConfigurationChangePreservesPersistentRecordingMode) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  auto state = State();
  state.input_available = false;
  state.input_enabled_persistent_mode = true;
  ASSERT_EQ(adm_->SetEngineState(state), 0);
  observer_.TakeCalls();

  adm_->StopEngineForConfigurationChangeTest();
  adm_->TriggerConfigurationChange(adm_->EngineDevice());
  ProcessPendingTasks();

  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidStop(1,0)", "WillRelease", "DidCreate", "WillConnectOutput",
                          "WillStart(1,0)"));
  EXPECT_TRUE(State().input_enabled_persistent_mode);
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, ValidRouteChangeUnchangedSnapshotIsNoOp) {
  AudioEngineDevice::RouteFormatSnapshot snapshot;
  snapshot.session_sample_rate = 48000;
  snapshot.output_sample_rate = 48000;
  snapshot.output_channel_count = 2;
  snapshot.output_port_type = "BuiltInReceiver";
  adm_->SetMockRouteSnapshot(snapshot);

  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  adm_->OnValidRouteChange();
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, ValidRouteChangeSampleRateChangeRecreatesWithoutCyclingSession) {
  AudioEngineDevice::RouteFormatSnapshot bt_snapshot;
  bt_snapshot.session_sample_rate = 24000;
  bt_snapshot.output_sample_rate = 24000;
  bt_snapshot.output_channel_count = 1;
  bt_snapshot.input_sample_rate = 24000;
  bt_snapshot.input_channel_count = 1;
  bt_snapshot.output_port_type = "BluetoothHFP";
  bt_snapshot.input_port_type = "BluetoothHFP";
  adm_->SetMockRouteSnapshot(bt_snapshot);

  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  AudioEngineDevice::RouteFormatSnapshot speaker_snapshot = bt_snapshot;
  speaker_snapshot.session_sample_rate = 48000;
  speaker_snapshot.output_sample_rate = 48000;
  speaker_snapshot.output_channel_count = 2;
  speaker_snapshot.input_sample_rate = 48000;
  speaker_snapshot.output_port_type = "BuiltInSpeaker";
  speaker_snapshot.input_port_type = "MicrophoneBuiltIn";
  adm_->SetMockRouteSnapshot(speaker_snapshot);

  adm_->OnValidRouteChange();
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidStop(1,0)", "WillRelease", "DidCreate", "WillConnectOutput",
                          "WillStart(1,0)"));
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());

  // Repeated route notification with matching snapshot does not recreate again.
  adm_->OnValidRouteChange();
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
}

TEST_F(AudioEngineDeviceTest, ValidRouteChangeSameRatePortSwitchRecreatesWithoutCyclingSession) {
  AudioEngineDevice::RouteFormatSnapshot receiver_snapshot;
  receiver_snapshot.session_sample_rate = 48000;
  receiver_snapshot.output_sample_rate = 48000;
  receiver_snapshot.output_channel_count = 1;
  receiver_snapshot.input_sample_rate = 48000;
  receiver_snapshot.input_channel_count = 1;
  receiver_snapshot.output_port_type = "BuiltInReceiver";
  receiver_snapshot.input_port_type = "MicrophoneBuiltIn";
  adm_->SetMockRouteSnapshot(receiver_snapshot);

  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  AudioEngineDevice::RouteFormatSnapshot speaker_snapshot = receiver_snapshot;
  speaker_snapshot.output_port_type = "BuiltInSpeaker";
  adm_->SetMockRouteSnapshot(speaker_snapshot);

  adm_->OnValidRouteChange();
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidStop(1,0)", "WillRelease", "DidCreate", "WillConnectOutput",
                          "WillStart(1,0)"));
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

TEST_F(AudioEngineDeviceTest, ValidRouteChangeCoalescesAndIgnoresWhenInterruptedOrPending) {
  AudioEngineDevice::RouteFormatSnapshot initial_snapshot;
  initial_snapshot.session_sample_rate = 48000;
  initial_snapshot.output_sample_rate = 48000;
  initial_snapshot.output_channel_count = 1;
  initial_snapshot.output_port_type = "BuiltInReceiver";
  adm_->SetMockRouteSnapshot(initial_snapshot);

  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  AudioEngineDevice::RouteFormatSnapshot changed_snapshot = initial_snapshot;
  changed_snapshot.output_port_type = "BuiltInSpeaker";
  adm_->SetMockRouteSnapshot(changed_snapshot);

  // Burst of route changes coalesces into a single recreate.
  adm_->OnValidRouteChange();
  adm_->OnValidRouteChange();
  adm_->OnValidRouteChange();
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(),
              ElementsAre("DidStop(1,0)", "WillRelease", "DidCreate", "WillConnectOutput",
                          "WillStart(1,0)"));

  // Ignored while interrupted.
  adm_->OnInterruptionBegin(0);
  ProcessPendingTasks();
  observer_.TakeCalls();
  AudioEngineDevice::RouteFormatSnapshot bt_snapshot = changed_snapshot;
  bt_snapshot.output_port_type = "BluetoothHFP";
  adm_->SetMockRouteSnapshot(bt_snapshot);
  adm_->OnValidRouteChange();
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());

  adm_->OnInterruptionEnd(true);
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), ElementsAre("WillStart(1,0)"));
}

TEST_F(AudioEngineDeviceTest, ValidRouteChangeAfterInitialPlayoutUsesLiveOutputFormatSnapshot) {
  ASSERT_NO_FATAL_FAILURE(StartPlayoutOrSkip());
  if (IsSkipped()) return;

  adm_->OnValidRouteChange();
  ProcessPendingTasks();
  EXPECT_THAT(observer_.TakeCalls(), IsEmpty());
  EXPECT_TRUE(adm_->Playing());
  EXPECT_TRUE(adm_->IsEngineRunning());
}

}  // namespace
}  // namespace webrtc
