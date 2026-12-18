/*
 * Copyright 2024 LiveKit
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

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

#include "audio_engine_device.h"

#include <mach/mach_time.h>
#include <algorithm>
#include <cmath>
#include <ios>
#include <optional>
#include <sstream>
#include <utility>

#include "api/array_view.h"
#include "api/audio/audio_processing_options_resolver.h"
#include "api/task_queue/default_task_queue_factory.h"
#include "api/task_queue/pending_task_safety_flag.h"
#include "modules/audio_device/fine_audio_buffer.h"
#include "rtc_base/checks.h"
#include "rtc_base/logging.h"
#include "rtc_base/thread.h"
#include "rtc_base/thread_annotations.h"
#include "rtc_base/time_utils.h"

#if defined(WEBRTC_IOS)
#import "components/audio/RTCAudioSession+Private.h"
#import "components/audio/RTCAudioSession.h"
#import "components/audio/RTCAudioSessionConfiguration.h"
#import "components/audio/RTCNativeAudioSessionDelegateAdapter.h"
#endif

#if TARGET_OS_OSX
#import "./mac/audio_device_utils_mac.h"
#endif

namespace webrtc {

NSString* const kAudioEngineInputMixerNodeKey = @"_audio_engine_input_mixer_node_key";

#define LOGI() RTC_LOG(LS_INFO) << "AudioEngineDevice::"
#define LOGE() RTC_LOG(LS_ERROR) << "AudioEngineDevice::"
#define LOGW() RTC_LOG(LS_WARNING) << "AudioEngineDevice::"
#define LOGV() RTC_LOG(LS_VERBOSE) << "AudioEngineDevice::"

const UInt16 kFixedPlayoutDelayEstimate = 0;
const UInt16 kFixedRecordDelayEstimate = 0;
const UInt16 kStartEngineMaxRetries = 10;  // Maximum blocking 1sec.
const useconds_t kStartEngineRetryDelayMs = 100;

const size_t kMaximumFramesPerBuffer = 3072;
const size_t kAudioSampleSize = 2;  // Signed 16-bit integer

namespace {

// Whether the coupled Apple VPIO path is currently active for `state`. Shared by
// the validation context and the platform-path resolver below so the two cannot
// drift.
bool EngineStateEchoNoisePlatformPathIsActive(const AudioEngineDevice::EngineState &state) {
  return state.voice_processing_enabled && !state.voice_processing_bypassed &&
         (state.built_in_aec_enabled || state.built_in_ns_enabled);
}

// AEC and NS share AVAudioInputNode.voiceProcessingBypassed (one VPIO bypass
// knob), so keep bypass coupled to the AEC/NS component requests to stay in a
// realizable OS state. AGC has a separate switch that only takes effect while
// this shared path is on.
// [[maybe_unused]]: the only callers (EnableBuiltInAEC/NS) compile out on the
// simulator, where the built-in path is unavailable.
[[maybe_unused]] void RecomputeVoiceProcessingBypassFromComponents(AudioEngineDevice::EngineState &state) {
  const bool use_vpio = state.built_in_aec_enabled || state.built_in_ns_enabled;
  state.voice_processing_bypassed = !use_vpio;
}

AudioEngineDevice::EngineState SetVoiceProcessingPathEnabled(AudioEngineDevice::EngineState state, bool enabled) {
  state.voice_processing_enabled = enabled;
  if (enabled) {
    // Creating a fresh VPIO path should start unbypassed. Component intent is
    // still owned by EnableBuiltInAEC, EnableBuiltInNS, and EnableBuiltInAGC.
    state.voice_processing_bypassed = false;
  } else {
    // Disabling voice processing removes Apple's built-in processing path
    // entirely. Clear component requests so diagnostics do not report stale
    // Apple AEC, NS, or AGC state while the path is absent.
    state.voice_processing_bypassed = true;
    state.voice_processing_agc_enabled = false;
    state.built_in_aec_enabled = false;
    state.built_in_ns_enabled = false;
  }
  return state;
}

AudioProcessingOptionsValidationContext AudioProcessingValidationContextForEngineState(
    const AudioEngineDevice::EngineState &state) {
  AudioProcessingOptionsValidationContext context;
  context.topology = AudioDeviceModule::PlatformAudioProcessingTopology::kEchoCancellationAndNoiseSuppressionCoupled;
  // Availability includes the app-level policy. If the app has disallowed Apple
  // VPIO, automatic mode must fall back to WebRTC software processing and
  // platform mode must be rejected. Mirrors
  // AudioEngineDevice::PlatformVoiceProcessingPathIsAvailable().
#if TARGET_OS_SIMULATOR
  const bool path_available = false;
#else
  const bool path_available = state.platform_voice_processing_allowed;
#endif
  context.is_echo_noise_platform_path_available = path_available;
  context.is_echo_cancellation_platform_available = path_available;
  context.is_noise_suppression_platform_available = path_available;
  context.is_auto_gain_control_platform_available = path_available;
  context.is_echo_noise_platform_path_active = EngineStateEchoNoisePlatformPathIsActive(state);
  return context;
}

AudioEngineDevice::EngineState ApplyAudioProcessingOptionsToEngineState(AudioEngineDevice::EngineState state,
                                                                        const AudioOptions &options) {
  AudioProcessingOptionsValidationContext validation_context = AudioProcessingValidationContextForEngineState(state);
  AudioProcessingOptionsResult validation = ValidateAudioProcessingOptions(options, validation_context);
  if (!validation.ok()) {
    // The seed path only prepares Apple VPIO state before capture starts. The
    // track or voice-engine path owns API-level rejection. If invalid options
    // reach ADM directly, leave the requested ADM state unchanged and let
    // recording continue.
    LOGW() << "Skipping audio processing seed: " << validation.message;
    return state;
  }

  CoupledAudioProcessingPathResolution resolution =
      ResolveCoupledAudioProcessingPath(options, [&state] { return EngineStateEchoNoisePlatformPathIsActive(state); });

  // Only seed the platform path when the options resolve to it AND the device can
  // provide it. If the path is unavailable (e.g. simulator), keep it off and let
  // WebRTC APM handle automatic fallback later. Mirrors the runtime apply gate
  // (path_available && should_use_echo_noise_platform_path).
  const bool should_seed_platform_path =
      validation_context.is_echo_noise_platform_path_available && resolution.should_use_echo_noise_platform_path;

  if (resolution.has_echo_or_noise_option) {
    // Seed Apple VPIO before the first engine start. The sender applies the full
    // APM config later, but waiting until then starts capture with ADM defaults
    // and can immediately recreate the engine. An automatic/platform AEC/NS
    // request seeds the VPIO path on even if it was previously disabled, unless
    // the app-level platform voice-processing policy has disallowed it.
    state = SetVoiceProcessingPathEnabled(state, should_seed_platform_path);
  }

  if (options.auto_gain_control.has_value()) {
    state.voice_processing_agc_enabled = should_seed_platform_path && resolution.auto_gain_control_wants_platform;
  }
  return state;
}

}  // namespace

// Maps AudioDuckingLevel to AVAudioVoiceProcessingOtherAudioDuckingLevel.
// Uses explicit mapping to avoid assuming integer values match between enums.
// Not available on tvOS.
#if !TARGET_OS_TV
API_AVAILABLE(ios(17.0), macos(14.0), macCatalyst(17.0), visionos(1.0))
AVAudioVoiceProcessingOtherAudioDuckingLevel ToAVDuckingLevel(
    AudioEngineDevice::AudioDuckingLevel level) {
  switch (level) {
    case AudioEngineDevice::AudioDuckingLevelDefault:
      return AVAudioVoiceProcessingOtherAudioDuckingLevelDefault;
    case AudioEngineDevice::AudioDuckingLevelMin:
      return AVAudioVoiceProcessingOtherAudioDuckingLevelMin;
    case AudioEngineDevice::AudioDuckingLevelMid:
      return AVAudioVoiceProcessingOtherAudioDuckingLevelMid;
    case AudioEngineDevice::AudioDuckingLevelMax:
      return AVAudioVoiceProcessingOtherAudioDuckingLevelMax;
  }
}
#endif

AudioEngineDevice::AudioEngineDevice(const Environment& env, bool voice_processing_bypassed)
    : task_queue_factory_(CreateDefaultTaskQueueFactory()), initialized_(false) {
  LOGI() << "voice_processing_bypassed " << voice_processing_bypassed;

  thread_ = webrtc::Thread::Current();
  audio_device_buffer_.reset(new webrtc::AudioDeviceBuffer(env));

#if defined(WEBRTC_IOS)
  audio_session_observer_ =
      [[RTC_OBJC_TYPE(RTCNativeAudioSessionDelegateAdapter) alloc] initWithObserver:this];
  // Subscribe to audio session events.
  RTC_OBJC_TYPE(RTCAudioSession)* session = [RTC_OBJC_TYPE(RTCAudioSession) sharedInstance];
  [session addDelegate:audio_session_observer_];
#endif

  mach_timebase_info_data_t tinfo;
  mach_timebase_info(&tinfo);
  machTickUnitsToNanoseconds_ = (double)tinfo.numer / tinfo.denom;

  // Manual rendering formats are fixed to 48k for now.
  manual_render_rtc_format_ = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                                               sampleRate:48000
                                                                 channels:1
                                                              interleaved:YES];

  // Initial engine state
  engine_state_.voice_processing_bypassed = voice_processing_bypassed;
  engine_state_.built_in_aec_enabled = !voice_processing_bypassed;
  engine_state_.built_in_ns_enabled = !voice_processing_bypassed;
  engine_state_.voice_processing_agc_enabled = !voice_processing_bypassed;
}

bool AudioEngineDevice::IsStopOnMuteModeEnabled() const {
  return false;
}

AudioEngineDevice::~AudioEngineDevice() {
  RTC_DCHECK_RUN_ON(thread_);

  safety_->SetNotAlive();
#if TARGET_OS_OSX
  default_device_update_safety_->SetNotAlive();
#endif

  Terminate();

#if defined(WEBRTC_IOS)
  RTC_OBJC_TYPE(RTCAudioSession)* session = [RTC_OBJC_TYPE(RTCAudioSession) sharedInstance];
  [session removeDelegate:audio_session_observer_];
  audio_session_observer_ = nil;
#endif
}

#if TARGET_OS_OSX
OSStatus AudioEngineDevice::objectListenerProc(AudioObjectID objectId, UInt32 numberAddresses,
                                               const AudioObjectPropertyAddress addresses[],
                                               void* clientData) {
  AudioEngineDevice* ptrThis = (AudioEngineDevice*)clientData;
  RTC_DCHECK(ptrThis != NULL);

  // ptrThis->implObjectListenerProc(objectId, numberAddresses, addresses);

  for (const AudioObjectPropertyAddress& address :
       webrtc::ArrayView<const AudioObjectPropertyAddress>(addresses, numberAddresses)) {
    ptrThis->HandleDeviceListenerEvent(address.mSelector);
  }

  return 0;
}

void AudioEngineDevice::HandleDeviceListenerEvent(AudioObjectPropertySelector selector) {
  thread_->PostTask(SafeTask(safety_, [this, selector] {
    RTC_DCHECK_RUN_ON(thread_);

    if (selector == kAudioHardwarePropertyDevices) {
      auto old_input_device_ids = input_device_ids_;
      auto old_output_device_ids = output_device_ids_;
      UpdateAllDeviceIDs();
      // Check if device ids updated
      if (old_output_device_ids != output_device_ids_ ||
          old_input_device_ids != input_device_ids_) {
        LOGI() << "Did update devices";

        // One unplug can remove both sides. Rebuilding between the two
        // updates would try to bind the other side to a missing device.
        auto missing = [](const auto& ids, AudioObjectID id) {
          return id != kAudioObjectUnknown && std::find(ids.begin(), ids.end(), id) == ids.end();
        };
        const bool reset_output = missing(output_device_ids_, engine_state_.output_device_id);
        const bool reset_input = missing(input_device_ids_, engine_state_.input_device_id);
        if (reset_output || reset_input) {
          int32_t result = ModifyEngineState([reset_output, reset_input](EngineState state) {
            if (reset_output) state.output_device_id = kAudioObjectUnknown;
            if (reset_input) state.input_device_id = kAudioObjectUnknown;
            return state;
          });
          if (result != 0) {
            LOGE() << "Failed to reset missing device IDs, error: " << result;
          }
        }

        if (observer_) {
          observer_->OnDevicesUpdated();
        }
      }
    } else if (selector == kAudioHardwarePropertyDefaultOutputDevice ||
               selector == kAudioHardwarePropertyDefaultInputDevice) {
      // Cancel any pending updates
      default_device_update_safety_->SetNotAlive();
      default_device_update_safety_ = PendingTaskSafetyFlag::Create();

      // Schedule a new debounced update
      thread_->PostDelayedTask(
          SafeTask(default_device_update_safety_,
                   [this, selector] {
                     RTC_DCHECK_RUN_ON(thread_);
                     LOGI() << "Processing debounced default device update for selector: "
                            << selector;

                     if (selector == kAudioHardwarePropertyDefaultOutputDevice) {
                       LOGI() << "Did update default output device";
                       int32_t result = ModifyEngineState([](EngineState state) -> EngineState {
                         state.default_output_device_update_count++;
                         return state;
                       });
                       if (result != 0) {
                         LOGE() << "Failed to update default output device update count, error: "
                                << result;
                       }
                     } else if (selector == kAudioHardwarePropertyDefaultInputDevice) {
                       LOGI() << "Did update default input device";
                       int32_t result = ModifyEngineState([](EngineState state) -> EngineState {
                         state.default_input_device_update_count++;
                         return state;
                       });
                       if (result != 0) {
                         LOGE() << "Failed to update default input device update count, error: "
                                << result;
                       }
                     }
                   }),
          TimeDelta::Millis(kDefaultDeviceUpdateDebounceMs));
    }
  }));
}

#endif

// MARK: - Main life cycle

bool AudioEngineDevice::Initialized() const {
  LOGI() << "Initialized";
  RTC_DCHECK_RUN_ON(thread_);

  return initialized_;
}

int32_t AudioEngineDevice::Init() {
  LOGI() << "Init";
  RTC_DCHECK_RUN_ON(thread_);

  if (initialized_) {
    LOGW() << "Init: Already initialized";
    return 0;
  }

#if defined(WEBRTC_IOS)
  RTC_OBJC_TYPE(RTCAudioSessionConfiguration)* config =
      [RTC_OBJC_TYPE(RTCAudioSessionConfiguration) webRTCConfiguration];
  playout_parameters_.reset(config.sampleRate, config.outputNumberOfChannels);
  record_parameters_.reset(config.sampleRate, config.inputNumberOfChannels);
#endif

#if TARGET_OS_OSX
  // Setting RunLoop to NULL here instructs HAL to manage its own thread for
  // notifications. This was the default behaviour on OS X 10.5 and earlier,
  // but now must be explicitly specified. HAL would otherwise try to use the
  // main thread to issue notifications.
  AudioObjectPropertyAddress propertyAddress = {kAudioHardwarePropertyRunLoop,
                                                kAudioObjectPropertyScopeGlobal,
                                                kAudioObjectPropertyElementMain};

  CFRunLoopRef runLoop = NULL;
  UInt32 size = sizeof(CFRunLoopRef);
  OSStatus err = noErr;

  err = AudioObjectSetPropertyData(kAudioObjectSystemObject, &propertyAddress, 0, NULL, size,
                                   &runLoop);
  if (err != noErr) {
    LOGE() << "AudioObjectSetPropertyData failed with error: " << err;
    return kAudioEngineInitError;
  }

  // Listen for any device changes.
  propertyAddress.mSelector = kAudioHardwarePropertyDevices;
  err = AudioObjectAddPropertyListener(kAudioObjectSystemObject, &propertyAddress,
                                       &objectListenerProc, this);
  if (err != noErr) {
    LOGE() << "AudioObjectAddPropertyListener failed with error: " << err;
    return kAudioEngineInitError;
  }

  // Listen for default output device change.
  propertyAddress.mSelector = kAudioHardwarePropertyDefaultOutputDevice;
  err = AudioObjectAddPropertyListener(kAudioObjectSystemObject, &propertyAddress,
                                       &objectListenerProc, this);
  if (err != noErr) {
    LOGE() << "AudioObjectAddPropertyListener failed with error: " << err;
    return kAudioEngineInitError;
  }

  // Listen for default input device change.
  propertyAddress.mSelector = kAudioHardwarePropertyDefaultInputDevice;
  err = AudioObjectAddPropertyListener(kAudioObjectSystemObject, &propertyAddress,
                                       &objectListenerProc, this);
  if (err != noErr) {
    LOGE() << "AudioObjectAddPropertyListener failed with error: " << err;
    return kAudioEngineInitError;
  }

  UpdateAllDeviceIDs();
#endif

  initialized_ = true;
  return 0;
}

int32_t AudioEngineDevice::Terminate() {
  LOGI() << "Terminate";
  RTC_DCHECK_RUN_ON(thread_);
  if (!initialized_) {
    return 0;
  }

#if TARGET_OS_OSX
  // Remove listeners for global scope.
  AudioObjectPropertyAddress propertyAddress = {
      kAudioHardwarePropertyDevices,    // selector
      kAudioObjectPropertyScopeGlobal,  // scope
      kAudioObjectPropertyElementMain   // element
  };

  OSStatus err = noErr;
  err = AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &propertyAddress,
                                          &objectListenerProc, this);
  if (err != noErr) {
    LOGE() << "AudioObjectRemovePropertyListener failed with error: " << err;
    return kAudioEngineTerminateError;
  }

  propertyAddress.mSelector = kAudioHardwarePropertyDefaultOutputDevice;
  err = AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &propertyAddress,
                                          &objectListenerProc, this);
  if (err != noErr) {
    LOGE() << "AudioObjectRemovePropertyListener failed with error: " << err;
    return kAudioEngineTerminateError;
  }

  propertyAddress.mSelector = kAudioHardwarePropertyDefaultInputDevice;
  err = AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &propertyAddress,
                                          &objectListenerProc, this);
  if (err != noErr) {
    LOGE() << "AudioObjectRemovePropertyListener failed with error: " << err;
    return kAudioEngineTerminateError;
  }
#endif

  // Drop both directions and prepared input in one transition. Stopping
  // playout first could rebuild a pending recording just to stop it again.
  const int32_t result = ModifyEngineState(audio_engine::RebuildBaseline);
  if (result != 0) {
    return result;
  }

  initialized_ = false;
  return 0;
}

// ----------------------------------------------------------------------------------------------------
// Playout

bool AudioEngineDevice::PlayoutIsInitialized() const {
  LOGI() << "PlayoutIsInitialized";
  RTC_DCHECK_RUN_ON(thread_);

  // Nothing runs while a rebuild is pending.
  return engine_state_.output_enabled && !needs_rebuild_;
}

bool AudioEngineDevice::Playing() const {
  LOGI() << "Playing";
  RTC_DCHECK_RUN_ON(thread_);

  // Nothing runs while a rebuild is pending.
  return engine_state_.output_running && !needs_rebuild_;
}

int32_t AudioEngineDevice::InitPlayout() {
  LOGI() << "InitPlayout";
  RTC_DCHECK_RUN_ON(thread_);
  RTC_DCHECK(initialized_);

  int32_t result = ModifyEngineState([](EngineState state) -> EngineState {
    state.output_enabled = true;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::StartPlayout() {
  LOGI() << "StartPlayout";
  RTC_DCHECK_RUN_ON(thread_);

  int32_t result = ModifyEngineState([](EngineState state) -> EngineState {
    state.output_running = true;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::StopPlayout() {
  LOGI() << "StopPlayout";
  RTC_DCHECK_RUN_ON(thread_);

  int32_t result = ModifyEngineState([](EngineState state) -> EngineState {
    state.output_enabled = false;
    state.output_running = false;
    return state;
  });

  return result;
}

// ----------------------------------------------------------------------------------------------------
// Recording

bool AudioEngineDevice::RecordingIsInitialized() const {
  LOGI() << "RecordingIsInitialized";
  RTC_DCHECK_RUN_ON(thread_);

  // Nothing runs while a rebuild is pending.
  return engine_state_.input_enabled && !needs_rebuild_;
}

bool AudioEngineDevice::Recording() const {
  LOGI() << "Recording";
  RTC_DCHECK_RUN_ON(thread_);

  // Nothing runs while a rebuild is pending.
  return engine_state_.input_running && !needs_rebuild_;
}

int32_t AudioEngineDevice::InitRecording() {
  LOGI() << "InitRecording";
  RTC_DCHECK_RUN_ON(thread_);
  RTC_DCHECK(initialized_);

  int32_t result = ModifyEngineState([](EngineState state) -> EngineState {
    state.input_enabled = true;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::StartRecording() {
  LOGI() << "StartRecording";
  RTC_DCHECK_RUN_ON(thread_);

  int32_t result = ModifyEngineState([](EngineState state) -> EngineState {
    state.input_running = true;
    state.input_muted = false;  // Always unmute
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::StopRecording() {
  LOGI() << "StopRecording";
  RTC_DCHECK_RUN_ON(thread_);

  int32_t result = ModifyEngineState([](EngineState state) -> EngineState {
    state.input_enabled = false;
    state.input_running = false;
    return state;
  });

  return result;
}

// ----------------------------------------------------------------------------------------------------
// AudioSessionObserver

void AudioEngineDevice::OnInterruptionBegin(uint32_t reason) {
  LOGI() << "OnInterruptionBegin reason: " << reason;

  RTC_DCHECK(thread_);
  thread_->PostTask(SafeTask(safety_, [this, reason] {
    RTC_DCHECK_RUN_ON(thread_);
    if (observer_ != nullptr) {
      observer_->OnAudioSessionInterruptionBegan(reason);
    }
    int32_t result = this->ModifyEngineState([](EngineState state) -> EngineState {
      state.is_interrupted = true;
      return state;
    });
    if (result != 0) {
      LOGE() << "Failed to update engine state for interruption begin, error: " << result;
    }
  }));
}

void AudioEngineDevice::OnInterruptionEnd(bool should_resume) {
  LOGI() << "OnInterruptionEnd should_resume: " << should_resume;

  RTC_DCHECK(thread_);
  thread_->PostTask(SafeTask(safety_, [this, should_resume] {
    RTC_DCHECK_RUN_ON(thread_);
    if (observer_ != nullptr) {
      observer_->OnAudioSessionInterruptionEnded(should_resume);
    }

    bool should_auto_resume = true;
    switch (interruption_recovery_policy_) {
      case InterruptionRecoveryPolicy::kAutomatic:
        should_auto_resume = true;
        break;
      case InterruptionRecoveryPolicy::kAutomaticWhenShouldResume:
        should_auto_resume = should_resume;
        break;
      case InterruptionRecoveryPolicy::kManual:
        should_auto_resume = false;
        break;
    }

    if (!should_auto_resume && engine_state_.render_mode == RenderMode::Device) {
      if (!engine_state_.is_interrupted) {
        LOGV() << "OnInterruptionEnd: not interrupted, skipping hold";
        return;
      }
      LOGI() << "OnInterruptionEnd: holding rebuild (policy="
             << static_cast<int>(interruption_recovery_policy_)
             << ", should_resume=" << should_resume
             << ", has_demand=" << engine_state_.HasPendingDemand() << ")";
      if (engine_device_ != nil) {
        // Interruption began already stopped the engine and notified OnEngineDidStop.
        TearDownAfterFailedTransition(/*observer_enabled=*/engine_state_.IsAnyEnabled(),
                                      /*notify_stopped=*/false);
      }
      engine_state_.is_interrupted = false;
      needs_rebuild_ = engine_state_.HasPendingDemand();
      interruption_recovery_pending_ = needs_rebuild_;
      return;
    }

    LOGI() << "OnInterruptionEnd: resuming (policy="
           << static_cast<int>(interruption_recovery_policy_)
           << ", should_resume=" << should_resume << ")";
    interruption_recovery_pending_ = false;
    int32_t result = this->ModifyEngineState([](EngineState state) -> EngineState {
      state.is_interrupted = false;
      return state;
    });
    if (result != 0) {
      LOGE() << "Failed to update engine state for interruption end, error: " << result;
    }
  }));
}

void AudioEngineDevice::OnValidRouteChange() {
  LOGI() << "OnValidRouteChange";
  RTC_DCHECK(thread_);

  // Coalesce burst route-change notifications before hopping onto `thread_`.
  if (route_change_pending_.exchange(true)) {
    LOGV() << "OnValidRouteChange: coalesced pending route change";
    return;
  }

  thread_->PostTask(SafeTask(safety_, [this] {
    RTC_DCHECK_RUN_ON(thread_);
    route_change_pending_.store(false);

    if (engine_state_.render_mode != RenderMode::Device || engine_device_ == nil) {
      LOGV() << "OnValidRouteChange: skipping without active device engine";
      return;
    }
    if (!engine_state_.IsAnyEnabled() || engine_state_.is_interrupted || needs_rebuild_ ||
        reset_pending_ || interruption_recovery_pending_) {
      LOGV() << "OnValidRouteChange: skipping while inactive or recovery pending";
      return;
    }

    const RouteFormatSnapshot current = QueryCurrentRouteFormatSnapshot();
#if defined(WEBRTC_IOS)
    if (current.output_port_type.empty() && current.input_port_type.empty()) {
      LOGI() << "OnValidRouteChange: skipping transient empty iOS route";
      return;
    }
#endif
    if (connected_route_snapshot_.has_value() && *connected_route_snapshot_ == current) {
      LOGI() << "OnValidRouteChange: route and format unchanged, skipping recreate";
      return;
    }

    if (connected_route_snapshot_.has_value()) {
      const RouteFormatSnapshot& prev = *connected_route_snapshot_;
      LOGI() << "OnValidRouteChange: recreating engine due to route/format change"
             << " sessionRate=" << prev.session_sample_rate << "->"
             << current.session_sample_rate << " out=" << prev.output_sample_rate << "Hz/"
             << prev.output_channel_count << "ch->" << current.output_sample_rate << "Hz/"
             << current.output_channel_count << "ch in=" << prev.input_sample_rate << "Hz/"
             << prev.input_channel_count << "ch->" << current.input_sample_rate << "Hz/"
             << current.input_channel_count << "ch ports=" << prev.output_port_type << "/"
             << prev.input_port_type << "->" << current.output_port_type << "/"
             << current.input_port_type;
    } else {
      LOGI() << "OnValidRouteChange: recreating engine (no prior snapshot)";
    }

    const int32_t result = ModifyEngineState([](EngineState state) -> EngineState {
      state.route_recreate_count++;
      return state;
    });
    if (result != 0) {
      LOGE() << "OnValidRouteChange: recreate failed, error: " << result;
    }
  }));
}

void AudioEngineDevice::OnCanPlayOrRecordChange(bool can_play_or_record) {
  LOGI() << "OnCanPlayOrRecordChange";
  RTC_DCHECK(thread_);
}

void AudioEngineDevice::OnChangedOutputVolume() {
  LOGI() << "OnChangedOutputVolume";
  RTC_DCHECK(thread_);
}

void AudioEngineDevice::OnMediaServicesReset() {
  LOGI() << "OnMediaServicesReset";

  RTC_DCHECK(thread_);
  thread_->PostTask(SafeTask(safety_, [this] {
    RTC_DCHECK_RUN_ON(thread_);
    if (observer_ != nullptr) {
      observer_->OnAudioSessionMediaServicesReset();
    }
    if (engine_state_.render_mode != RenderMode::Device) {
      LOGI() << "OnMediaServicesReset: non-device mode, skipping rebuild";
      return;
    }

    if (engine_device_ != nil) {
      // Tear down the dead engine and buffers first so stale audio units
      // cannot linger across the reset.
      LOGI() << "OnMediaServicesReset: tearing down dead engine (enabled="
             << engine_state_.IsAnyEnabled() << ", running=" << engine_state_.IsAnyRunning()
             << ", interrupted=" << engine_state_.is_interrupted << ")";
      TearDownAfterFailedTransition(/*observer_enabled=*/engine_state_.IsAnyEnabled(),
                                    /*notify_stopped=*/engine_state_.IsAnyRunning() &&
                                        !engine_state_.is_interrupted);
    }

    if (!engine_state_.HasPendingDemand()) {
      LOGI() << "OnMediaServicesReset: no pending demand, clearing rebuild state";
      needs_rebuild_ = false;
      reset_pending_ = false;
      return;
    }

    needs_rebuild_ = true;
    if (media_services_reset_recovery_policy_ == MediaServicesResetRecoveryPolicy::kManual) {
      LOGI() << "OnMediaServicesReset: manual recovery policy, deferring rebuild";
      reset_pending_ = true;
      return;
    }

    reset_pending_ = false;
    if (engine_state_.is_interrupted) {
      LOGI() << "OnMediaServicesReset: interrupted, deferring automatic rebuild";
      return;
    }

    // Attempt a single-shot rebuild without blocking on start retry sleeps.
    LOGI() << "OnMediaServicesReset: attempting automatic single-shot rebuild";
    const int32_t result = ModifyEngineState([](EngineState state) -> EngineState { return state; },
                                             /*allow_start_retry=*/false);
    if (result != 0) {
      LOGW() << "OnMediaServicesReset: automatic rebuild failed, error: " << result;
    }
  }));
}

// ----------------------------------------------------------------------------------------------------
// Not Implemented

bool AudioEngineDevice::IsInterrupted() {
  LOGV() << "IsInterrupted";
  RTC_DCHECK_RUN_ON(thread_);

  return engine_state_.is_interrupted;
}

int32_t AudioEngineDevice::ActiveAudioLayer(AudioDeviceModule::AudioLayer* audioLayer) const {
  LOGI() << "ActiveAudioLayer";
  if (audioLayer == nullptr) {
    return -1;
  }

  *audioLayer = AudioDeviceModule::kPlatformDefaultAudio;

  return 0;
}

int32_t AudioEngineDevice::InitSpeaker() {
  LOGI() << "InitSpeaker";

  return 0;
}

bool AudioEngineDevice::SpeakerIsInitialized() const {
  LOGI() << "SpeakerIsInitialized";

  return true;
}

int32_t AudioEngineDevice::SpeakerVolumeIsAvailable(bool* available) {
  LOGI() << "SpeakerVolumeIsAvailable";
  if (available == nullptr) {
    return -1;
  }

  *available = false;

  return 0;
}

int32_t AudioEngineDevice::SetSpeakerVolume(uint32_t volume) {
  LOGW() << "SetSpeakerVolume: Not implemented, value: " << volume;

  return -1;
}

int32_t AudioEngineDevice::SpeakerVolume(uint32_t* volume) const {
  LOGW() << "SpeakerVolume: Not implemented";

  return -1;
}

int32_t AudioEngineDevice::MaxSpeakerVolume(uint32_t* maxVolume) const {
  LOGW() << "MaxSpeakerVolume: Not implemented";

  return -1;
}

int32_t AudioEngineDevice::MinSpeakerVolume(uint32_t* minVolume) const {
  LOGW() << "MinSpeakerVolume: Not implemented";

  return -1;
}

int32_t AudioEngineDevice::SpeakerMuteIsAvailable(bool* available) {
  LOGI() << "SpeakerMuteIsAvailable";
  if (available == nullptr) {
    return -1;
  }

  *available = false;

  return 0;
}

int32_t AudioEngineDevice::SetSpeakerMute(bool enable) {
  LOGI() << "SetSpeakerMute: " << enable;

  return -1;
}

int32_t AudioEngineDevice::SpeakerMute(bool* enabled) const {
  LOGW() << "SpeakerMute: Not implemented";

  return -1;
}

int32_t AudioEngineDevice::InitMicrophone() {
  LOGI() << "InitMicrophone";
  RTC_DCHECK_RUN_ON(thread_);

  return 0;
}

bool AudioEngineDevice::MicrophoneIsInitialized() const {
  LOGI() << "MicrophoneIsInitialized";
  RTC_DCHECK_RUN_ON(thread_);

  return true;
}

// ----------------------------------------------------------------------------------------------------
// Microphone Muting

int32_t AudioEngineDevice::MicrophoneMuteIsAvailable(bool* available) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "MicrophoneMuteIsAvailable";
  if (available == nullptr) {
    return -1;
  }

  *available = true;

  return 0;
}

int32_t AudioEngineDevice::SetMicrophoneMute(bool enable) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "SetMicrophoneMute: " << enable;

  int32_t result = ModifyEngineState([enable](EngineState state) -> EngineState {
    state.input_muted = enable;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::MicrophoneMute(bool* enabled) const {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "MicrophoneMute";

  if (enabled == nullptr) {
    return -1;
  }

  *enabled = engine_state_.input_muted;

  return 0;
}

// ----------------------------------------------------------------------------------------------------
// Stereo Playout

int32_t AudioEngineDevice::StereoPlayoutIsAvailable(bool* available) const {
  LOGI() << "StereoPlayoutIsAvailable";
  if (available == nullptr) {
    return -1;
  }

  *available = false;

  return 0;
}

int32_t AudioEngineDevice::SetStereoPlayout(bool enable) {
  LOGW() << "SetStereoPlayout: Not implemented, value:" << enable;

  audio_device_buffer_->SetPlayoutChannels(1);

  return 0;
}

int32_t AudioEngineDevice::StereoPlayout(bool* enabled) const {
  LOGI() << "StereoPlayout";
  if (enabled == nullptr) {
    return -1;
  }

  *enabled = false;

  return 0;
}

// ----------------------------------------------------------------------------------------------------
// Stereo Recording

int32_t AudioEngineDevice::StereoRecordingIsAvailable(bool* available) const {
  LOGI() << "StereoRecordingIsAvailable";
  if (available == nullptr) {
    return -1;
  }

  *available = false;

  return 0;
}

int32_t AudioEngineDevice::SetStereoRecording(bool enable) {
  LOGW() << "SetStereoRecording: Not implemented, value: " << enable;

  audio_device_buffer_->SetRecordingChannels(1);

  return 0;
}

int32_t AudioEngineDevice::StereoRecording(bool* enabled) const {
  LOGI() << "StereoRecording";
  if (enabled == nullptr) {
    return -1;
  }

  *enabled = false;

  return 0;
}

// ----------------------------------------------------------------------------------------------------
// Microphone Volume

int32_t AudioEngineDevice::MicrophoneVolumeIsAvailable(bool* available) {
  LOGI() << "MicrophoneVolumeIsAvailable";
  if (available == nullptr) {
    return -1;
  }

  *available = false;

  return 0;
}

int32_t AudioEngineDevice::SetMicrophoneVolume(uint32_t volume) {
  LOGW() << "SetMicrophoneVolume: Not implemented, value: " << volume;

  return -1;
}

int32_t AudioEngineDevice::MicrophoneVolume(uint32_t* volume) const {
  LOGW() << "SetMicrophoneVolume: Not implemented";

  return -1;
}

int32_t AudioEngineDevice::MaxMicrophoneVolume(uint32_t* maxVolume) const {
  LOGW() << "SetMicrophoneVolume: Not implemented";

  return -1;
}

int32_t AudioEngineDevice::MinMicrophoneVolume(uint32_t* minVolume) const {
  LOGW() << "MinMicrophoneVolume: Not implemented";

  return -1;
}

// ----------------------------------------------------------------------------------------------------
// Playout Device

int32_t AudioEngineDevice::PlayoutIsAvailable(bool* available) {
  LOGI() << "PlayoutIsAvailable";
  if (available == nullptr) {
    return -1;
  }

  *available = true;

  return 0;
}

int32_t AudioEngineDevice::SetPlayoutDevice(uint16_t index) {
  LOGI() << "SetPlayoutDevice value: " << index;
  RTC_DCHECK_RUN_ON(thread_);

#if TARGET_OS_OSX
  if (index > (output_device_ids_.size())) {
    LOGE() << "Device index is out of range: " << index;
    return -1;
  }

  // Set as default device if index == 0
  AudioDeviceID output_device_id = index == 0 ? kAudioObjectUnknown : output_device_ids_[index - 1];

  int32_t result = ModifyEngineState([output_device_id](EngineState state) -> EngineState {
    state.output_device_id = output_device_id;
    return state;
  });
  return result;
#else
  return 0;
#endif
}

int32_t AudioEngineDevice::SetPlayoutDevice(AudioDeviceModule::WindowsDeviceType deviceType) {
  LOGW() << "SetPlayoutDevice: Not implemented, value: " << deviceType;

  return -1;
}
int32_t AudioEngineDevice::PlayoutDeviceName(uint16_t index, char name[kAdmMaxDeviceNameSize],
                                             char guid[kAdmMaxGuidSize]) {
  RTC_DCHECK_RUN_ON(thread_);

#if TARGET_OS_OSX
  RTC_DCHECK(output_device_ids_.size() == output_device_labels_.size());

  if ((index > (output_device_ids_.size())) || (name == NULL)) {
    LOGE() << "Device index is out of range: " << index;
    return -1;
  }

  memset(name, 0, kAdmMaxDeviceNameSize);
  memset(guid, 0, kAdmMaxGuidSize);

  // Default device
  if (index == 0) {
    std::optional<AudioDeviceID> default_device_id = mac_audio_utils::GetDefaultOutputDeviceID();
    if (!default_device_id) {
      return -1;
    }

    std::optional<std::string> label = mac_audio_utils::GetDeviceLabel(*default_device_id, false);
    std::optional<std::string> device_guid =
        std::string("default");  // mac_audio_utils::GetDeviceUniqueID(*default_device_id);
    if (!label || !device_guid) {
      return -1;
    }

    strncpy(name, (*label).c_str(), kAdmMaxDeviceNameSize - 1);
    strncpy(guid, (*device_guid).c_str(), kAdmMaxGuidSize - 1);

    return 0;
  }

  // Get device name
  strncpy(name, output_device_labels_[index - 1].c_str(), kAdmMaxDeviceNameSize - 1);

  std::optional<std::string> device_guid =
      mac_audio_utils::GetDeviceUniqueID(output_device_ids_[index - 1]);
  if (device_guid) {
    strncpy(guid, device_guid->c_str(), kAdmMaxGuidSize - 1);
  } else {
    LOGE() << "Failed to get device unique ID for device: " << output_device_ids_[index - 1];
    return -1;
  }

  return 0;
#else
  return -1;
#endif
}

int16_t AudioEngineDevice::PlayoutDevices() {
  RTC_DCHECK_RUN_ON(thread_);

#if TARGET_OS_OSX
  return output_device_ids_.size() + 1;
#else
  return (int16_t)1;
#endif
}

// ----------------------------------------------------------------------------------------------------
// Recording Device

int32_t AudioEngineDevice::RecordingDeviceName(uint16_t index, char name[kAdmMaxDeviceNameSize],
                                               char guid[kAdmMaxGuidSize]) {
#if TARGET_OS_OSX
  RTC_DCHECK(input_device_ids_.size() == input_device_labels_.size());

  if ((index > (input_device_ids_.size())) || (name == NULL)) {
    LOGE() << "Device index is out of range: " << index;
    return -1;
  }

  memset(name, 0, kAdmMaxDeviceNameSize);
  memset(guid, 0, kAdmMaxGuidSize);

  // Default device
  if (index == 0) {
    std::optional<AudioDeviceID> default_device_id = mac_audio_utils::GetDefaultInputDeviceID();
    if (!default_device_id) {
      return -1;
    }

    std::optional<std::string> label = mac_audio_utils::GetDeviceLabel(*default_device_id, true);
    std::optional<std::string> device_guid =
        std::string("default");  // mac_audio_utils::GetDeviceUniqueID(*default_device_id);
    if (!label || !device_guid) {
      return -1;
    }

    strncpy(name, (*label).c_str(), kAdmMaxDeviceNameSize - 1);
    strncpy(guid, (*device_guid).c_str(), kAdmMaxGuidSize - 1);

    return 0;
  }

  // Get device name
  strncpy(name, input_device_labels_[index - 1].c_str(), kAdmMaxDeviceNameSize - 1);

  std::optional<std::string> device_guid =
      mac_audio_utils::GetDeviceUniqueID(input_device_ids_[index - 1]);
  if (device_guid) {
    strncpy(guid, device_guid->c_str(), kAdmMaxGuidSize - 1);
  } else {
    LOGE() << "Failed to get device unique ID for device: " << input_device_ids_[index - 1];
    return -1;
  }

  return 0;
#else
  return -1;
#endif
}

int32_t AudioEngineDevice::SetRecordingDevice(uint16_t index) {
  LOGI() << "SetRecordingDevice, index: " << index;
  RTC_DCHECK_RUN_ON(thread_);

#if TARGET_OS_OSX
  if (index > (input_device_ids_.size())) {
    RTC_LOG(LS_ERROR) << "Device index is out of range";
    return -1;
  }

  // Set as default device if index == 0
  AudioDeviceID input_device_id = index == 0 ? kAudioObjectUnknown : input_device_ids_[index - 1];

  int32_t result = ModifyEngineState([input_device_id](EngineState state) -> EngineState {
    state.input_device_id = input_device_id;
    return state;
  });
  return result;
#else
  return 0;
#endif
}

int32_t AudioEngineDevice::SetRecordingDevice(AudioDeviceModule::WindowsDeviceType type) {
  LOGI() << "SetRecordingDevice, type: " << type;

  return -1;
}

int32_t AudioEngineDevice::RecordingIsAvailable(bool* available) {
  LOGI() << "RecordingIsAvailable";
  if (available == nullptr) {
    return -1;
  }

  *available = true;

  return 0;
}

int16_t AudioEngineDevice::RecordingDevices() {
  RTC_DCHECK_RUN_ON(thread_);

#if TARGET_OS_OSX
  return input_device_ids_.size() + 1;
#else
  return (int16_t)1;
#endif
}

//

int32_t AudioEngineDevice::RegisterAudioCallback(AudioTransport* audioCallback) {
  LOGI() << "RegisterAudioCallback";
  RTC_DCHECK_RUN_ON(thread_);
  RTC_DCHECK(audio_device_buffer_ != nullptr);
  // audioCallback is nullptr when deregistering (e.g. WebRtcVoiceEngine::Terminate).
  // AudioDeviceBuffer::RegisterAudioCallback accepts nullptr, so don't DCHECK it
  // (doing so crashes debug builds on teardown).

  return audio_device_buffer_->RegisterAudioCallback(audioCallback);
}

// ----------------------------------------------------------------------------------------------------
// Misc

// These availability checks report whether a component can be used inside the
// currently configured Voice Processing I/O path. The coupled controller uses
// PlatformVoiceProcessingPathIsAvailable before these checks when it needs to
// recreate the path from a software or disabled state.
bool AudioEngineDevice::BuiltInAECIsAvailable() const {
  // Echo cancellation is available only when the app allows Apple's platform
  // voice processing. Within that policy, availability is not a function of
  // whether VPIO is currently on: an automatic/platform request can re-create
  // the path. Current on/off state is exposed separately via active fields.
  return PlatformVoiceProcessingPathIsAvailable();
}

bool AudioEngineDevice::BuiltInAGCIsAvailable() const {
#if TARGET_OS_SIMULATOR
  return false;
#else
  RTC_DCHECK_RUN_ON(thread_);
  return engine_state_.platform_voice_processing_allowed && engine_state_.voice_processing_enabled;
#endif
}

bool AudioEngineDevice::BuiltInNSIsAvailable() const {
  // Noise suppression is a device capability provided by the VPIO path; see
  // BuiltInAECIsAvailable.
  return PlatformVoiceProcessingPathIsAvailable();
}

AudioDeviceModule::PlatformAudioProcessingTopology AudioEngineDevice::GetPlatformAudioProcessingTopology() const {
  return PlatformAudioProcessingTopology::kEchoCancellationAndNoiseSuppressionCoupled;
}

bool AudioEngineDevice::PlatformVoiceProcessingPathIsAvailable() const {
#if TARGET_OS_SIMULATOR
  return false;
#else
  RTC_DCHECK_RUN_ON(thread_);
  return engine_state_.platform_voice_processing_allowed;
#endif
}

int32_t AudioEngineDevice::EnablePlatformVoiceProcessingPath(bool enable) {
#if TARGET_OS_SIMULATOR
  return -1;
#else
  RTC_DCHECK_RUN_ON(thread_);
  if (enable && !engine_state_.platform_voice_processing_allowed) {
    return -1;
  }
  return ModifyEngineState(
      [enable](EngineState state) -> EngineState { return SetVoiceProcessingPathEnabled(state, enable); });
#endif
}

AudioDeviceModule::PlatformAudioProcessingState AudioEngineDevice::GetPlatformAudioProcessingState() const {
  PlatformAudioProcessingState state;
  state.topology = GetPlatformAudioProcessingTopology();
#if TARGET_OS_SIMULATOR
  return state;
#else
  RTC_DCHECK_RUN_ON(thread_);

  // AEC and NS availability is bounded by app policy: when platform voice
  // processing is disallowed, automatic falls back to software and platform
  // requests are rejected. If allowed, availability is independent of whether
  // VPIO is currently on. AGC differs because Apple AGC only has an effect while
  // VPIO is active and AGC alone never creates the path.
  const bool path_available = PlatformVoiceProcessingPathIsAvailable();
  state.is_echo_cancellation_available = path_available;
  state.is_noise_suppression_available = path_available;
  state.is_auto_gain_control_available =
      engine_state_.platform_voice_processing_allowed && engine_state_.voice_processing_enabled;

  state.is_echo_cancellation_requested = engine_state_.built_in_aec_enabled;
  state.is_noise_suppression_requested = engine_state_.built_in_ns_enabled;
  state.is_auto_gain_control_requested = engine_state_.voice_processing_agc_enabled;

  state.is_voice_processing_enabled_requested = engine_state_.voice_processing_enabled;
  state.is_voice_processing_bypassed_requested = engine_state_.voice_processing_bypassed;
  state.is_voice_processing_agc_enabled_requested = engine_state_.voice_processing_agc_enabled;

  // Without an instantiated input node there is no hardware VP state to read.
  AVAudioInputNode* input_node = InputNodeOrNil();
  if (input_node == nil) {
    return state;
  }

  @try {
    const bool vp_active = input_node.isVoiceProcessingEnabled;
    const bool bypassed_active = vp_active ? input_node.voiceProcessingBypassed : true;
    const bool agc_active = vp_active ? input_node.voiceProcessingAGCEnabled : false;
    const bool shared_echo_noise_active = vp_active && !bypassed_active;

    state.is_voice_processing_enabled_active = vp_active;
    state.is_voice_processing_bypassed_active = bypassed_active;
    state.is_voice_processing_agc_enabled_active = agc_active;
    state.is_echo_cancellation_active = shared_echo_noise_active;
    state.is_noise_suppression_active = shared_echo_noise_active;
    state.is_auto_gain_control_active = shared_echo_noise_active && agc_active;
  } @catch (NSException *exception) {
    LOGW() << "GetPlatformAudioProcessingState threw exception: " << exception.reason.UTF8String;
  }
  return state;
#endif
}

int32_t AudioEngineDevice::EnableBuiltInAEC(bool enable) {
#if TARGET_OS_SIMULATOR
  return -1;
#else
  RTC_DCHECK_RUN_ON(thread_);
  if (!engine_state_.voice_processing_enabled) {
    return -1;
  }
  return ModifyEngineState([enable](EngineState state) -> EngineState {
    state.built_in_aec_enabled = enable;
    RecomputeVoiceProcessingBypassFromComponents(state);
    return state;
  });
#endif
}

int32_t AudioEngineDevice::EnableBuiltInAGC(bool enable) {
#if TARGET_OS_SIMULATOR
  return -1;
#else
  RTC_DCHECK_RUN_ON(thread_);
  if (!engine_state_.voice_processing_enabled) {
    return -1;
  }
  return ModifyEngineState([enable](EngineState state) -> EngineState {
    state.voice_processing_agc_enabled = enable;
    return state;
  });
#endif
}

int32_t AudioEngineDevice::EnableBuiltInNS(bool enable) {
#if TARGET_OS_SIMULATOR
  return -1;
#else
  RTC_DCHECK_RUN_ON(thread_);
  if (!engine_state_.voice_processing_enabled) {
    return -1;
  }
  return ModifyEngineState([enable](EngineState state) -> EngineState {
    state.built_in_ns_enabled = enable;
    RecomputeVoiceProcessingBypassFromComponents(state);
    return state;
  });
#endif
}

// ----------------------------------------------------------------------------------------------------
// Misc

#if defined(WEBRTC_IOS)
int AudioEngineDevice::GetPlayoutAudioParameters(AudioParameters* params) const { return -1; }
int AudioEngineDevice::GetRecordAudioParameters(AudioParameters* params) const { return -1; }
#endif

int32_t AudioEngineDevice::PlayoutDelay(uint16_t* delayMS) const {
  // LOGI() << "PlayoutDelay";
  if (delayMS == nullptr) {
    return -1;
  }

  *delayMS = kFixedPlayoutDelayEstimate;

  return 0;
}

void AudioEngineDevice::SetFaultInjectorForTesting(std::function<int32_t(FaultPoint)> injector) {
  RTC_DCHECK_RUN_ON(thread_);
  fault_injector_ = std::move(injector);
}

bool AudioEngineDevice::IsEngineRunning() {
  LOGI() << "IsEngineRunning";
  RTC_DCHECK_RUN_ON(thread_);

  if (engine_device_ == nil) return false;
  return engine_device_.running;
}

int32_t AudioEngineDevice::SetEngineState(EngineState new_state) {
  LOGI() << "SetEngineState";
  RTC_DCHECK_RUN_ON(thread_);

  int32_t result =
      ModifyEngineState([new_state](EngineState state) -> EngineState { return new_state; });

  return result;
}

int32_t AudioEngineDevice::GetEngineState(EngineState* state) {
  RTC_DCHECK_RUN_ON(thread_);

  *state = engine_state_;

  return 0;
}

int32_t AudioEngineDevice::SetObserver(AudioDeviceObserver* observer) {
  LOGI() << "SetObserver";
  RTC_DCHECK_RUN_ON(thread_);

  observer_ = observer;

  return 0;
}

int32_t AudioEngineDevice::SetMediaServicesResetRecoveryPolicy(
    MediaServicesResetRecoveryPolicy policy) {
  LOGI() << "SetMediaServicesResetRecoveryPolicy: " << static_cast<int>(policy);
  RTC_DCHECK_RUN_ON(thread_);

  media_services_reset_recovery_policy_ = policy;
  return 0;
}

AudioDeviceModule::MediaServicesResetRecoveryPolicy
AudioEngineDevice::GetMediaServicesResetRecoveryPolicy() const {
  RTC_DCHECK_RUN_ON(thread_);
  return media_services_reset_recovery_policy_;
}

int32_t AudioEngineDevice::SetInterruptionRecoveryPolicy(InterruptionRecoveryPolicy policy) {
  LOGI() << "SetInterruptionRecoveryPolicy: " << static_cast<int>(policy);
  RTC_DCHECK_RUN_ON(thread_);

  interruption_recovery_policy_ = policy;
  return 0;
}

AudioDeviceModule::InterruptionRecoveryPolicy
AudioEngineDevice::GetInterruptionRecoveryPolicy() const {
  RTC_DCHECK_RUN_ON(thread_);
  return interruption_recovery_policy_;
}

int32_t AudioEngineDevice::RecoverAudioEngine() {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "RecoverAudioEngine (reset_pending=" << reset_pending_
         << ", interruption_pending=" << interruption_recovery_pending_
         << ", needs_rebuild=" << needs_rebuild_
         << ", has_demand=" << engine_state_.HasPendingDemand() << ")";

  const bool was_reset_pending = reset_pending_;
  const bool was_interruption_pending = interruption_recovery_pending_;
  reset_pending_ = false;
  interruption_recovery_pending_ = false;

  if (!engine_state_.HasPendingDemand()) {
    LOGV() << "RecoverAudioEngine: no pending demand";
    needs_rebuild_ = false;
    return 0;
  }

  if (!needs_rebuild_) {
    LOGV() << "RecoverAudioEngine: no rebuild needed";
    return 0;
  }

  // Use single-attempt engine start when recovering from a media-services reset
  // so a still-inactive session fails fast instead of blocking the worker thread.
  const bool allow_start_retry = !was_reset_pending;
  const int32_t result = ModifyEngineState(
      [](EngineState state) -> EngineState { return state; }, allow_start_retry);
  if (result != 0 && engine_state_.HasPendingDemand()) {
    if (was_reset_pending &&
        media_services_reset_recovery_policy_ == MediaServicesResetRecoveryPolicy::kManual) {
      reset_pending_ = true;
    }
    if (was_interruption_pending &&
        interruption_recovery_policy_ != InterruptionRecoveryPolicy::kAutomatic) {
      interruption_recovery_pending_ = true;
    }
  }
  if (result == 0) {
    LOGI() << "RecoverAudioEngine: succeeded";
  } else {
    LOGW() << "RecoverAudioEngine: failed, error=" << result
           << ", reset_pending=" << reset_pending_
           << ", interruption_pending=" << interruption_recovery_pending_;
  }
  return result;
}

// ----------------------------------------------------------------------------------------------------
// Unique methods to AudioEngineDevice

int32_t AudioEngineDevice::VoiceProcessingBypassed(bool* enabled) {
  LOGI() << "VoiceProcessingBypassed";
  RTC_DCHECK_RUN_ON(thread_);

  if (enabled == nullptr) {
    return -1;
  }

  *enabled = engine_state_.voice_processing_bypassed;

  return 0;
}

// Platform voice-processing policy: this is an app-level permission for Apple
// VPIO. Runtime AudioProcessingOptions still own the current VPIO state. When
// this policy is false, automatic mode falls back to WebRTC software processing
// and platform mode is rejected as unavailable.
int32_t AudioEngineDevice::SetPlatformVoiceProcessingAllowed(bool allowed) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "SetPlatformVoiceProcessingAllowed: " << allowed;

  int32_t result = ModifyEngineState([allowed](EngineState state) -> EngineState {
    state.platform_voice_processing_allowed = allowed;
    if (!allowed) {
      state = SetVoiceProcessingPathEnabled(state, false);
    }
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::PlatformVoiceProcessingAllowed(bool *allowed) {
  LOGI() << "PlatformVoiceProcessingAllowed";
  RTC_DCHECK_RUN_ON(thread_);

  if (allowed == nullptr) {
    return -1;
  }

  *allowed = engine_state_.platform_voice_processing_allowed;

  return 0;
}

int32_t AudioEngineDevice::SetVoiceProcessingEnabled(bool enable) {
  LOGW() << "SetVoiceProcessingEnabled is deprecated; use SetPlatformVoiceProcessingAllowed";
  return SetPlatformVoiceProcessingAllowed(enable);
}

int32_t AudioEngineDevice::VoiceProcessingEnabled(bool *enabled) {
  LOGW() << "VoiceProcessingEnabled is deprecated; use PlatformVoiceProcessingAllowed";
  return PlatformVoiceProcessingAllowed(enabled);
}

int32_t AudioEngineDevice::SetVoiceProcessingBypassed(bool enable) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "SetVoiceProcessingBypassed: " << enable;

  int32_t result = ModifyEngineState([enable](EngineState state) -> EngineState {
    state.voice_processing_bypassed = enable;
    state.built_in_aec_enabled = !enable;
    state.built_in_ns_enabled = !enable;
    state.voice_processing_agc_enabled = !enable;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::VoiceProcessingAGCEnabled(bool* enabled) {
  LOGI() << "VoiceProcessingAGCEnabled";
  RTC_DCHECK_RUN_ON(thread_);

  if (enabled == nullptr) {
    return -1;
  }

  *enabled = engine_state_.voice_processing_agc_enabled;

  return 0;
}

int32_t AudioEngineDevice::SetVoiceProcessingAGCEnabled(bool enable) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "SetVoiceProcessingAGCEnabled: " << enable;

  int32_t result = ModifyEngineState([enable](EngineState state) -> EngineState {
    state.voice_processing_agc_enabled = enable;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::SetEngineAvailability(bool input_available, bool output_available) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "SetEngineAvailability: " << input_available << " " << output_available;

  int32_t result =
      ModifyEngineState([input_available, output_available](EngineState state) -> EngineState {
        state.input_available = input_available;
        state.output_available = output_available;
        return state;
      });

  return result;
}

int32_t AudioEngineDevice::EngineAvailability(bool* input_available, bool* output_available) {
  RTC_DCHECK_RUN_ON(thread_);

  if (input_available == nullptr || output_available == nullptr) {
    return -1;
  }

  *input_available = engine_state_.input_available;
  *output_available = engine_state_.output_available;

  return 0;
}

int32_t AudioEngineDevice::ManualRenderingMode(bool* enabled) {
  LOGI() << "ManualRenderingMode";
  RTC_DCHECK_RUN_ON(thread_);

  if (enabled == nullptr) {
    return -1;
  }

  *enabled = engine_state_.render_mode == RenderMode::Manual;

  return 0;
}

int32_t AudioEngineDevice::SetManualRenderingMode(bool enable) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "SetManualRenderingMode: " << enable;

  int32_t result = ModifyEngineState([enable](EngineState state) -> EngineState {
    state.render_mode = enable ? RenderMode::Manual : RenderMode::Device;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::GetMuteMode(MuteMode* mode) {
  LOGI() << "GetMuteMode";
  RTC_DCHECK_RUN_ON(thread_);

  if (mode == nullptr) {
    return -1;
  }

  *mode = engine_state_.mute_mode;

  return 0;
}

int32_t AudioEngineDevice::SetMuteMode(MuteMode mode) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "SetMuteMode: " << mode;

  int32_t result = ModifyEngineState([mode](EngineState state) -> EngineState {
    state.mute_mode = mode;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::InitAndStartRecording(const AudioOptions *options) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "InitAndStartRecording";

  int32_t result = ModifyEngineState([options](EngineState state) -> EngineState {
    if (options != nullptr) {
      state = ApplyAudioProcessingOptionsToEngineState(state, *options);
    }
    state.input_enabled = true;
    state.input_running = true;
    state.input_muted = false;  // Always unmute
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::SetAdvancedDucking(bool enable) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "SetAdvancedDucking: " << enable;

  int32_t result = ModifyEngineState([enable](EngineState state) -> EngineState {
    state.advanced_ducking = enable;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::AdvancedDucking(bool* enabled) {
  RTC_DCHECK_RUN_ON(thread_);

  if (enabled == nullptr) {
    return -1;
  }

  *enabled = engine_state_.advanced_ducking;
  LOGI() << "AdvancedDucking value: " << *enabled;

  return 0;
}

int32_t AudioEngineDevice::SetDuckingLevel(AudioDuckingLevel level) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "SetDuckingLevel: " << static_cast<int>(level);

  int32_t result = ModifyEngineState([level](EngineState state) -> EngineState {
    state.ducking_level = level;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::DuckingLevel(AudioDuckingLevel* level) {
  LOGI() << "DuckingLevel";
  RTC_DCHECK_RUN_ON(thread_);

  if (level == nullptr) {
    return -1;
  }

  *level = engine_state_.ducking_level;
  LOGI() << "DuckingLevel value: " << static_cast<int>(*level);

  return 0;
}

int32_t AudioEngineDevice::SetInitRecordingPersistentMode(bool enable, const AudioOptions *options) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGI() << "SetInitRecordingPersistentMode: " << enable;

  int32_t result = ModifyEngineState([enable, options](EngineState state) -> EngineState {
    if (enable && options != nullptr) {
      state = ApplyAudioProcessingOptionsToEngineState(state, *options);
    }
    state.input_enabled_persistent_mode = enable;
    return state;
  });

  return result;
}

int32_t AudioEngineDevice::InitRecordingPersistentMode(bool* enabled) {
  LOGI() << "InitRecordingPersistentMode";
  RTC_DCHECK_RUN_ON(thread_);

  if (enabled == nullptr) {
    return -1;
  }

  *enabled = engine_state_.input_enabled_persistent_mode;
  LOGI() << "InitRecordingPersistentMode value: " << *enabled;

  return 0;
}

// ----------------------------------------------------------------------------------------------------
// Private - Engine Related

AVAudioInputNode* AudioEngineDevice::InputNode(const EngineStateUpdate& state) {
  RTC_DCHECK_RUN_ON(thread_);
  RTC_DCHECK(engine_device_ != nil);
  RTC_DCHECK(state.prev.IsInputEnabled() || state.next.IsInputEnabled());
  input_node_instantiated_ = true;
  return engine_device_.inputNode;
}

AVAudioInputNode* AudioEngineDevice::InputNodeOrNil() const {
  RTC_DCHECK_RUN_ON(thread_);
  if (engine_device_ == nil || !input_node_instantiated_) {
    return nil;
  }
  return engine_device_.inputNode;
}

AVAudioOutputNode* AudioEngineDevice::OutputNode(const EngineStateUpdate& state) {
  RTC_DCHECK_RUN_ON(thread_);
  RTC_DCHECK(engine_device_ != nil);
  RTC_DCHECK(state.prev.IsOutputEnabled() || state.next.IsOutputEnabled());
  return engine_device_.outputNode;
}

void AudioEngineDevice::StopDeviceEngineAudioUnits() {
  RTC_DCHECK_RUN_ON(thread_);
  RTC_DCHECK(engine_device_ != nil);

  @try {
    // A playout-only engine (for example a subscribe-only viewer) never
    // instantiated its input node, so there is no input unit to stop and it must
    // not be instantiated here.
    if (AVAudioInputNode* input_node = InputNodeOrNil()) {
      if (input_node.audioUnit != nullptr) {
        OSStatus err = AudioOutputUnitStop(input_node.audioUnit);
        if (err != noErr) {
          LOGW() << "AudioOutputUnitStop (input) returned: " << err;
        }
      }
    }

    AVAudioOutputNode* output_node = engine_device_.outputNode;
    if (output_node != nil && output_node.audioUnit != nullptr) {
      OSStatus err = AudioOutputUnitStop(output_node.audioUnit);
      if (err != noErr) {
        LOGW() << "AudioOutputUnitStop (output) returned: " << err;
      }
    }
  } @catch (NSException* exception) {
    LOGE() << "StopDeviceEngineAudioUnits caught exception: "
           << (exception.reason ? exception.reason.UTF8String : "unknown");
  }
}

void AudioEngineDevice::TearDownAfterFailedTransition(bool observer_enabled, bool notify_stopped) {
  RTC_DCHECK_RUN_ON(thread_);
  LOGW() << "Tearing down the engine after a failed transition, the next request rebuilds it";

  connected_route_snapshot_.reset();

  if (configuration_observer_ != nullptr) {
    NSNotificationCenter* center = [NSNotificationCenter defaultCenter];
    [center removeObserver:(__bridge_transfer id)configuration_observer_
                      name:AVAudioEngineConfigurationChangeNotification
                    object:nil];
    configuration_observer_ = nil;
  }

  if (engine_device_ != nil) {
    bool was_running = false;
    @try {
      was_running = engine_device_.running;
      if (was_running) {
        [engine_device_ stop];
      }
    } @catch (NSException* exception) {
      LOGE() << "TearDownAfterFailedTransition caught exception stopping engine: "
             << (exception.reason ? exception.reason.UTF8String : "unknown");
    }
    if ((was_running || notify_stopped) && observer_ != nullptr) {
      int32_t result = observer_->OnEngineDidStop(engine_device_, false, false);
      if (result != 0) {
        // Teardown hooks cannot fail the operation, see AudioDeviceObserver.
        LOGE() << "Call to OnEngineDidStop returned error during teardown: " << result;
      }
    }
  }

  if (audio_device_buffer_->IsPlaying()) {
    audio_device_buffer_->StopPlayout();
  }
  if (audio_device_buffer_->IsRecording()) {
    audio_device_buffer_->StopRecording();
  }

  // The nodes belong to the engine and go with it. A rebuild creates new ones.
  source_node_ = nil;
  sink_node_ = nil;
  input_mixer_node_ = nil;
  if (converter_ref_ != nullptr) {
    AudioConverterDispose(converter_ref_);
    converter_ref_ = nullptr;
  }
  converter_buffer_ = nil;

  if (observer_enabled && observer_ != nullptr) {
    if (engine_device_ != nil) {
      int32_t result = observer_->OnEngineDidDisable(engine_device_, false, false);
      if (result != 0) {
        // Teardown hooks cannot fail the operation, see AudioDeviceObserver.
        LOGE() << "Call to OnEngineDidDisable returned error during teardown: " << result;
      }
    } else {
      // Only after a recreate whose OnEngineDidCreate failed: no engine the
      // observer accepted is left, and no hook gets a nil engine. The observer
      // keeps its enable, and the rebuild enables again.
      LOGW() << "No engine to pass to OnEngineDidDisable during teardown";
    }
  }

  if (engine_device_ != nil) {
    StopDeviceEngineAudioUnits();
    if (observer_ != nullptr) {
      int32_t result = observer_->OnEngineWillRelease(engine_device_);
      if (result != 0) {
        // Teardown hooks cannot fail the operation, see AudioDeviceObserver.
        LOGE() << "Call to OnEngineWillRelease returned error during teardown: " << result;
      }
    }
    engine_device_ = nil;
  }
}

AudioEngineDevice::RouteFormatSnapshot AudioEngineDevice::QueryCurrentRouteFormatSnapshot() const {
  RTC_DCHECK_RUN_ON(thread_);
  RouteFormatSnapshot snapshot;

  if (engine_device_ != nil) {
    if (engine_state_.IsOutputEnabled()) {
      AVAudioFormat* out_format = [engine_device_.outputNode outputFormatForBus:0];
      if (out_format != nil) {
        snapshot.output_sample_rate = out_format.sampleRate;
        snapshot.output_channel_count = static_cast<uint32_t>(out_format.channelCount);
      }
    }
    if (AVAudioInputNode* input_node = InputNodeOrNil()) {
      AVAudioFormat* in_format = [input_node inputFormatForBus:0];
      if (in_format != nil) {
        snapshot.input_sample_rate = in_format.sampleRate;
        snapshot.input_channel_count = static_cast<uint32_t>(in_format.channelCount);
      }
    }
  }

#if defined(WEBRTC_IOS)
  AVAudioSession* session = [AVAudioSession sharedInstance];
  snapshot.session_sample_rate = session.sampleRate;
  AVAudioSessionRouteDescription* route = session.currentRoute;
  if (AVAudioSessionPortDescription* out_port = route.outputs.firstObject) {
    if (out_port.portType != nil) {
      snapshot.output_port_type = out_port.portType.UTF8String;
    }
  }
  if (AVAudioSessionPortDescription* in_port = route.inputs.firstObject) {
    if (in_port.portType != nil) {
      snapshot.input_port_type = in_port.portType.UTF8String;
    }
  }
#endif

  return snapshot;
}

void AudioEngineDevice::OnEngineConfigurationChange(AVAudioEngine* engine) {
  LOGI() << "OnEngineConfigurationChange";
  RTC_DCHECK(thread_);

  // Coalesce burst notifications across threads before hopping onto `thread_`.
  if (config_change_pending_.exchange(true)) {
    LOGV() << "OnEngineConfigurationChange: coalesced pending config change";
    return;
  }

  const uintptr_t notified_engine_addr = reinterpret_cast<uintptr_t>(engine);
  thread_->PostTask(SafeTask(safety_, [this, notified_engine_addr] {
    RTC_DCHECK_RUN_ON(thread_);
    config_change_pending_.store(false);

    if (engine_state_.render_mode != RenderMode::Device || engine_device_ == nil) {
      LOGV() << "OnEngineConfigurationChange: skipping without active device engine";
      return;
    }
    if (notified_engine_addr != 0 &&
        notified_engine_addr != reinterpret_cast<uintptr_t>(engine_device_)) {
      LOGV() << "OnEngineConfigurationChange: ignoring stale engine notification";
      return;
    }
    if (!engine_state_.IsAnyEnabled() || engine_state_.is_interrupted || needs_rebuild_ ||
        reset_pending_ || interruption_recovery_pending_) {
      LOGV() << "OnEngineConfigurationChange: skipping while inactive or recovery pending";
      return;
    }
    if (engine_device_.running) {
      LOGV() << "OnEngineConfigurationChange: engine still running, skipping recreate";
      return;
    }

    LOGI() << "OnEngineConfigurationChange: recreating stopped device engine";
    const int32_t result = ModifyEngineState([](EngineState state) -> EngineState {
      state.route_recreate_count++;
      return state;
    });
    if (result != 0) {
      LOGE() << "OnEngineConfigurationChange: recreate failed, error: " << result;
    }
  }));
}

void AudioEngineDevice::EnsureFineAudioBuffer() {
  RTC_DCHECK_RUN_ON(thread_);
  if (fine_audio_buffer_ == nullptr) {
    LOGE() << "fine_audio_buffer_ was null at buffer start; recreating";
    fine_audio_buffer_.reset(new FineAudioBuffer(audio_device_buffer_.get()));
  }
}

int32_t AudioEngineDevice::ModifyEngineState(
    std::function<EngineState(EngineState)> state_transform, bool allow_start_retry) {
  RTC_DCHECK_RUN_ON(thread_);

  EngineState old_state = engine_state_;
  EngineState new_state = state_transform(old_state);

  // No changes, return immediately. A pending rebuild makes even an identical
  // request rebuild the engine.
  if (!needs_rebuild_ && old_state == new_state) {
    return 0;
  }

  // Check input should be enabled if running.
  if (new_state.input_running && !new_state.input_enabled) {
    LOGE() << "ModifyEngineState: Input must be enabled if running";
    return -1;
  }

  // Check output should be enabled if running.
  if (new_state.output_running && !new_state.output_enabled) {
    LOGE() << "ModifyEngineState: Output must be enabled if running";
    return -1;
  }

  const bool defer_rebuild = needs_rebuild_ &&
      (new_state.is_interrupted || reset_pending_ || interruption_recovery_pending_);
  const EngineStateUpdate state = {
      needs_rebuild_ && !defer_rebuild ? audio_engine::RebuildBaseline(old_state) : old_state,
      new_state};

  bool needs_rebuild = false;
  auto apply = [this, &needs_rebuild, allow_start_retry](const EngineStateUpdate& update) {
    RTC_DCHECK_RUN_ON(thread_);
    return update.next.render_mode == RenderMode::Manual
               ? ApplyManualEngineState(update)
               : ApplyDeviceEngineState(update, &needs_rebuild, allow_start_retry);
  };

  int32_t return_result;
  // Check permission passively before stopping playout or releasing the
  // manual graph. The session category still depends on WillEnable.
  if (state.NeedsMicrophonePermission() && !IsMicrophonePermissionAuthorized()) {
    return_result = kAudioEngineErrorInsufficientDevicePermission;
  } else if (defer_rebuild) {
    // Keep the latest demand until interruption end or RecoverAudioEngine. A full stop cancels it.
    engine_state_ = new_state;
    needs_rebuild_ = new_state.HasPendingDemand();
    if (!needs_rebuild_) {
      reset_pending_ = false;
      interruption_recovery_pending_ = false;
    }
    return 0;
  } else if (state.prev.render_mode == state.next.render_mode) {
    return_result = apply(state);
  } else {
    // Each side of a mode switch has its own graph. Finish releasing the
    // old one before attempting setup on the other side.
    return_result = apply({state.prev, audio_engine::RebuildBaseline(state.prev)});
    if (return_result == 0) {
      return_result = apply({audio_engine::RebuildBaseline(state.next), state.next});
      // Setup only sees an empty graph, so it cannot tell that the first
      // half of this transition already released a working engine.
      if (return_result != 0 && state.prev.IsAnyEnabled()) {
        needs_rebuild = true;
      }
    }
  }

  // Additional checks for buffer state.
  if (return_result == 0) {
    // Buffer should be playing if output is running.
    if (new_state.IsOutputEnabled()) {
      RTC_DCHECK(audio_device_buffer_->IsPlaying());
      if (!audio_device_buffer_->IsPlaying()) {
        LOGE() << "ModifyEngineState: Buffer should be playing when output is enabled";
      }
    } else {
      RTC_DCHECK(!audio_device_buffer_->IsPlaying());
      if (audio_device_buffer_->IsPlaying()) {
        LOGE() << "ModifyEngineState: Buffer should not be playing when output is disabled";
      }
    }

    // Buffer should be recording if input is running.
    if (new_state.IsInputEnabled()) {
      RTC_DCHECK(audio_device_buffer_->IsRecording());
      if (!audio_device_buffer_->IsRecording()) {
        LOGE() << "ModifyEngineState: Buffer should be recording when input is enabled";
      }
    } else {
      RTC_DCHECK(!audio_device_buffer_->IsRecording());
      if (audio_device_buffer_->IsRecording()) {
        LOGE() << "ModifyEngineState: Buffer should not be recording when input is disabled";
      }
    }

    // Update engine state if no error
    engine_state_ = new_state;
    needs_rebuild_ = false;
    reset_pending_ = false;
    interruption_recovery_pending_ = false;

    if (engine_state_.render_mode == RenderMode::Device && engine_state_.IsAnyEnabled() &&
        engine_device_ != nil) {
      connected_route_snapshot_ = QueryCurrentRouteFormatSnapshot();
    } else {
      connected_route_snapshot_.reset();
    }
  } else if (needs_rebuild) {
    // The failure came after a step that stopped or released something, so
    // the previous state cannot be restored. The engine was torn down to a
    // baseline. Commit the requested state so that the next request, even an
    // identical one, rebuilds it, and still return the error.
    LOGE() << "ModifyEngineState: Committing the requested state with a rebuild pending, error: "
           << return_result;
    engine_state_ = new_state;
    needs_rebuild_ = true;
  } else if (needs_rebuild_) {
    // The retry started from an empty graph. Rolling its setup back must
    // not undo a stop, a mute, a withdrawal of availability or the end of
    // an interruption. Do not pick up new demand from a failed retry.
    engine_state_ = audio_engine::AfterFailedRebuild(old_state, new_state);
    needs_rebuild_ = engine_state_.HasPendingDemand();
  }

  return return_result;
}

int32_t AudioEngineDevice::ApplyManualEngineState(EngineStateUpdate state) {
  RTC_DCHECK_RUN_ON(thread_);
  RTC_DCHECK(engine_device_ == nullptr);

  std::vector<std::function<void()>> rollback_actions;

  auto rollback = [&](int32_t result) {
    // Execute rollback actions in reverse order (LIFO)
    for (auto it = rollback_actions.rbegin(); it != rollback_actions.rend(); ++it) {
      (*it)();
    }

    return result;
  };

  auto outputNode = [this, state]() {
    RTC_DCHECK_RUN_ON(thread_);
    RTC_DCHECK(engine_manual_input_ != nil);
    RTC_DCHECK(state.prev.IsOutputEnabled() || state.next.IsOutputEnabled());
    return engine_manual_input_.outputNode;
  };

  if (state.prev.IsAnyRunning() && !state.next.IsAnyRunning()) {
    LOGI() << "Stopping AVAudioEngine (Manual)...";
    RTC_DCHECK(engine_manual_input_ != nil);
    [engine_manual_input_ stop];

    LOGI() << "Stopping render thread (Manual)...";
    RTC_DCHECK(render_thread_ != nullptr);
    render_thread_->Stop();
    render_thread_ = nullptr;

    LOGI() << "Releasing render buffer (Manual)...";
    RTC_DCHECK(render_buffer_ != nullptr);
    render_buffer_ = nullptr;

    LOGI() << "Releasing read buffer (Manual)...";
    RTC_DCHECK(read_buffer_ != nullptr);
    read_buffer_ = nullptr;

    if (observer_ != nullptr) {
      int32_t result = observer_->OnEngineDidStop(
          engine_manual_input_, state.next.IsOutputEnabled(), state.next.IsInputEnabled());
      if (result != 0) {
        // Teardown hooks cannot fail the operation, see AudioDeviceObserver.
        LOGE() << "Call to OnEngineDidStop returned error: " << result;
      }
    }
  }

  if (!state.next.IsOutputEnabled() && audio_device_buffer_->IsPlaying()) {
    LOGI() << "Stopping playout buffer (Manual)...";
    if (engine_device_ != nullptr) {
      // Rendering must be stopped first.
      RTC_DCHECK(!engine_device_.running);
    }
    audio_device_buffer_->StopPlayout();
  }

  if (!state.next.IsInputEnabled() && audio_device_buffer_->IsRecording()) {
    LOGI() << "Stopping record buffer (Manual)...";
    if (engine_device_ != nullptr) {
      // Rendering must be stopped first.
      RTC_DCHECK(!engine_device_.running);
    }
    audio_device_buffer_->StopRecording();
  }

  if (state.next.IsAnyEnabled() && !state.prev.IsAnyEnabled()) {
    LOGI() << "Creating AVAudioEngine (Manual)...";
    RTC_DCHECK(engine_manual_input_ == nullptr);
    engine_manual_input_ = [[AVAudioEngine alloc] init];

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back create AVAudioEngine (Manual)...";
      engine_manual_input_ = nil;
    });

    NSError* error = nil;
    BOOL res =
        [engine_manual_input_ enableManualRenderingMode:AVAudioEngineManualRenderingModeRealtime
                                                 format:manual_render_rtc_format_
                                      maximumFrameCount:kMaximumFramesPerBuffer
                                                  error:&error];
    if (!res) {
      LOGE() << "Failed to set rendering mode (Manual): " << error.localizedDescription.UTF8String;
      return rollback(kAudioEngineManualRenderingError);
    }

    if (observer_ != nullptr) {
      int32_t result = observer_->OnEngineDidCreate(engine_manual_input_);
      if (result != 0) {
        LOGE() << "Call to OnEngineDidCreate returned error: " << result;
        return rollback(result);
      }
      rollback_actions.push_back([this]() {
        RTC_DCHECK_RUN_ON(thread_);
        // An observer may set up per-engine state in OnEngineDidCreate, such as
        // attaching its own nodes, and only tear it down in OnEngineWillRelease.
        // If a later step fails, the create rollback drops this engine, so tell
        // the observer first. The engine is still valid here because this runs
        // before the create rollback. The result is only logged since the
        // rollback itself cannot be aborted.
        if (observer_ != nullptr) {
          LOGW() << "Create rolled back after OnEngineDidCreate, notifying observer (Manual)";
          int32_t result = observer_->OnEngineWillRelease(engine_manual_input_);
          if (result != 0) {
            LOGE() << "Call to OnEngineWillRelease returned error during rollback: " << result;
          }
        }
      });
    }
  }

  if (state.DidAnyEnable() && observer_ != nullptr) {
    // Invoke here before configuring nodes. In iOS, session configuration is required before
    // enabling AGC, muted talker etc.
    // Manual rendering never instantiates Voice Processing I/O, report false
    // so the value always reflects whether a VPIO unit will actually exist.
    int32_t result = observer_->OnEngineWillEnable(engine_manual_input_,
                                                   state.next.IsOutputEnabled(),
                                                   state.next.IsInputEnabled(),
                                                   /*voice_processing_enabled=*/false);
    if (result != 0) {
      LOGE() << "Call to OnEngineWillEnable returned error: " << result;
      return rollback(result);
    }
    rollback_actions.push_back([this, state]() {
      RTC_DCHECK_RUN_ON(thread_);
      // Compensate the observer if a later step of this enable operation fails.
      // It may have configured and activated the audio session for the enable
      // that will now never happen, and without this call it is never told the
      // engine rolled back. Reuses OnEngineDidDisable with the previous state so
      // existing observers release what they acquired without adopting a new
      // callback. The result is only logged since the rollback itself cannot be
      // aborted.
      if (observer_ != nullptr) {
        LOGW() << "Enable rolled back after OnEngineWillEnable, notifying observer (Manual)";
        int32_t result = observer_->OnEngineDidDisable(
            engine_manual_input_, state.prev.IsOutputEnabled(), state.prev.IsInputEnabled());
        if (result != 0) {
          LOGE() << "Call to OnEngineDidDisable returned error during rollback: " << result;
        }
      }
    });
  }

  if (state.next.IsOutputEnabled() && !state.prev.IsOutputEnabled()) {
    LOGI() << "Enabling output for AVAudioEngine (Manual)...";
    RTC_DCHECK(!engine_manual_input_.running);

    audio_device_buffer_->SetPlayoutSampleRate(manual_render_rtc_format_.sampleRate);
    audio_device_buffer_->SetPlayoutChannels(manual_render_rtc_format_.channelCount);
    RTC_DCHECK(audio_device_buffer_ != nullptr);
    fine_audio_buffer_.reset(new FineAudioBuffer(audio_device_buffer_.get()));

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back output setup (Manual)...";
      fine_audio_buffer_.reset();
    });

  } else if (state.prev.IsOutputEnabled() && !state.next.IsOutputEnabled()) {
    LOGI() << "Disabling output for AVAudioEngine (Manual)...";
    RTC_DCHECK(!engine_manual_input_.running);
  }

  if (state.next.IsInputEnabled() && !state.prev.IsInputEnabled()) {
    LOGI() << "Enabling input for AVAudioEngine (Manual)...";
    RTC_DCHECK(!engine_manual_input_.running);

    audio_device_buffer_->SetRecordingSampleRate(manual_render_rtc_format_.sampleRate);
    audio_device_buffer_->SetRecordingChannels(manual_render_rtc_format_.channelCount);
    RTC_DCHECK(audio_device_buffer_ != nullptr);
    fine_audio_buffer_.reset(new FineAudioBuffer(audio_device_buffer_.get()));

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back input setup (Manual)...";
      fine_audio_buffer_.reset();
    });

    if (this->observer_ != nullptr) {
      NSDictionary* context = @{};
      int32_t result = this->observer_->OnEngineWillConnectInput(
          engine_manual_input_, nil, engine_manual_input_.mainMixerNode, manual_render_rtc_format_,
          context);
      if (result != 0) {
        LOGE() << "Call to OnEngineWillConnectInput returned error: " << result;
        return rollback(result);
      }
    }

    @try {
      [engine_manual_input_ connect:engine_manual_input_.mainMixerNode
                                 to:outputNode()
                             format:manual_render_rtc_format_];
    } @catch (NSException* exception) {
      LOGE() << "Failed to connect manual input nodes: " << exception.reason.UTF8String;
      return rollback(kAudioEngineDeviceFormatError);
    }

  } else if (state.prev.IsInputEnabled() && !state.next.IsInputEnabled()) {
    LOGI() << "Disabling input for AVAudioEngine (Manual)...";
    RTC_DCHECK(!engine_manual_input_.running);
  }

  if (state.DidAnyDisable() && observer_ != nullptr) {
    int32_t result = observer_->OnEngineDidDisable(
        engine_manual_input_, state.next.IsOutputEnabled(), state.next.IsInputEnabled());
    if (result != 0) {
      // Teardown hooks cannot fail the operation, see AudioDeviceObserver.
      LOGE() << "Call to OnEngineDidDisable returned error: " << result;
    }
  }

  // Start playout buffer if output is running
  if (state.next.IsOutputEnabled() && !audio_device_buffer_->IsPlaying()) {
    if (engine_device_ != nullptr) {
      // Rendering must be stopped first.
      RTC_DCHECK(!engine_device_.running);
    }
    LOGI() << "Starting playout buffer (Manual)...";
    audio_device_buffer_->StartPlayout();
    EnsureFineAudioBuffer();
    fine_audio_buffer_->ResetPlayout();

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back playout buffer start (Manual)...";
      if (audio_device_buffer_->IsPlaying()) {
        audio_device_buffer_->StopPlayout();
      }
    });
  }

  // Start recording buffer if input is running
  if (state.next.IsInputEnabled() && !audio_device_buffer_->IsRecording()) {
    if (engine_device_ != nullptr) {
      // Rendering must be stopped first.
      RTC_DCHECK(!engine_device_.running);
    }
    LOGI() << "Starting record buffer (Manual)...";
    audio_device_buffer_->StartRecording();
    EnsureFineAudioBuffer();
    fine_audio_buffer_->ResetRecord();

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back record buffer start (Manual)...";
      if (audio_device_buffer_->IsRecording()) {
        audio_device_buffer_->StopRecording();
      }
    });
  }

  if (state.next.IsAnyRunning() && !state.prev.IsAnyRunning()) {
    if (observer_ != nullptr) {
      int32_t result = observer_->OnEngineWillStart(
          engine_manual_input_, state.next.IsOutputEnabled(), state.next.IsInputEnabled());
      if (result != 0) {
        LOGE() << "Call to OnEngineWillStart returned error: " << result;
        return rollback(result);
      }
    }

    LOGI() << "Allocating render buffer (Manual)...";
    RTC_DCHECK(render_buffer_ == nullptr);
    render_buffer_ = [[AVAudioPCMBuffer alloc] initWithPCMFormat:manual_render_rtc_format_
                                                   frameCapacity:kMaximumFramesPerBuffer];

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back render buffer allocation (Manual)...";
      render_buffer_ = nullptr;
    });

    LOGI() << "Allocating read buffer (Manual)...";
    RTC_DCHECK(read_buffer_ == nullptr);
    read_buffer_ = [[AVAudioPCMBuffer alloc] initWithPCMFormat:manual_render_rtc_format_
                                                 frameCapacity:kMaximumFramesPerBuffer];

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back read buffer allocation (Manual)...";
      read_buffer_ = nullptr;
    });

    LOGI() << "Starting AVAudioEngine (Manual)...";
    NSError* error = nil;

    BOOL start_result = [engine_manual_input_ startAndReturnError:&error];
    if (!start_result) {
      LOGE() << "Failed to start engine after " << kStartEngineMaxRetries << " attempts";
      DebugAudioEngine();
      return rollback(kAudioEnginePlayoutStartError);
    }

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back engine start (Manual)...";
      if (engine_manual_input_ != nil && engine_manual_input_.running) {
        [engine_manual_input_ stop];
      }
    });

    // Assign manual rendering block
    render_block_ = engine_manual_input_.manualRenderingBlock;
    RTC_DCHECK(render_block_ != nullptr);

    // Create render thread
    LOGI() << "Starting render thread (Manual)...";
    RTC_DCHECK(render_thread_ == nullptr);
    render_thread_ = webrtc::Thread::Create();
    render_thread_->SetName("render_thread", nullptr);
    render_thread_->Start();
    render_thread_->PostTask([this] { this->StartRenderLoop(); });

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back render thread start (Manual)...";
      if (render_thread_ != nullptr) {
        render_thread_->Stop();
        render_thread_ = nullptr;
      }
    });
  }

  if (state.prev.IsAnyEnabled() && !state.next.IsAnyEnabled()) {
    if (observer_ != nullptr) {
      int32_t result = observer_->OnEngineWillRelease(engine_manual_input_);
      if (result != 0) {
        // Teardown hooks cannot fail the operation, see AudioDeviceObserver.
        LOGE() << "Call to OnEngineWillRelease returned error: " << result;
      }
    }
    LOGI() << "Releasing AVAudioEngine (Manual)...";
    engine_manual_input_ = nil;
  }

  return 0;
}

int32_t AudioEngineDevice::ApplyDeviceEngineState(EngineStateUpdate state, bool* needs_rebuild,
                                                  bool allow_start_retry) {
  RTC_DCHECK_RUN_ON(thread_);
  RTC_DCHECK(engine_manual_input_ == nullptr);
  RTC_DCHECK(needs_rebuild != nullptr);

  // --- Diagnostic: state transition summary ---
  auto mute_mode_str = [](MuteMode m) -> const char* {
    switch (m) {
      case MuteMode::VoiceProcessing: return "VP";
      case MuteMode::RestartEngine: return "Restart";
      case MuteMode::InputMixer: return "Mixer";
    }
    return "?";
  };

  auto render_mode_str = [](RenderMode m) -> const char* {
    switch (m) {
      case RenderMode::Device: return "Device";
      case RenderMode::Manual: return "Manual";
    }
    return "?";
  };

  auto log_engine_state = [&](const char *label, const EngineState &s) {
    LOGI() << label << ": "
           << "in=" << s.input_enabled << "/" << s.input_running << " out=" << s.output_enabled << "/"
           << s.output_running << " persistent=" << s.input_enabled_persistent_mode << " muted=" << s.input_muted
           << " platformVpAllowed=" << s.platform_voice_processing_allowed << " vp=" << s.voice_processing_enabled
           << " vpBypass=" << s.voice_processing_bypassed << " agc=" << s.voice_processing_agc_enabled
           << " builtinAec=" << s.built_in_aec_enabled << " builtinNs=" << s.built_in_ns_enabled
           << " mute_mode=" << mute_mode_str(s.mute_mode) << " render=" << render_mode_str(s.render_mode)
           << " interrupted=" << s.is_interrupted << " in_avail=" << s.input_available
           << " out_avail=" << s.output_available << " inDev=" << s.input_device_id << " outDev=" << s.output_device_id
           << " defInUpd=" << s.default_input_device_update_count
           << " defOutUpd=" << s.default_output_device_update_count << " | IsInEnabled=" << s.IsInputEnabled()
           << " IsOutEnabled=" << s.IsOutputEnabled() << " IsInRunning=" << s.IsInputRunning()
           << " IsOutRunning=" << s.IsOutputRunning();
  };

  log_engine_state(" [State] prev", state.prev);
  log_engine_state(" [State] next", state.next);

  LOGI() << " [State] decisions: "
         << "restart=" << state.IsEngineRestartRequired()
         << " recreate=" << state.IsEngineRecreateRequired()
         << " graphChanged=" << state.DidUpdateAudioGraph()
         << " vpChanged=" << state.DidUpdateVoiceProcessingEnabled()
         << " muteChanged=" << state.DidUpdateMuteMode()
         << " interrupted=" << state.DidBeginInterruption()
         << " uninterrupted=" << state.DidEndInterruption()
         << " inDevChanged=" << state.DidUpdateInputDevice()
         << " outDevChanged=" << state.DidUpdateOutputDevice()
         << " defInDevChanged=" << state.DidUpdateDefaultInputDevice()
         << " defOutDevChanged=" << state.DidUpdateDefaultOutputDevice();

  // Log actual hardware state if engine exists.
  if (engine_device_ != nil) {
    LOGI() << " [HW] engine: running=" << engine_device_.running
           << " attachedNodes=" << engine_device_.attachedNodes.count;
    if (input_mixer_node_ != nil) {
      LOGI() << " [HW] mixerNode: volume=" << input_mixer_node_.outputVolume;
    }
  } else {
    LOGI() << " [HW] engine: nil";
  }

  // Which steps this transition takes, see PlanDeviceTransition. Steps that
  // also depend on runtime facts (whether the engine runs, whether a buffer
  // plays) check those here.
  const TransitionPlan plan = audio_engine::PlanDeviceTransition(state);

  // Whether VP was previously configured on the current hardware's inputNode.
  // False after engine recreate (fresh engine, VP defaults to off) or when
  // input was not previously enabled (VP never applied to hardware).
  // Used to derive effective previous values for all VP properties without
  // potentially unsafe hardware reads.
  const bool vp_was_configured = plan.voice_processing_was_configured;

  std::vector<std::function<void()>> rollback_actions;

  // Set once a step stopped or released something. The rollback actions do
  // not restore those steps, so a failure after one tears down to a baseline
  // instead of returning to the previous state.
  bool destructive_step_ran = false;
  // Whether the observer holds an enable, as far as the hooks it got tell.
  bool observer_enabled = state.prev.IsAnyEnabled();

  auto rollback = [&](int32_t result) {
    // Execute rollback actions in reverse order (LIFO)
    for (auto it = rollback_actions.rbegin(); it != rollback_actions.rend(); ++it) {
      (*it)();
    }

    if (destructive_step_ran) {
      TearDownAfterFailedTransition(observer_enabled);
      *needs_rebuild = true;
    }

    return result;
  };

  // --------------------------------------------------------------------------------------------
  // Step: Stop AVAudioEngine
  //
  // An engine started during an interruption is still set up as running when
  // the interruption ends. If the session was deactivated meanwhile, the engine
  // stopped without this step, so run it before the start below.
  const bool engine_stopped_during_interruption =
      plan.stop_engine_if_stopped_during_interruption && configuration_observer_ != nullptr &&
      !engine_device_.running;
  if (plan.stop_engine || engine_stopped_during_interruption) {
    LOGI() << "Stopping AVAudioEngine...";

    if (configuration_observer_ != nullptr) {
      NSNotificationCenter* center = [NSNotificationCenter defaultCenter];
      [center removeObserver:(__bridge_transfer id)configuration_observer_
                        name:AVAudioEngineConfigurationChangeNotification
                      object:nil];
      configuration_observer_ = nil;
    }

    if (engine_device_ != nil) {
      [engine_device_ stop];
      destructive_step_ran = true;

      if (observer_ != nullptr) {
        int32_t result = observer_->OnEngineDidStop(engine_device_, state.next.IsOutputEnabled(),
                                                    state.next.IsInputEnabled());
        if (result != 0) {
          // Teardown hooks cannot fail the operation, see AudioDeviceObserver.
          LOGE() << "Call to OnEngineDidStop returned error: " << result;
        }
      }
    }
  }

  // --------------------------------------------------------------------------------------------
  // Step: Stop playout buffer
  //
  if (plan.stop_playout_buffer && audio_device_buffer_->IsPlaying()) {
    LOGI() << "Stopping Playout buffer...";
    if (engine_device_ != nullptr) {
      // Rendering must be stopped first.
      RTC_DCHECK(!engine_device_.running);
    }
    audio_device_buffer_->StopPlayout();
    destructive_step_ran = true;
  }

  // --------------------------------------------------------------------------------------------
  // Step: Stop recording buffer
  //
  if (plan.stop_record_buffer && audio_device_buffer_->IsRecording()) {
    LOGI() << "Stopping Record buffer...";
    if (engine_device_ != nullptr) {
      // Rendering must be stopped first.
      RTC_DCHECK(!engine_device_.running);
    }
    audio_device_buffer_->StopRecording();
    destructive_step_ran = true;
  }

  // --------------------------------------------------------------------------------------------
  // Step: Recreate AVAudioEngine
  //
  if (plan.release_engine) {
    LOGI() << "Recreate required, releasing AVAudioEngine...";

    if (engine_device_ != nil) {
      StopDeviceEngineAudioUnits();
      destructive_step_ran = true;
    }

    if (observer_ != nullptr && engine_device_ != nil) {
      int32_t result = observer_->OnEngineWillRelease(engine_device_);
      if (result != 0) {
        // Teardown hooks cannot fail the operation, see AudioDeviceObserver.
        LOGE() << "Call to OnEngineWillRelease returned error: " << result;
      }
    }

    engine_device_ = nil;
  }

  // --------------------------------------------------------------------------------------------
  // Step: Create AVAudioEngine
  //
  if (plan.create_engine) {
    LOGI() << "Creating AVAudioEngine (device)...";
    RTC_DCHECK(engine_device_ == nil);

    engine_device_ = [[AVAudioEngine alloc] init];
    // Per engine instance: a fresh engine has no input node yet. This is the
    // only place the flag needs resetting, it is unobservable while
    // engine_device_ is nil.
    input_node_instantiated_ = false;

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back create AVAudioEngine (device)...";
      engine_device_ = nil;
    });

    if (observer_ != nullptr) {
      int32_t result = observer_->OnEngineDidCreate(engine_device_);
      if (result != 0) {
        LOGE() << "Call to OnEngineDidCreate returned error: " << result;
        return rollback(result);
      }
      rollback_actions.push_back([this, &destructive_step_ran, &observer_enabled]() {
        RTC_DCHECK_RUN_ON(thread_);
        // A failed recreate cannot return to the released engine, so the
        // teardown leaves nothing enabled. Report the disable here, on the
        // engine the observer still knows, before its release.
        if (destructive_step_ran && observer_enabled && observer_ != nullptr) {
          int32_t result = observer_->OnEngineDidDisable(engine_device_, false, false);
          if (result != 0) {
            LOGE() << "Call to OnEngineDidDisable returned error during rollback: " << result;
          }
          observer_enabled = false;
        }
        // An observer may set up per-engine state in OnEngineDidCreate, such as
        // attaching its own nodes, and only tear it down in OnEngineWillRelease.
        // If a later step fails, the create rollback drops this engine, so tell
        // the observer first. The engine is still valid here because this runs
        // before the create rollback. The result is only logged since the
        // rollback itself cannot be aborted.
        if (observer_ != nullptr) {
          LOGW() << "Create rolled back after OnEngineDidCreate, notifying observer";
          int32_t result = observer_->OnEngineWillRelease(engine_device_);
          if (result != 0) {
            LOGE() << "Call to OnEngineWillRelease returned error during rollback: " << result;
          }
        }
      });
    }
  }

  // --------------------------------------------------------------------------------------------
  // Step: Trigger "engine will enable" event
  //
  if (plan.will_enable && observer_ != nullptr) {
    // Invoke here before configuring nodes. In iOS, session configuration is required before
    // enabling AGC, muted talker etc.
    // Voice processing is resolved in `state.next` but not committed to
    // `engine_state_` yet, so observers cannot read it back and it is passed
    // explicitly instead. The simulator never instantiates Voice Processing
    // I/O (the configure step is skipped there), report false so the value
    // always reflects whether a VPIO unit will actually exist.
#if TARGET_OS_SIMULATOR
    const bool will_enable_voice_processing = false;
#else
    const bool will_enable_voice_processing = state.next.voice_processing_enabled;
#endif
    int32_t result = observer_->OnEngineWillEnable(engine_device_, state.next.IsOutputEnabled(),
                                                   state.next.IsInputEnabled(),
                                                   will_enable_voice_processing);
    if (result != 0) {
      LOGE() << "Call to OnEngineWillEnable returned error: " << result;
      return rollback(result);
    }
    observer_enabled = true;
    rollback_actions.push_back([this, state, &destructive_step_ran]() {
      RTC_DCHECK_RUN_ON(thread_);
      // Only restore the observer's previous state when the graph can be
      // restored too. Otherwise the create rollback or final teardown
      // reports a single full disable on the last accepted engine.
      if (!destructive_step_ran && observer_ != nullptr) {
        LOGW() << "Enable rolled back after OnEngineWillEnable, notifying observer";
        int32_t result = observer_->OnEngineDidDisable(engine_device_, state.prev.IsOutputEnabled(),
                                                       state.prev.IsInputEnabled());
        if (result != 0) {
          LOGE() << "Call to OnEngineDidDisable returned error during rollback: " << result;
        }
      }
    });
  }

  // --------------------------------------------------------------------------------------------
  // Step: Check the session category after the observer configured it.
  //
#if !TARGET_OS_OSX
  if (plan.check_session_category) {
    NSString* category = [AVAudioSession sharedInstance].category;
    bool isCategoryValid = IsAudioSessionCategoryValid(category, state.next.IsInputEnabled(),
                                                       state.next.IsOutputEnabled());
    LOGI() << "AudioEngine pre-enable check, audio session category: " << (isCategoryValid ? "true" : "false");
    if (!isCategoryValid) {
      return rollback(kAudioEngineErrorAudioSessionInvalidCategory);
    }
  }
#endif

  // --------------------------------------------------------------------------------------------
  // Step: Configure Voice-Processing I/O
  //
  if (plan.configure_voice_processing) {
#if TARGET_OS_SIMULATOR
    LOGI() << "setVoiceProcessingEnabled (input): "
           << (state.next.voice_processing_enabled ? "YES" : "NO") << " (Ignored on Simulator)";
#else
    LOGI() << "setVoiceProcessingEnabled (input): " << (state.next.voice_processing_enabled ? "YES" : "NO");
    NSError* error = nil;
    BOOL set_vp_result = NO;
    @try {
      set_vp_result = [InputNode(state) setVoiceProcessingEnabled:state.next.voice_processing_enabled
                                                       error:&error];
    } @catch (NSException* exception) {
      LOGE() << "setVoiceProcessingEnabled threw exception: "
             << exception.reason.UTF8String;
      return rollback(kAudioEngineVoiceProcessingError);
    }
    if (!set_vp_result) {
      LOGE() << "setVoiceProcessingEnabled error: "
             << (error != nil ? error.localizedDescription.UTF8String : "unknown");
      return rollback(kAudioEngineVoiceProcessingError);
    }
    LOGI() << "setVoiceProcessingEnabled (input) result: YES";
#endif

    if (state.next.voice_processing_enabled) {
      // After VP (re)enable, ensure mute starts clean for restart-engine mode.
      // VP mute defaults to false on fresh enable; set unconditionally to avoid
      // a potentially unsafe hardware read.
      if (state.next.mute_mode == MuteMode::RestartEngine) {
        InputNode(state).voiceProcessingInputMuted = false;
      }

      // Muted talker detection.
      if (@available(iOS 17.0, macCatalyst 17.0, macOS 14.0, tvOS 17.0, visionOS 1.0, *)) {
        auto listener_block = ^(AVAudioVoiceProcessingSpeechActivityEvent event) {
          LOGI() << "AVAudioVoiceProcessingSpeechActivityEvent: " << event;
          RTC_DCHECK(event == AVAudioVoiceProcessingSpeechActivityStarted ||
                     event == AVAudioVoiceProcessingSpeechActivityEnded);
          AudioDeviceModule::SpeechActivityEvent rtc_event =
              (event == AVAudioVoiceProcessingSpeechActivityStarted
                   ? AudioDeviceModule::SpeechActivityEvent::kStarted
                   : AudioDeviceModule::SpeechActivityEvent::kEnded);

          thread_->PostTask(SafeTask(safety_, [this, rtc_event] {
            RTC_DCHECK_RUN_ON(thread_);  // Silence warning.
            if (this->observer_ != nullptr) {
              this->observer_->OnSpeechActivityEvent(rtc_event);
            }
          }));
        };

        BOOL set_listener_result = [InputNode(state) setMutedSpeechActivityEventListener:listener_block];
        if (set_listener_result) {
          LOGI() << "setMutedSpeechActivityEventListener success";
        } else {
          LOGW() << "setMutedSpeechActivityEventListener failed, ensure AVAudioSession.Mode is "
                    "videoChat or voiceChat.";
        }
      }
    }
  }

  // --------------------------------------------------------------------------------------------
  // Step: Enable output
  //
  if (plan.enable_output) {
    LOGI() << "Enabling output for AVAudioEngine...";
    RTC_DCHECK(!engine_device_.running);

    AVAudioFormat* output_node_format = [OutputNode(state) outputFormatForBus:0];

    LOGI() << "Output format sampleRate: " << output_node_format.sampleRate
           << " channels: " << output_node_format.channelCount
           << " formatID: " << output_node_format.streamDescription->mFormatID
           << " formatFlags: " << output_node_format.streamDescription->mFormatFlags
           << " bytesPerPacket: " << output_node_format.streamDescription->mBytesPerPacket
           << " framesPerPacket: " << output_node_format.streamDescription->mFramesPerPacket
           << " bytesPerFrame: " << output_node_format.streamDescription->mBytesPerFrame
           << " channelsPerFrame: " << output_node_format.streamDescription->mChannelsPerFrame
           << " bitsPerChannel: " << output_node_format.streamDescription->mBitsPerChannel;

    if (output_node_format.sampleRate == 0 || output_node_format.channelCount == 0) {
      LOGE() << "Output device not available, sampleRate=" << output_node_format.sampleRate
             << ", channelCount=" << output_node_format.channelCount;
      return rollback(kAudioEnginePlayoutDeviceNotAvailableError);
    }

    AVAudioFormat* engine_output_format = [[AVAudioFormat alloc]
        initWithCommonFormat:output_node_format.commonFormat  // Usually float32
                  sampleRate:output_node_format.sampleRate
                    channels:1
                 interleaved:output_node_format.interleaved];

    audio_device_buffer_->SetPlayoutSampleRate(engine_output_format.sampleRate);
    audio_device_buffer_->SetPlayoutChannels(engine_output_format.channelCount);
    RTC_DCHECK(audio_device_buffer_ != nullptr);
    fine_audio_buffer_.reset(new FineAudioBuffer(audio_device_buffer_.get()));

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back output fine audio buffer setup (Device)...";
      fine_audio_buffer_.reset();
    });

    AVAudioFormat* rtc_output_format =
        [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                         sampleRate:engine_output_format.sampleRate
                                           channels:1
                                        interleaved:YES];

    AVAudioSourceNodeRenderBlock source_block =
        ^OSStatus(BOOL* isSilence, const AudioTimeStamp* timestamp, AVAudioFrameCount frameCount,
                  AudioBufferList* outputData) {
          RTC_DCHECK(outputData->mNumberBuffers == 1);

          int16_t* dest_buffer = (int16_t*)outputData->mBuffers[0].mData;

          fine_audio_buffer_->GetPlayoutData(
              webrtc::ArrayView<int16_t>(static_cast<int16_t*>(dest_buffer), frameCount),
              kFixedPlayoutDelayEstimate);

          return noErr;
        };

    source_node_ = [[AVAudioSourceNode alloc] initWithFormat:rtc_output_format
                                                 renderBlock:source_block];
    [engine_device_ attachNode:source_node_];

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back source node setup (Device)...";
      if (source_node_ != nil && [engine_device_.attachedNodes containsObject:source_node_]) {
        @try {
          [engine_device_ detachNode:source_node_];
        } @catch (NSException* exception) {
          LOGW() << "Failed to detach source node during rollback: " << exception.reason.UTF8String;
        }
      }
      source_node_ = nil;
    });

    @try {
      [engine_device_ connect:source_node_
                           to:engine_device_.mainMixerNode
                       format:engine_output_format];

      // mainMixerNode -> outputNode is connected by default by AVAudioEngine, but we connect anyways
      // with format.
      [engine_device_ connect:engine_device_.mainMixerNode
                           to:OutputNode(state)
                       format:engine_output_format];
    } @catch (NSException* exception) {
      LOGE() << "Failed to connect output nodes: " << exception.reason.UTF8String;
      return rollback(kAudioEngineDeviceFormatError);
    }

    if (this->observer_ != nullptr) {
      NSDictionary* context = @{};
      int32_t result =
          this->observer_->OnEngineWillConnectOutput(engine_device_, engine_device_.mainMixerNode,
                                                     OutputNode(state), engine_output_format, context);
      if (result != 0) {
        LOGE() << "Call to OnEngineWillConnectOutput returned error: " << result;
        return rollback(result);
      }
    }

  } else if (plan.disable_output) {
    LOGI() << "Disabling output for AVAudioEngine...";
    RTC_DCHECK(!engine_device_.running);
    destructive_step_ran = true;

    // Detach source node
    if (source_node_ != nil) {
      if (![engine_device_.attachedNodes containsObject:source_node_]) {
        LOGW() << "Attempted to detach a node that wasn't attached to the engine";
      } else {
        @try {
          [engine_device_ detachNode:source_node_];
        } @catch (NSException* exception) {
          LOGW() << "Failed to detach node: " << exception.reason.UTF8String;
        }
      }
      source_node_ = nil;
    }
  }

  // --------------------------------------------------------------------------------------------
  // Step: Enable input
  //
  if (plan.enable_input) {
    LOGI() << "Enabling input for AVAudioEngine...";
    RTC_DCHECK(!engine_device_.running);

    // Apple: When the engine renders to and from an audio device, the AVAudioSession category and
    // the availability of hardware determines whether an app performs input (for example, input
    // hardware isn’t available in tvOS). Check the input node’s input format (specifically, the
    // hardware format) for a nonzero sample rate and channel count to see if input is in an enabled
    // state. Trying to perform input through the input node when it isn’t available or in an
    // enabled state causes the engine to throw an error (when possible) or an exception.
    AVAudioFormat* input_node_format = [InputNode(state) outputFormatForBus:0];
    // Example formats:
    // Airpods: 1 ch,  24000 Hz, Float32
    // Mac: 9 ch,  48000 Hz, Float32
    LOGI() << "Input format sampleRate: " << input_node_format.sampleRate
           << " channels: " << input_node_format.channelCount
           << " formatID: " << input_node_format.streamDescription->mFormatID
           << " formatFlags: " << input_node_format.streamDescription->mFormatFlags
           << " bytesPerPacket: " << input_node_format.streamDescription->mBytesPerPacket
           << " framesPerPacket: " << input_node_format.streamDescription->mFramesPerPacket
           << " bytesPerFrame: " << input_node_format.streamDescription->mBytesPerFrame
           << " channelsPerFrame: " << input_node_format.streamDescription->mChannelsPerFrame
           << " bitsPerChannel: " << input_node_format.streamDescription->mBitsPerChannel;

    // Check if the input node format is valid (has non-zero sample rate and channel count)
    if (input_node_format.sampleRate == 0 || input_node_format.channelCount == 0) {
      LOGE() << "Input device not available, sampleRate=" << input_node_format.sampleRate
             << ", channelCount=" << input_node_format.channelCount;
      return rollback(kAudioEngineRecordingDeviceNotAvailableError);
    }

    input_mixer_node_ = [[AVAudioMixerNode alloc] init];
    [engine_device_ attachNode:input_mixer_node_];

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back input mixer node setup (Device)...";
      if (input_mixer_node_ != nil &&
          [engine_device_.attachedNodes containsObject:input_mixer_node_]) {
        @try {
          [engine_device_ detachNode:input_mixer_node_];
        } @catch (NSException* exception) {
          LOGW() << "Failed to detach input mixer node during rollback: "
                 << exception.reason.UTF8String;
        }
      }
      input_mixer_node_ = nil;
    });

    // When VoiceProcessingIO is enabled, channels must be reduced from Mac's default 9 channels
    // to 2 or lower.
    AVAudioFormat* engine_input_format = [[AVAudioFormat alloc]
        initWithCommonFormat:input_node_format.commonFormat  // Usually float32
                  sampleRate:input_node_format.sampleRate
                    channels:1
                 interleaved:input_node_format.interleaved];

    AVAudioFormat* rtc_input_format =
        [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                         sampleRate:engine_input_format.sampleRate
                                           channels:1
                                        interleaved:YES];

    audio_device_buffer_->SetRecordingSampleRate(rtc_input_format.sampleRate);
    audio_device_buffer_->SetRecordingChannels(rtc_input_format.channelCount);
    RTC_DCHECK(audio_device_buffer_ != nullptr);
    fine_audio_buffer_.reset(new FineAudioBuffer(audio_device_buffer_.get()));

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back input fine audio buffer setup (Device)...";
      fine_audio_buffer_.reset();
    });

    // Prepare Float32 -> Int16 converter.
    if (converter_ref_ == nullptr) {
      OSStatus err = AudioConverterNew(engine_input_format.streamDescription,
                                       rtc_input_format.streamDescription, &converter_ref_);
      if (err != noErr) {
        LOGE() << "Failed to create audio converter, error: " << err;
        return rollback(kAudioEngineDeviceFormatError);
      }

      rollback_actions.push_back([this]() {
        RTC_DCHECK_RUN_ON(thread_);
        LOGI() << "Rolling back audio converter setup (Device)...";
        if (converter_ref_ != nullptr) {
          AudioConverterDispose(converter_ref_);
          converter_ref_ = nullptr;
        }
      });
    }

    // Prepare buffer for Int16 converter.
    if (converter_buffer_ == nil) {
      converter_buffer_ = [[AVAudioPCMBuffer alloc] initWithPCMFormat:rtc_input_format
                                                        frameCapacity:kMaximumFramesPerBuffer];

      rollback_actions.push_back([this]() {
        RTC_DCHECK_RUN_ON(thread_);
        LOGI() << "Rolling back converter buffer setup (Device)...";
        converter_buffer_ = nil;
      });
    }

    // Convert to Int16 buffers within the sink block.
    AVAudioSinkNodeReceiverBlock sink_block =
        ^OSStatus(const AudioTimeStamp* timestamp, AVAudioFrameCount frameCount,
                  const AudioBufferList* inputData) {
          RTC_DCHECK(inputData->mNumberBuffers == 1);

          AudioBufferList* converter_buffer_abl =
              const_cast<AudioBufferList*>(converter_buffer_.audioBufferList);
          RTC_DCHECK(converter_buffer_abl->mNumberBuffers == inputData->mNumberBuffers);

          // Fails for conversions where there is a variation between the input and output data
          // buffer sizes.
          converter_buffer_abl->mBuffers[0].mDataByteSize = inputData->mBuffers[0].mDataByteSize;

          RTC_DCHECK(converter_buffer_abl->mBuffers[0].mDataByteSize ==
                     inputData->mBuffers[0].mDataByteSize);

          OSStatus err = AudioConverterConvertComplexBuffer(converter_ref_, frameCount, inputData,
                                                            converter_buffer_abl);
          RTC_DCHECK(err == noErr);

          const int16_t* rtc_buffer = (int16_t*)converter_buffer_abl->mBuffers[0].mData;  // Float32
          const int64_t capture_time_ns = timestamp->mHostTime * machTickUnitsToNanoseconds_;

          fine_audio_buffer_->DeliverRecordedData(
              webrtc::ArrayView<const int16_t>(rtc_buffer, frameCount), kFixedRecordDelayEstimate,
              capture_time_ns);

          return noErr;
        };

    NSMutableArray<AVAudioConnectionPoint*>* input_mixer_connections = [NSMutableArray array];

    if (observer_ != nullptr) {
      NSDictionary* context = @{
        kAudioEngineInputMixerNodeKey : input_mixer_node_,
      };
      int32_t result = observer_->OnEngineWillConnectInput(
          engine_device_, InputNode(state), input_mixer_node_, engine_input_format, context);
      if (result != 0) {
        LOGE() << "Call to OnEngineWillConnectInput returned error: " << result;
        return rollback(result);
      }
    }

    for (AVAudioNodeBus bus = 0; bus < input_mixer_node_.numberOfInputs; bus++) {
      AVAudioConnectionPoint* cp = [engine_device_ inputConnectionPointForNode:input_mixer_node_
                                                                      inputBus:bus];
      if (cp) {
        [input_mixer_connections addObject:cp];
      }
    }

    LOGI() << "input mixer connection count: " << input_mixer_connections.count;
    @try {
      if (input_mixer_connections.count == 0) {
        LOGI() << "Nothing connected to input mixer, connecting input node...";
        // Default implementation.
        [engine_device_ connect:InputNode(state) to:input_mixer_node_ format:engine_input_format];
      }
    } @catch (NSException* exception) {
      LOGE() << "Failed to connect input nodes: " << exception.reason.UTF8String;
      return rollback(kAudioEngineDeviceFormatError);
    }

    sink_node_ = [[AVAudioSinkNode alloc] initWithReceiverBlock:sink_block];
    [engine_device_ attachNode:sink_node_];

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back sink node setup (Device)...";
      if (sink_node_ != nil && [engine_device_.attachedNodes containsObject:sink_node_]) {
        @try {
          [engine_device_ detachNode:sink_node_];
        } @catch (NSException* exception) {
          LOGW() << "Failed to detach sink node during rollback: " << exception.reason.UTF8String;
        }
      }
      sink_node_ = nil;
    });

    @try {
      [engine_device_ connect:input_mixer_node_ to:sink_node_ format:engine_input_format];
    } @catch (NSException* exception) {
      LOGE() << "Failed to connect input mixer to sink node: " << exception.reason.UTF8String;
      return rollback(kAudioEngineDeviceFormatError);
    }

  } else if (plan.disable_input) {
    LOGI() << "Disabling input for AVAudioEngine...";
    RTC_DCHECK(!engine_device_.running);
    destructive_step_ran = true;

    // If disabling input, always unmute the voice-processing input mute.
    // Set unconditionally to avoid a potentially unsafe VP property read.
    if (state.prev.voice_processing_enabled) {
      LOGI() << "Update mute (voice processing) unmuting vp for stop-recording";
      InputNode(state).voiceProcessingInputMuted = false;
    }

    // Detach input mixer node
    if (input_mixer_node_ != nil) {
      if (![engine_device_.attachedNodes containsObject:input_mixer_node_]) {
        LOGW() << "Attempted to detach a node that wasn't attached to the engine";
      } else {
        @try {
          [engine_device_ detachNode:input_mixer_node_];
        } @catch (NSException* exception) {
          LOGW() << "Failed to detach node: " << exception.reason.UTF8String;
        }
        input_mixer_node_ = nil;
      }
    }

    // Detach sink node
    if (sink_node_ != nil) {
      if (![engine_device_.attachedNodes containsObject:sink_node_]) {
        LOGW() << "Attempted to detach a node that wasn't attached to the engine";
      } else {
        @try {
          [engine_device_ detachNode:sink_node_];
        } @catch (NSException* exception) {
          LOGW() << "Failed to detach node: " << exception.reason.UTF8String;
        }
        sink_node_ = nil;
      }
    }

    // Dispose Float32 -> Int16 converter.
    if (converter_ref_ != nullptr) {
      OSStatus err = AudioConverterDispose(converter_ref_);
      RTC_DCHECK(err == noErr);
      converter_ref_ = nullptr;
    }

    // Release buffer for Int16 converter.
    converter_buffer_ = nil;
  }

  // --------------------------------------------------------------------------------------------
  // Step: Trigger "engine did disable" event
  //
  if (plan.did_disable && observer_ != nullptr) {
    if (engine_device_ != nil) {
      int32_t result = observer_->OnEngineDidDisable(engine_device_, state.next.IsOutputEnabled(),
                                                     state.next.IsInputEnabled());
      if (result != 0) {
        // Teardown hooks cannot fail the operation, see AudioDeviceObserver.
        LOGE() << "Call to OnEngineDidDisable returned error: " << result;
      }
    } else {
      LOGE() << "No engine to pass to OnEngineDidDisable";
    }
    observer_enabled = state.next.IsAnyEnabled();
  }

  // --------------------------------------------------------------------------------------------
  // Step: Run-time mute toggling (voice processing).
  // VP mute should be on ONLY when VoiceProcessing mode is active AND input is muted.
  //
  if (state.next.IsInputEnabled() && state.next.voice_processing_enabled) {
    bool should_vp_mute =
        (state.next.mute_mode == MuteMode::VoiceProcessing) && state.next.input_muted;
    bool prev_vp_mute = vp_was_configured &&
        (state.prev.mute_mode == MuteMode::VoiceProcessing) && state.prev.input_muted;
    if (should_vp_mute != prev_vp_mute) {
      LOGI() << "Update mute (voice processing): " << should_vp_mute;
      InputNode(state).voiceProcessingInputMuted = should_vp_mute;
    }
  }

  // --------------------------------------------------------------------------------------------
  // Step: Run-time mute toggling (input mixer).
  // Mixer volume should be 0 ONLY when InputMixer mode is active AND input is muted.
  //
  if (state.next.IsInputEnabled() && input_mixer_node_ != nil) {
    float mixer_volume =
        (state.next.mute_mode == MuteMode::InputMixer && state.next.input_muted) ? 0.0f : 1.0f;
    if (input_mixer_node_.outputVolume != mixer_volume) {
      LOGI() << "Update mute (input mixer): " << (mixer_volume == 0.0f);
      input_mixer_node_.outputVolume = mixer_volume;
    }
  }

  // --------------------------------------------------------------------------------------------
  // Step: Configure other audio ducking
  //
#if !TARGET_OS_TV
  if (plan.configure_ducking) {
    // Other audio ducking.
    // iOS 17.0+, iPadOS 17.0+, Mac Catalyst 17.0+, macOS 14.0+, visionOS 1.0+
    if (@available(iOS 17.0, macCatalyst 17.0, macOS 14.0, visionOS 1.0, *)) {
      AVAudioVoiceProcessingOtherAudioDuckingConfiguration ducking_config;
      ducking_config.enableAdvancedDucking = state.next.advanced_ducking;
      ducking_config.duckingLevel = ToAVDuckingLevel(state.next.ducking_level);

      LOGI() << "setVoiceProcessingOtherAudioDuckingConfiguration";
      InputNode(state).voiceProcessingOtherAudioDuckingConfiguration = ducking_config;
    }
  }
#endif

  // --------------------------------------------------------------------------------------------
  // Step: Bypass voice processing
  //
  if (plan.configure_voice_processing_bypass) {
    LOGI() << "setting voiceProcessingBypassed: " << state.next.voice_processing_bypassed;
    InputNode(state).voiceProcessingBypassed = state.next.voice_processing_bypassed;
  }

  // --------------------------------------------------------------------------------------------
  // Step: Configure AGC
  //
  if (plan.configure_agc) {
    LOGI() << "setting voiceProcessingAGCEnabled: " << state.next.voice_processing_agc_enabled;
    InputNode(state).voiceProcessingAGCEnabled = state.next.voice_processing_agc_enabled;
  }

  // --------------------------------------------------------------------------------------------
  // Step: Configure device (macOS only)
  //
#if TARGET_OS_OSX
  if (plan.configure_devices) {
    if (state.next.IsInputEnabled()) {
      uint32_t requested_input_device_id = state.next.input_device_id;

      if (requested_input_device_id != kAudioObjectUnknown) {
        auto input_device_name = mac_audio_utils::GetDeviceName(requested_input_device_id);
        LOGI() << "Setting input device: " << input_device_name.value_or("Unknown") << " ("
               << requested_input_device_id << ")";

        AudioUnit input_unit = InputNode(state).audioUnit;
        OSStatus set_input_err = AudioUnitSetProperty(
            input_unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 1,
            &requested_input_device_id, sizeof(requested_input_device_id));
        if (set_input_err != noErr) {
          LOGE() << "Failed to set input device: requested=" << requested_input_device_id
                 << ", error: " << set_input_err;
          return rollback(kAudioEngineRecordingDeviceNotAvailableError);
        }
      } else {
        // For default routing, avoid forcing kAudioOutputUnitProperty_CurrentDevice. On macOS this
        // can fail during VoiceProcessingIO reconfiguration and the engine already follows the
        // system default route.
        LOGI() << "Using default input device";
      }
    }

    if (state.next.IsOutputEnabled()) {
      uint32_t output_deviceId = state.next.output_device_id;
      if (output_deviceId != kAudioObjectUnknown) {
        auto output_device_name = mac_audio_utils::GetDeviceName(output_deviceId);
        LOGI() << "Setting output device: " << output_device_name.value_or("Unknown") << " ("
               << output_deviceId << ")";
        AudioUnit outputUnit = OutputNode(state).audioUnit;
        OSStatus err = AudioUnitSetProperty(outputUnit, kAudioOutputUnitProperty_CurrentDevice,
                                            kAudioUnitScope_Global, 0, &output_deviceId,
                                            sizeof(output_deviceId));
        if (err != noErr) {
          LOGE() << "Failed to set output device: " << output_deviceId << ", error: " << err;
          return rollback(kAudioEnginePlayoutDeviceNotAvailableError);
        }
      } else {
        LOGI() << "Using default output device";
      }
    }
  }
#endif

  // --------------------------------------------------------------------------------------------
  // Step: Start playout buffer
  //
  if (plan.start_playout_buffer && !audio_device_buffer_->IsPlaying()) {
    if (engine_device_ != nullptr) {
      // Rendering must be stopped first.
      RTC_DCHECK(!engine_device_.running);
    }
    LOGI() << "Starting Playout buffer...";
    audio_device_buffer_->StartPlayout();
    EnsureFineAudioBuffer();
    fine_audio_buffer_->ResetPlayout();

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back playout buffer start (Device)...";
      if (audio_device_buffer_->IsPlaying()) {
        audio_device_buffer_->StopPlayout();
      }
    });
  }

  // --------------------------------------------------------------------------------------------
  // Step: Start recording buffer
  //
  if (plan.start_record_buffer && !audio_device_buffer_->IsRecording()) {
    if (engine_device_ != nullptr) {
      // Rendering must be stopped first.
      RTC_DCHECK(!engine_device_.running);
    }
    LOGI() << "Starting Record buffer...";
    audio_device_buffer_->StartRecording();
    EnsureFineAudioBuffer();
    fine_audio_buffer_->ResetRecord();

    rollback_actions.push_back([this]() {
      RTC_DCHECK_RUN_ON(thread_);
      LOGI() << "Rolling back record buffer start (Device)...";
      if (audio_device_buffer_->IsRecording()) {
        audio_device_buffer_->StopRecording();
      }
    });
  }

  // --------------------------------------------------------------------------------------------
  // Step: Start engine
  //
  if (plan.start_engine || plan.start_engine_if_not_running) {
    // An engine started during the interruption may still be running at its
    // end. Starting it again would register a second configuration observer.
    const bool resume_after_interruption =
        plan.start_engine_if_not_running && !engine_device_.running;
    // The begin already stopped this engine. A failed resume cannot roll
    // back to running or count on a second interruption end to retry.
    if (resume_after_interruption && state.prev.IsAnyRunning()) {
      destructive_step_ran = true;
    }
    if (plan.start_engine || resume_after_interruption) {
      if (observer_ != nullptr) {
        int32_t result = observer_->OnEngineWillStart(engine_device_, state.next.IsOutputEnabled(),
                                                      state.next.IsInputEnabled());
        if (result != 0) {
          LOGE() << "Call to OnEngineWillStart returned error: " << result;
          return rollback(result);
        }
      }

      if (fault_injector_) {
        int32_t injected = fault_injector_(FaultPoint::kStartEngine);
        if (injected != 0) {
          LOGE() << "Injected engine start failure: " << injected;
          return rollback(injected);
        }
      }

      LOGI() << "Starting AVAudioEngine...";
      BOOL start_result = false;
      int start_retry_count = 0;

      // Workaround for error -66637, when recovering from interruptions with categoryMode:
      // .mixWithOthers.
      const int max_attempts = allow_start_retry ? kStartEngineMaxRetries : 1;
      while (!start_result && start_retry_count < max_attempts) {
        if (start_retry_count > 0) {
          LOGW() << "Retrying engine start (attempt " << (start_retry_count + 1) << "/"
                 << max_attempts << ")";
          usleep(kStartEngineRetryDelayMs * 1000);
        }

        NSString* error_string = nil;

        @try {
#if TARGET_OS_OSX
          // Workaround for engine not starting in some cases when other apps are using voice
          // processing already.
          // TODO: Find a better workaround, or a cleaner way to wait the vp config is complete.
          [engine_device_ prepare];

          LOGI() << "Sleeping for 0.1 seconds...";
          usleep(100000);  // 0.1 seconds
#endif

          NSError* error = nil;
          start_result = [engine_device_ startAndReturnError:&error];
          if (!start_result && error != nil) {
            error_string = error.localizedDescription;
          }
        } @catch (NSException* exception) {
          start_result = false;
          error_string = exception.reason ?: @"Unknown exception";
        }

        if (!start_result) {
          if (error_string != nil) {
            LOGE() << "Failed to start engine: " << error_string.UTF8String;
          }
          start_retry_count++;
        }
      }

      if (start_result) {
        rollback_actions.push_back([this]() {
          RTC_DCHECK_RUN_ON(thread_);
          LOGI() << "Rolling back engine start (Device)...";
          if (engine_device_ != nil && engine_device_.running) {
            [engine_device_ stop];
          }
        });

        RTC_DCHECK(configuration_observer_ == nullptr);
        // Add observer for configuration changes
        NSNotificationCenter* center = [NSNotificationCenter defaultCenter];
        configuration_observer_ = (__bridge_retained void*)[center
            addObserverForName:AVAudioEngineConfigurationChangeNotification
                        object:engine_device_
                         queue:nil
                    usingBlock:^(NSNotification* notification) {
                      AVAudioEngine* notified_engine =
                          [notification.object isKindOfClass:[AVAudioEngine class]]
                              ? static_cast<AVAudioEngine*>(notification.object)
                              : nil;
                      OnEngineConfigurationChange(notified_engine);
                    }];

        rollback_actions.push_back([this]() {
          RTC_DCHECK_RUN_ON(thread_);
          LOGI() << "Rolling back configuration observer (Device)...";
          if (configuration_observer_ != nullptr) {
            NSNotificationCenter* center = [NSNotificationCenter defaultCenter];
            [center removeObserver:(__bridge_transfer id)configuration_observer_
                              name:AVAudioEngineConfigurationChangeNotification
                            object:engine_device_];
            configuration_observer_ = nil;
          }
        });

      } else {
        LOGE() << "Failed to start engine after " << max_attempts << " attempts";
        DebugAudioEngine();
        return rollback(kAudioEnginePlayoutStartError);
      }
    }
  }

  // --------------------------------------------------------------------------------------------
  // Step: Release AVAudioEngine
  //
  if (plan.final_release) {
    RTC_DCHECK(engine_device_ != nullptr);

    if (engine_device_ != nil) {
      StopDeviceEngineAudioUnits();

      if (observer_ != nullptr) {
        int32_t result = observer_->OnEngineWillRelease(engine_device_);
        if (result != 0) {
          // Teardown hooks cannot fail the operation, see AudioDeviceObserver.
          LOGE() << "Call to OnEngineWillRelease returned error: " << result;
        }
      }
    }

    LOGI() << "Releasing AVAudioEngine...";
    engine_device_ = nil;
    connected_route_snapshot_.reset();
  }

  // --- Diagnostic: final state after apply ---
  if (engine_device_ != nil) {
    LOGI() << " [Post] engine: running=" << engine_device_.running;
    if (input_mixer_node_ != nil) {
      LOGI() << " [Post] mixerNode: volume=" << input_mixer_node_.outputVolume;
    }
    if (audio_device_buffer_ != nullptr) {
      LOGI() << " [Post] buffer: playing=" << audio_device_buffer_->IsPlaying()
             << " recording=" << audio_device_buffer_->IsRecording();
    }
  } else {
    LOGI() << " [Post] engine: nil";
  }

  return 0;
}

// ----------------------------------------------------------------------------------------------------
// Private - EngineState

void AudioEngineDevice::StartRenderLoop() {
  RTC_DCHECK_RUN_ON(render_thread_.get());

  const double sample_rate = manual_render_rtc_format_.sampleRate;
  const size_t frames_per_buffer = static_cast<size_t>(sample_rate / 100);  // 10ms chunks
  const size_t buffer_size = frames_per_buffer * kAudioSampleSize;
  const int chunk_ms =
      static_cast<int>(std::round(1000.0 * static_cast<double>(frames_per_buffer) / sample_rate));
  int64_t next_wakeup_ms = webrtc::TimeMillis();

  while (!render_thread_->IsQuitting()) {
    // Read (Output)
    RTC_DCHECK(read_buffer_ != nullptr);
    AudioBufferList* read_abl = const_cast<AudioBufferList*>(read_buffer_.audioBufferList);
    read_abl->mBuffers[0].mDataByteSize = buffer_size;

    RTC_DCHECK(read_abl->mNumberBuffers == 1);
    int16_t* const read_rtc_buffer =
        static_cast<int16_t*>(static_cast<void*>(read_abl->mBuffers[0].mData));

    // Call GetPlayoutData to pull frames into rtc audio stack even though we won't use it here.
    fine_audio_buffer_->GetPlayoutData(
        webrtc::ArrayView<int16_t>(read_rtc_buffer, frames_per_buffer), kFixedPlayoutDelayEstimate);

    // Render (Input)
    RTC_DCHECK(render_buffer_ != nullptr);
    AudioBufferList* render_abl = const_cast<AudioBufferList*>(render_buffer_.audioBufferList);
    render_abl->mBuffers[0].mDataByteSize = buffer_size;

    OSStatus err = noErr;
    AVAudioEngineManualRenderingStatus result = render_block_(frames_per_buffer, render_abl, &err);

    if (result == AVAudioEngineManualRenderingStatusSuccess) {
      RTC_DCHECK(render_abl->mNumberBuffers == 1);
      const int16_t* rtc_buffer =
          static_cast<const int16_t*>(static_cast<const void*>(render_abl->mBuffers[0].mData));

      const uint64_t capture_time = mach_absolute_time();
      const int64_t capture_time_ns = capture_time * machTickUnitsToNanoseconds_;

      fine_audio_buffer_->DeliverRecordedData(
          webrtc::ArrayView<const int16_t>(rtc_buffer, frames_per_buffer),
          kFixedRecordDelayEstimate, capture_time_ns);
    } else {
      LOGW() << "Render error: " << err << " frames: " << frames_per_buffer;
    }

    if (!render_thread_->IsQuitting()) {
      next_wakeup_ms += chunk_ms;
      const int64_t now_ms = webrtc::TimeMillis();
      const int64_t sleep_ms = next_wakeup_ms - now_ms;
      if (sleep_ms > 0) {
        render_thread_->SleepMs(static_cast<int>(sleep_ms));
      }
    }
  }
}

// ----------------------------------------------------------------------------------------------------
// Private - Device access

#if TARGET_OS_OSX

void AudioEngineDevice::UpdateAllDeviceIDs() {
  using namespace webrtc::mac_audio_utils;

  input_device_ids_.clear();
  output_device_ids_.clear();
  input_device_labels_.clear();
  output_device_labels_.clear();

  std::vector<AudioObjectID> all_device_ids = GetAllAudioDeviceIDs();

  for (AudioObjectID device_id : all_device_ids) {
    if (IsInputDevice(device_id)) {
      input_device_ids_.push_back(device_id);
      auto label = GetDeviceLabel(device_id, true);
      if (label) {
        input_device_labels_.push_back(*label);
      } else {
        input_device_labels_.push_back("Unknown Input Device");
      }
    }

    if (IsOutputDevice(device_id)) {
      output_device_ids_.push_back(device_id);
      auto label = GetDeviceLabel(device_id, false);
      if (label) {
        output_device_labels_.push_back(*label);
      } else {
        output_device_labels_.push_back("Unknown Output Device");
      }
    }
  }
}

#endif

// ----------------------------------------------------------------------------------------------------
// Private - Microphone permission

bool AudioEngineDevice::IsMicrophonePermissionAuthorized() {
  AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
  return status == AVAuthorizationStatusAuthorized;
}

// ----------------------------------------------------------------------------------------------------
// Private - Audio session

#if !TARGET_OS_OSX
bool AudioEngineDevice::IsAudioSessionCategoryValid(NSString* category, bool is_input_enabled,
                                                    bool is_output_enabled) {
  // Categories that support both recording and playback
  if (is_input_enabled && is_output_enabled) {
    return [category isEqualToString:AVAudioSessionCategoryPlayAndRecord] ||
           [category isEqualToString:AVAudioSessionCategoryMultiRoute];
  }

  // Categories that support recording only
  if (is_input_enabled && !is_output_enabled) {
    return [category isEqualToString:AVAudioSessionCategoryRecord] ||
           [category isEqualToString:AVAudioSessionCategoryPlayAndRecord] ||
           [category isEqualToString:AVAudioSessionCategoryMultiRoute];
  }

  // Categories that support playback only
  if (!is_input_enabled && is_output_enabled) {
    return [category isEqualToString:AVAudioSessionCategoryAmbient] ||
           [category isEqualToString:AVAudioSessionCategorySoloAmbient] ||
           [category isEqualToString:AVAudioSessionCategoryPlayback] ||
           [category isEqualToString:AVAudioSessionCategoryPlayAndRecord] ||
           [category isEqualToString:AVAudioSessionCategoryMultiRoute];
  }

  // Neither input nor output enabled - any category is valid
  return true;
}
#endif

// ----------------------------------------------------------------------------------------------------
// Private - Debug

void AudioEngineDevice::DebugAudioEngine() {
  RTC_DCHECK_RUN_ON(thread_);

  auto padded_string = [](int pad) { return std::string(pad * 2, ' '); };

  auto audio_format = [](AVAudioFormat* format) {
    std::ostringstream result;

    // Get the underlying AudioStreamBasicDescription
    const AudioStreamBasicDescription& asbd = *format.streamDescription;

    result << "(";
    // Basic properties
    result << "sampleRate: " << format.sampleRate;
    result << ", channels: " << format.channelCount;
    result << ", bitsPerChannel: " << asbd.mBitsPerChannel;

    // Format ID (should be LinearPCM)
    result << ", formatID: ";
    char formatID[5] = {0};
    *(UInt32*)formatID = CFSwapInt32HostToBig(asbd.mFormatID);
    result << formatID;
    result << (asbd.mFormatID == kAudioFormatLinearPCM ? " (LinearPCM)" : " (Not LinearPCM)");

    // Format Flags
    result << std::hex << std::showbase;
    result << ", formatFlags: " << asbd.mFormatFlags;

    // Check specific flags
    bool isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat);
    bool isPacked = (asbd.mFormatFlags & kAudioFormatFlagIsPacked);
    bool isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved);
    bool isNativeEndian = (asbd.mFormatFlags & kAudioFormatFlagsNativeEndian);

    bool isAudioUnitCanonical = isNativeEndian && isFloat && isPacked && isNonInterleaved;

    result << std::dec;  // Switch back to decimal
    result << " [";
    result << "float:" << (isFloat ? "true" : "false") << ", ";
    result << "packed:" << (isPacked ? "true" : "false") << ", ";
    result << "non-interleaved:" << (isNonInterleaved ? "true" : "false") << ", ";
    result << "native-endian:" << (isNativeEndian ? "true" : "false") << ", ";
    result << "audio-unit-canonical:" << (isAudioUnitCanonical ? "true" : "false");
    result << "]";

    result << ")";
    return result.str();
  };

  std::function<void(AVAudioNode*, int)> print_node;
  print_node = [this, &padded_string, &audio_format](AVAudioNode* node, int base_depth = 0) {
    RTC_DCHECK_RUN_ON(thread_);
    LOGI() << padded_string(base_depth) << NSStringFromClass([node class]).UTF8String << "."
           << node.hash;

    // Inputs
    for (NSUInteger i = 0; i < node.numberOfInputs; i++) {
      AVAudioFormat* format = [node inputFormatForBus:i];
      LOGI() << padded_string(base_depth) << " <- #" << i << audio_format(format);

      AVAudioConnectionPoint* connection = [this->engine_device_ inputConnectionPointForNode:node
                                                                                    inputBus:i];
      if (connection != nil) {
        LOGI() << padded_string(base_depth + 1) << " <-> "
               << NSStringFromClass([connection.node class]).UTF8String << "."
               << connection.node.hash << " #" << connection.bus;
      }
    }

    // Outputs
    for (NSUInteger i = 0; i < node.numberOfOutputs; i++) {
      AVAudioFormat* format = [node outputFormatForBus:i];
      LOGI() << padded_string(base_depth) << " -> #" << i << audio_format(format);

      for (NSUInteger o = 0; o < node.numberOfOutputs; o++) {
        NSArray* points = [this->engine_device_ outputConnectionPointsForNode:node outputBus:o];
        for (AVAudioConnectionPoint* connection in points) {
          LOGI() << padded_string(base_depth + 1) << " <-> "
                 << NSStringFromClass([connection.node class]).UTF8String << "."
                 << connection.node.hash << " #" << connection.bus;
        }
      }
    }
  };
  if(@available(macOS 10.15, iOS 13.0, tvOS 13.0, *)) {
    NSArray<AVAudioNode*>* attachedNodes = [engine_device_.attachedNodes allObjects];
    LOGI() << "==================================================";
    LOGI() << "DebugAudioEngine attached nodes: " << attachedNodes.count;

    for (NSUInteger i = 0; i < attachedNodes.count; i++) {
      AVAudioNode* node = attachedNodes[i];
      print_node(node, 0);
    }

    LOGI() << "==================================================";
  }
}

}  // namespace webrtc
