/*
 *  Copyright 2026 The WebRTC Project Authors. All rights reserved.
 *
 *  Use of this source code is governed by a BSD-style license
 *  that can be found in the LICENSE file in the root of the source
 *  tree. An additional intellectual property rights grant can be found
 *  in the file PATENTS.  All contributing project authors may
 *  be found in the AUTHORS file in the root of the source tree.
 */

package org.webrtc.audio;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyInt;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

import android.content.Context;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.os.Build;
import androidx.annotation.Nullable;
import androidx.test.runner.AndroidJUnit4;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BooleanSupplier;
import org.junit.After;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;

/**
 * Tests for the WebRtcAudioRecord nativeDataIsRecorded delivery gate, uninterruptible bounded
 * in-flight drain, session ID filtering, and failed init/start flag resets.
 */
@RunWith(AndroidJUnit4.class)
@Config(manifest = Config.NONE, sdk = Build.VERSION_CODES.O)
public class WebRtcAudioRecordNativeReportGateTest {
  private static final int CAPTURE_BUFFER_BYTES = 160;
  private static final long AWAIT_TIMEOUT_MS = 5000;
  private static final long CALLBACK_WATCHDOG_MS = 10000;
  private static final int SAMPLE_RATE = 8000;
  private static final int CHANNELS = 1;

  private ScheduledExecutorService scheduler;
  private @Nullable WebRtcAudioRecord activeRecorder;
  private @Nullable Thread activeReaderThread;
  private final List<CountDownLatch> latchesToRelease = new CopyOnWriteArrayList<>();
  private final List<Thread> helperThreads = new CopyOnWriteArrayList<>();
  private final List<Throwable> readerErrors = new CopyOnWriteArrayList<>();

  @Before
  public void setUp() {
    scheduler = Executors.newSingleThreadScheduledExecutor();
    activeRecorder = null;
    activeReaderThread = null;
    latchesToRelease.clear();
    helperThreads.clear();
    readerErrors.clear();
  }

  @After
  public void tearDown() throws Throwable {
    Throwable failure = null;

    // 1. Release every tracked latch first so blocked callbacks and helpers can unwind.
    for (CountDownLatch latch : latchesToRelease) {
      while (latch.getCount() > 0) {
        latch.countDown();
      }
    }

    // 2. Join helper threads before stopping the recorder so helpers cannot race teardown.
    for (Thread helper : helperThreads) {
      try {
        helper.join(AWAIT_TIMEOUT_MS);
        assertFalse("helper thread leaked in tearDown", helper.isAlive());
      } catch (Throwable t) {
        failure = recordFailure(failure, t);
      }
    }

    // 3. Stop both native and client ownership and join the exact reader thread.
    if (activeRecorder != null) {
      WebRtcAudioRecord recorder = activeRecorder;
      activeRecorder = null;
      Thread reader = activeReaderThread;
      try {
        Thread currentReader = getReaderThread(recorder);
        if (currentReader != null) {
          reader = currentReader;
        }
      } catch (Throwable t) {
        failure = recordFailure(failure, t);
      }
      try {
        invokeStopRecording(recorder);
      } catch (Throwable t) {
        failure = recordFailure(failure, t);
      }
      try {
        recorder.stopRecordingIfNeeded();
      } catch (Throwable t) {
        failure = recordFailure(failure, t);
      }
      try {
        if (reader != null) {
          reader.join(AWAIT_TIMEOUT_MS);
          assertFalse("reader thread leaked in tearDown", reader.isAlive());
        }
      } catch (Throwable t) {
        failure = recordFailure(failure, t);
      } finally {
        recorder.setNativeDataCallbackForTesting(null);
        recorder.setAudioThreadUncaughtExceptionHandlerForTesting(null);
        activeReaderThread = null;
      }
    }

    // 4. Shut down the per-test scheduler.
    try {
      scheduler.shutdownNow();
      assertTrue("scheduler did not terminate in tearDown",
          scheduler.awaitTermination(AWAIT_TIMEOUT_MS, TimeUnit.MILLISECONDS));
    } catch (Throwable t) {
      failure = recordFailure(failure, t);
    }

    // 5. Propagate any uncaught reader-thread failure to JUnit.
    if (!readerErrors.isEmpty()) {
      AssertionError readerFailure =
          new AssertionError("Uncaught exception on AudioRecordJavaThread", readerErrors.get(0));
      for (int i = 1; i < readerErrors.size(); i++) {
        readerFailure.addSuppressed(readerErrors.get(i));
      }
      failure = recordFailure(failure, readerFailure);
    }

    if (failure != null) {
      throw failure;
    }
  }

  @Test
  public void prewarmDuringInitRecording_doesNotDeliverNativeData() throws Exception {
    AtomicInteger readsCompleted = new AtomicInteger(0);
    AtomicInteger nativeDeliveries = new AtomicInteger(0);
    WebRtcAudioRecord recorder = createReadyRecorder(null, createFakeRecord(readsCompleted),
        (nativePtr, bytes, timestampNs) -> nativeDeliveries.incrementAndGet());
    setAtomicBoolean(recorder, "nativeCalledInitRecording", true);

    assertTrue(recorder.prewarmRecordingIfNeeded());
    Thread reader = trackReaderThread(recorder);
    awaitTrue("reader never completed a full read", () -> readsCompleted.get() >= 3);

    setAtomicBoolean(recorder, "nativeCalledInitRecording", false);
    assertTrue(recorder.stopRecordingIfNeeded());
    awaitThreadExit(reader);

    assertEquals(0, nativeDeliveries.get());
  }

  @Test
  public void startRecording_deliversNativeData() throws Exception {
    AtomicInteger readsCompleted = new AtomicInteger(0);
    AtomicInteger nativeDeliveries = new AtomicInteger(0);
    AtomicInteger lastBytes = new AtomicInteger(0);
    WebRtcAudioRecord recorder = createReadyRecorder(
        null, createFakeRecord(readsCompleted), (nativePtr, bytes, timestampNs) -> {
          lastBytes.set(bytes);
          nativeDeliveries.incrementAndGet();
        });

    assertTrue(invokeStartRecording(recorder));
    Thread reader = trackReaderThread(recorder);
    awaitTrue("native delivery never ran after startRecording", () -> nativeDeliveries.get() >= 3);

    assertTrue(invokeStopRecording(recorder));
    awaitThreadExit(reader);

    assertEquals(CAPTURE_BUFFER_BYTES, lastBytes.get());
  }

  @Test
  public void stopRecordingWhileClientRecordingActive_blocksLateNativeDelivery() throws Exception {
    AtomicInteger readsCompleted = new AtomicInteger(0);
    AtomicInteger nativeDeliveries = new AtomicInteger(0);

    CountDownLatch enteredCallback = trackLatch(new CountDownLatch(1));
    CountDownLatch stopReturned = trackLatch(new CountDownLatch(1));
    AtomicBoolean pauseOnce = new AtomicBoolean(false);

    JavaAudioDeviceModule.AudioBufferCallback bufferCallback =
        (buffer, audioFormat, channelCount, sampleRate, bytesRead, captureTimeNs) -> {
      if (pauseOnce.compareAndSet(false, true)) {
        enteredCallback.countDown();
        awaitLatch("stopRecording did not return before callback watchdog", stopReturned,
            CALLBACK_WATCHDOG_MS);
      }
      return captureTimeNs;
    };

    WebRtcAudioRecord recorder =
        createReadyRecorder(bufferCallback, createFakeRecord(readsCompleted),
            (nativePtr, bytes, timestampNs) -> nativeDeliveries.incrementAndGet());

    assertTrue(invokeStartRecording(recorder));
    assertTrue(recorder.startRecordingIfNeeded());
    Thread reader = trackReaderThread(recorder);

    awaitLatch("reader never reached audioBufferCallback", enteredCallback, AWAIT_TIMEOUT_MS);

    AsyncCall<Boolean> stop = startAsync(() -> {
      try {
        return invokeStopRecording(recorder);
      } finally {
        stopReturned.countDown();
      }
    });
    assertTrue("stopRecording should succeed with no callback in flight",
        stop.awaitResult(AWAIT_TIMEOUT_MS, "stopper thread hung"));

    int countAfterStop = readsCompleted.get();
    awaitTrue("reader stopped running while client recording was active",
        () -> readsCompleted.get() >= countAfterStop + 2);

    assertTrue(recorder.stopRecordingIfNeeded());
    awaitThreadExit(reader);

    assertEquals(0, nativeDeliveries.get());
  }

  @Test
  public void stopRecording_waitsForInFlightNativeDeliveryToFinish() throws Exception {
    AtomicInteger readsCompleted = new AtomicInteger(0);
    AtomicInteger nativeDeliveries = new AtomicInteger(0);

    CountDownLatch enteredDelivery = trackLatch(new CountDownLatch(1));
    CountDownLatch allowDeliveryExit = trackLatch(new CountDownLatch(1));

    WebRtcAudioRecord recorder = createReadyRecorder(
        null, createFakeRecord(readsCompleted), (nativePtr, bytes, timestampNs) -> {
          if (nativeDeliveries.incrementAndGet() == 1) {
            enteredDelivery.countDown();
            awaitLatch("in-flight delivery was not released before watchdog", allowDeliveryExit,
                CALLBACK_WATCHDOG_MS);
          }
        });

    assertTrue(invokeStartRecording(recorder));
    assertTrue(recorder.startRecordingIfNeeded());
    Thread reader = trackReaderThread(recorder);

    awaitLatch("reader never entered native delivery", enteredDelivery, AWAIT_TIMEOUT_MS);

    AsyncCall<Boolean> stop = startAsync(() -> invokeStopRecording(recorder));
    awaitTrue("stopper never entered drain wait",
        () -> stop.thread().getState() == Thread.State.TIMED_WAITING);
    assertFalse(
        "stopRecording returned while native delivery was still in flight", stop.awaitDone(50));

    long releaseNs = System.nanoTime();
    allowDeliveryExit.countDown();
    boolean stopResult =
        stop.awaitResult(AWAIT_TIMEOUT_MS, "stopper thread hung after delivery exited");
    long wakeupMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - releaseNs);

    assertTrue("stopRecording should succeed once in-flight delivery exits", stopResult);
    assertTrue("stopRecording was not promptly notified on delivery exit: " + wakeupMs + "ms",
        wakeupMs < 500);

    int countAfterStop = readsCompleted.get();
    awaitTrue("reader stopped running while client recording was active",
        () -> readsCompleted.get() >= countAfterStop + 2);

    assertTrue(recorder.stopRecordingIfNeeded());
    awaitThreadExit(reader);

    assertEquals(1, nativeDeliveries.get());
  }

  @Test
  public void stopRecording_timesOutWhenNativeDeliveryStalls_andBlocksOverlappingStart()
      throws Exception {
    AtomicInteger readsCompleted = new AtomicInteger(0);
    AtomicInteger nativeDeliveries = new AtomicInteger(0);

    CountDownLatch enteredDelivery = trackLatch(new CountDownLatch(1));
    CountDownLatch allowDeliveryExit = trackLatch(new CountDownLatch(1));
    AtomicBoolean pauseFirstDelivery = new AtomicBoolean(false);

    WebRtcAudioRecord recorder = createReadyRecorder(
        null, createFakeRecord(readsCompleted), (nativePtr, bytes, timestampNs) -> {
          nativeDeliveries.incrementAndGet();
          if (pauseFirstDelivery.compareAndSet(false, true)) {
            enteredDelivery.countDown();
            awaitLatch("stalled delivery was not released before watchdog", allowDeliveryExit,
                CALLBACK_WATCHDOG_MS);
          }
        });
    recorder.setNativeReportDrainTimeoutMsForTesting(150);

    assertTrue(invokeStartRecording(recorder));
    assertTrue(recorder.startRecordingIfNeeded());
    Thread reader = trackReaderThread(recorder);

    awaitLatch("reader never entered native delivery", enteredDelivery, AWAIT_TIMEOUT_MS);

    long startNs = System.nanoTime();
    AsyncCall<Boolean> stop = startAsync(() -> invokeStopRecording(recorder));
    boolean stopResult =
        stop.awaitResult(2000, "stopRecording deadlocked on stalled native delivery");
    long elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startNs);

    assertFalse("stopRecording must return false on drain timeout", stopResult);
    assertTrue("stopRecording returned outside configured 150ms drain window: " + elapsedMs + "ms",
        elapsedMs >= 100 && elapsedMs < 1000);

    // Overlapping native init and start must both fail while the timed-out callback is in flight.
    assertEquals("initRecording must fail while previous native delivery is still in flight", -1,
        invokeInitRecording(recorder, SAMPLE_RATE, CHANNELS));
    assertFalse("nativeCalledInitRecording stayed true after timed-out initRecording",
        getAtomicBoolean(recorder, "nativeCalledInitRecording"));
    assertFalse("startRecording must fail while previous native delivery is still in flight",
        invokeStartRecording(recorder));

    int readsBeforeRelease = readsCompleted.get();
    allowDeliveryExit.countDown();
    awaitTrue("reader did not resume after stalled callback exited",
        () -> readsCompleted.get() >= readsBeforeRelease + 1);

    // Restart must recover directly once the stalled callback exits, without another stop call.
    assertTrue("startRecording should succeed directly after stalled callback unwinds",
        invokeStartRecording(recorder));
    awaitTrue("restarted session did not deliver native frames", () -> nativeDeliveries.get() >= 2);

    assertTrue(invokeStopRecording(recorder));
    assertTrue(recorder.stopRecordingIfNeeded());
    awaitThreadExit(reader);
  }

  @Test
  public void stopRecording_interruptedThreadStillDrainsAndPreservesInterrupt() throws Exception {
    AtomicInteger readsCompleted = new AtomicInteger(0);

    CountDownLatch enteredDelivery = trackLatch(new CountDownLatch(1));
    CountDownLatch allowDeliveryExit = trackLatch(new CountDownLatch(1));
    AtomicBoolean pauseOnce = new AtomicBoolean(false);
    AtomicBoolean sawInterrupted = new AtomicBoolean(false);

    WebRtcAudioRecord recorder = createReadyRecorder(
        null, createFakeRecord(readsCompleted), (nativePtr, bytes, timestampNs) -> {
          if (pauseOnce.compareAndSet(false, true)) {
            enteredDelivery.countDown();
            awaitLatch("in-flight delivery was not released before watchdog", allowDeliveryExit,
                CALLBACK_WATCHDOG_MS);
          }
        });

    assertTrue(invokeStartRecording(recorder));
    assertTrue(recorder.startRecordingIfNeeded());
    Thread reader = trackReaderThread(recorder);

    awaitLatch("reader never entered native delivery", enteredDelivery, AWAIT_TIMEOUT_MS);

    AsyncCall<Boolean> stop = startAsync(() -> {
      Thread.currentThread().interrupt();
      boolean result = invokeStopRecording(recorder);
      sawInterrupted.set(Thread.currentThread().isInterrupted());
      return result;
    });

    awaitTrue("already-interrupted stopper bypassed drain wait",
        () -> stop.thread().getState() == Thread.State.TIMED_WAITING);

    allowDeliveryExit.countDown();
    assertTrue("interrupted stopRecording should still drain and succeed",
        stop.awaitResult(AWAIT_TIMEOUT_MS, "interrupted stopper hung"));
    assertTrue("stopRecording must preserve thread interrupt status", sawInterrupted.get());

    assertTrue(recorder.stopRecordingIfNeeded());
    awaitThreadExit(reader);
  }

  @Test
  public void stopRecording_reentrantFromNativeDelivery_doesNotDeadlock() throws Exception {
    AtomicInteger readsCompleted = new AtomicInteger(0);

    CountDownLatch reentrantDone = trackLatch(new CountDownLatch(1));
    AtomicBoolean triggerOnce = new AtomicBoolean(false);
    AtomicBoolean reentrantStopResult = new AtomicBoolean(true);
    AtomicLong reentrantElapsedMs = new AtomicLong(-1);
    AtomicReference<WebRtcAudioRecord> recorderRef = new AtomicReference<>();

    WebRtcAudioRecord recorder = createReadyRecorder(
        null, createFakeRecord(readsCompleted), (nativePtr, bytes, timestampNs) -> {
          if (triggerOnce.compareAndSet(false, true)) {
            long startNs = System.nanoTime();
            AsyncCall<Boolean> worker = startAsync(() -> invokeStopRecording(recorderRef.get()));
            try {
              reentrantStopResult.set(
                  worker.awaitResult(2000, "reentrant stopRecording deadlocked"));
              reentrantElapsedMs.set(TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startNs));
            } catch (InterruptedException e) {
              Thread.currentThread().interrupt();
              throw new AssertionError(e);
            } finally {
              reentrantDone.countDown();
            }
          }
        });
    recorderRef.set(recorder);
    recorder.setNativeReportDrainTimeoutMsForTesting(150);

    assertTrue(invokeStartRecording(recorder));
    assertTrue(recorder.startRecordingIfNeeded());
    Thread reader = trackReaderThread(recorder);

    awaitLatch("reentrant callback never finished", reentrantDone, AWAIT_TIMEOUT_MS);
    assertFalse("reentrant stopRecording should report drain timeout", reentrantStopResult.get());
    assertTrue("reentrant stopRecording exceeded bounded timeout: " + reentrantElapsedMs.get(),
        reentrantElapsedMs.get() >= 100 && reentrantElapsedMs.get() < 1000);

    assertTrue(invokeStopRecording(recorder));
    assertTrue(recorder.stopRecordingIfNeeded());
    awaitThreadExit(reader);
  }

  @Test
  public void stopAndRapidRestart_dropsFrameReadBeforeStop() throws Exception {
    final long sessionAWarmupTimestamp = 1000L;
    final long sessionAPausedTimestamp = 1001L;
    final long sessionBTimestamp = 2002L;

    AtomicInteger readsCompleted = new AtomicInteger(0);
    CountDownLatch enteredPausedBuffer = trackLatch(new CountDownLatch(1));
    CountDownLatch allowPausedBufferExit = trackLatch(new CountDownLatch(1));
    AtomicBoolean armSessionAPause = new AtomicBoolean(false);
    AtomicBoolean pausedSessionAOnce = new AtomicBoolean(false);
    AtomicBoolean sessionBStarted = new AtomicBoolean(false);
    List<Long> deliveredTimestamps = new CopyOnWriteArrayList<>();

    JavaAudioDeviceModule.AudioBufferCallback bufferCallback =
        (buffer, audioFormat, channelCount, sampleRate, bytesRead, captureTimeNs) -> {
      if (armSessionAPause.get() && pausedSessionAOnce.compareAndSet(false, true)) {
        enteredPausedBuffer.countDown();
        awaitLatch("session A buffer was not released before watchdog", allowPausedBufferExit,
            CALLBACK_WATCHDOG_MS);
        return sessionAPausedTimestamp;
      }
      return sessionBStarted.get() ? sessionBTimestamp : sessionAWarmupTimestamp;
    };

    WebRtcAudioRecord recorder =
        createReadyRecorder(bufferCallback, createFakeRecord(readsCompleted),
            (nativePtr, bytes, timestampNs) -> deliveredTimestamps.add(timestampNs));

    assertTrue(invokeStartRecording(recorder));
    assertTrue(recorder.startRecordingIfNeeded());
    Thread reader = trackReaderThread(recorder);

    // Wait for one session A delivery first so the paused frame is guaranteed to hold
    // session A's active session ID rather than NO_SESSION.
    awaitTrue("session A never delivered a warmup frame",
        () -> deliveredTimestamps.contains(sessionAWarmupTimestamp));
    armSessionAPause.set(true);

    awaitLatch(
        "reader never paused in session A buffer callback", enteredPausedBuffer, AWAIT_TIMEOUT_MS);

    assertTrue(invokeStopRecording(recorder));
    sessionBStarted.set(true);
    assertTrue(invokeStartRecording(recorder));

    allowPausedBufferExit.countDown();
    awaitTrue("session B never delivered frames after restart",
        () -> deliveredTimestamps.contains(sessionBTimestamp));

    assertTrue(invokeStopRecording(recorder));
    assertTrue(recorder.stopRecordingIfNeeded());
    awaitThreadExit(reader);

    assertFalse("stale session A frame entered session B: " + deliveredTimestamps,
        deliveredTimestamps.contains(sessionAPausedTimestamp));
  }

  @Test
  public void stopAndRapidRestart_dropsFrameReadDuringInactiveInterval() throws Exception {
    final long sessionATimestamp = 1001L;
    final long inactiveTimestamp = 2002L;
    final long sessionBTimestamp = 3003L;

    AtomicInteger readsCompleted = new AtomicInteger(0);
    CountDownLatch enteredInactiveBuffer = trackLatch(new CountDownLatch(1));
    CountDownLatch allowInactiveBufferExit = trackLatch(new CountDownLatch(1));
    AtomicBoolean armInactivePause = new AtomicBoolean(false);
    AtomicBoolean pausedInactiveOnce = new AtomicBoolean(false);
    AtomicBoolean sessionBStarted = new AtomicBoolean(false);
    List<Long> deliveredTimestamps = new CopyOnWriteArrayList<>();

    JavaAudioDeviceModule.AudioBufferCallback bufferCallback =
        (buffer, audioFormat, channelCount, sampleRate, bytesRead, captureTimeNs) -> {
      if (armInactivePause.get() && pausedInactiveOnce.compareAndSet(false, true)) {
        enteredInactiveBuffer.countDown();
        awaitLatch("inactive buffer was not released before watchdog", allowInactiveBufferExit,
            CALLBACK_WATCHDOG_MS);
        return inactiveTimestamp;
      }
      return sessionBStarted.get() ? sessionBTimestamp : sessionATimestamp;
    };

    WebRtcAudioRecord recorder =
        createReadyRecorder(bufferCallback, createFakeRecord(readsCompleted),
            (nativePtr, bytes, timestampNs) -> deliveredTimestamps.add(timestampNs));

    assertTrue(invokeStartRecording(recorder));
    assertTrue(recorder.startRecordingIfNeeded());
    Thread reader = trackReaderThread(recorder);

    awaitTrue(
        "session A never delivered a frame", () -> deliveredTimestamps.contains(sessionATimestamp));

    assertTrue(invokeStopRecording(recorder));
    // Wait for strictly post-stop loop iterations before arming the inactive-interval pause.
    int readsAtStop = readsCompleted.get();
    awaitTrue("reader did not advance during inactive interval",
        () -> readsCompleted.get() >= readsAtStop + 2);
    armInactivePause.set(true);

    awaitLatch(
        "reader never paused during inactive interval", enteredInactiveBuffer, AWAIT_TIMEOUT_MS);

    sessionBStarted.set(true);
    assertTrue(invokeStartRecording(recorder));

    allowInactiveBufferExit.countDown();
    awaitTrue("session B never delivered frames after restart",
        () -> deliveredTimestamps.contains(sessionBTimestamp));

    assertTrue(invokeStopRecording(recorder));
    assertTrue(recorder.stopRecordingIfNeeded());
    awaitThreadExit(reader);

    assertFalse("inactive-interval frame entered session B: " + deliveredTimestamps,
        deliveredTimestamps.contains(inactiveTimestamp));
  }

  /**
   * On the test JVM, ByteBuffer.allocateDirect() has no backing array, so initRecordingImpl()
   * returns -1 before touching JNI. initRecording() must clear nativeCalledInitRecording on
   * that failure path so a subsequent initRecording() call is not rejected as a duplicate.
   */
  @Test
  public void failedInitRecording_resetsNativeCalledInitRecording() throws Exception {
    List<String> initErrors = new CopyOnWriteArrayList<>();
    JavaAudioDeviceModule.AudioRecordErrorCallback errorCallback =
        new JavaAudioDeviceModule.AudioRecordErrorCallback() {
          @Override
          public void onWebRtcAudioRecordInitError(String errorMessage) {
            initErrors.add(errorMessage);
          }

          @Override
          public void onWebRtcAudioRecordStartError(
              JavaAudioDeviceModule.AudioRecordStartErrorCode errorCode, String errorMessage) {}

          @Override
          public void onWebRtcAudioRecordError(String errorMessage) {}
        };

    WebRtcAudioRecord recorder = createWebRtcAudioRecord(null, errorCallback);
    assertEquals(-1, invokeInitRecording(recorder, SAMPLE_RATE, CHANNELS));
    assertFalse("nativeCalledInitRecording stayed true after failed initRecording",
        getAtomicBoolean(recorder, "nativeCalledInitRecording"));

    assertEquals(-1, invokeInitRecording(recorder, SAMPLE_RATE, CHANNELS));
    assertEquals(2, initErrors.size());
    assertTrue("unexpected first init error: " + initErrors.get(0),
        initErrors.get(0).contains("backing array"));
    assertFalse("second initRecording was rejected as a duplicate call: " + initErrors,
        initErrors.get(1).contains("called twice"));
  }

  /**
   * When startRecordingImpl() returns false (for example, audioRecord is null after a failed
   * init), native startRecording() must clear nativeCalledStartRecording so a later retry does
   * not throw IllegalStateException.
   */
  @Test
  public void failedStartRecording_resetsNativeCalledStartRecording() throws Exception {
    WebRtcAudioRecord recorder = createWebRtcAudioRecord(null);
    assertFalse(invokeStartRecording(recorder));
    assertFalse("nativeCalledStartRecording stayed true after failed startRecording",
        getAtomicBoolean(recorder, "nativeCalledStartRecording"));
    assertFalse(invokeStartRecording(recorder));
  }

  private static final class AsyncCall<T> {
    private final Thread thread;
    private final CountDownLatch done;
    private final AtomicReference<T> value;
    private final AtomicReference<Throwable> failure;

    private AsyncCall(Thread thread, CountDownLatch done, AtomicReference<T> value,
        AtomicReference<Throwable> failure) {
      this.thread = thread;
      this.done = done;
      this.value = value;
      this.failure = failure;
    }

    Thread thread() {
      return thread;
    }

    boolean awaitDone(long timeoutMs) throws InterruptedException {
      return done.await(timeoutMs, TimeUnit.MILLISECONDS);
    }

    T awaitResult(long timeoutMs, String timeoutMessage) throws InterruptedException {
      thread.join(timeoutMs);
      assertFalse(timeoutMessage, thread.isAlive());
      Throwable error = failure.get();
      if (error != null) {
        throw new AssertionError("async call threw", error);
      }
      return value.get();
    }
  }

  private <T> AsyncCall<T> startAsync(Callable<T> task) {
    CountDownLatch done = new CountDownLatch(1);
    AtomicReference<T> value = new AtomicReference<>();
    AtomicReference<Throwable> failure = new AtomicReference<>();
    Thread thread = new Thread(() -> {
      try {
        value.set(task.call());
      } catch (Throwable t) {
        failure.set(t);
      } finally {
        done.countDown();
      }
    }, "WebRtcAudioRecordGateTestHelper");
    helperThreads.add(thread);
    thread.start();
    return new AsyncCall<>(thread, done, value, failure);
  }

  private static Throwable recordFailure(@Nullable Throwable current, Throwable next) {
    if (current == null) {
      return next;
    }
    current.addSuppressed(next);
    return current;
  }

  private CountDownLatch trackLatch(CountDownLatch latch) {
    latchesToRelease.add(latch);
    return latch;
  }

  private @Nullable Thread trackReaderThread(WebRtcAudioRecord recorder) throws Exception {
    Thread reader = getReaderThread(recorder);
    activeReaderThread = reader;
    return reader;
  }

  private static void awaitLatch(String message, CountDownLatch latch, long timeoutMs) {
    try {
      assertTrue(message, latch.await(timeoutMs, TimeUnit.MILLISECONDS));
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new AssertionError(e);
    }
  }

  private static void awaitThreadExit(@Nullable Thread thread) throws InterruptedException {
    if (thread != null) {
      thread.join(AWAIT_TIMEOUT_MS);
      assertFalse("reader thread did not exit in time", thread.isAlive());
    }
  }

  private static AudioRecord createFakeRecord(AtomicInteger readsCompleted) {
    AudioRecord record = mock(AudioRecord.class);
    AtomicBoolean recording = new AtomicBoolean(false);
    when(record.getState()).thenReturn(AudioRecord.STATE_INITIALIZED);
    when(record.getRecordingState())
        .thenAnswer(invocation
            -> recording.get() ? AudioRecord.RECORDSTATE_RECORDING
                               : AudioRecord.RECORDSTATE_STOPPED);
    doAnswer(invocation -> {
      recording.set(true);
      return null;
    })
        .when(record)
        .startRecording();
    doAnswer(invocation -> {
      recording.set(false);
      return null;
    })
        .when(record)
        .stop();
    when(record.read(any(ByteBuffer.class), anyInt())).thenAnswer(invocation -> {
      Thread.sleep(1);
      readsCompleted.incrementAndGet();
      return CAPTURE_BUFFER_BYTES;
    });
    return record;
  }

  private WebRtcAudioRecord createReadyRecorder(
      @Nullable JavaAudioDeviceModule.AudioBufferCallback bufferCallback, AudioRecord record,
      WebRtcAudioRecord.NativeDataCallback dataCallback) throws Exception {
    WebRtcAudioRecord recorder = createWebRtcAudioRecord(bufferCallback);
    activeRecorder = recorder;
    recorder.setNativeDataCallbackForTesting(dataCallback);
    injectRecordingState(recorder, record);
    return recorder;
  }

  private WebRtcAudioRecord createWebRtcAudioRecord(
      @Nullable JavaAudioDeviceModule.AudioBufferCallback bufferCallback) {
    return createWebRtcAudioRecord(bufferCallback, null);
  }

  private WebRtcAudioRecord createWebRtcAudioRecord(
      @Nullable JavaAudioDeviceModule.AudioBufferCallback bufferCallback,
      @Nullable JavaAudioDeviceModule.AudioRecordErrorCallback errorCallback) {
    Context context = RuntimeEnvironment.getApplication();
    AudioManager audioManager = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
    WebRtcAudioRecord recorder = new WebRtcAudioRecord(context, scheduler, audioManager,
        WebRtcAudioRecord.DEFAULT_AUDIO_SOURCE, WebRtcAudioRecord.DEFAULT_AUDIO_FORMAT,
        errorCallback, null /* stateCallback */, null /* audioSamplesReadyCallback */,
        bufferCallback, false /* isAcousticEchoCancelerSupported */,
        false /* isNoiseSuppressorSupported */, SAMPLE_RATE, CHANNELS);
    recorder.setAudioThreadUncaughtExceptionHandlerForTesting(
        (thread, throwable) -> readerErrors.add(throwable));
    return recorder;
  }

  private static void injectRecordingState(WebRtcAudioRecord recorder, AudioRecord record)
      throws Exception {
    ByteBuffer byteBuffer = ByteBuffer.allocate(CAPTURE_BUFFER_BYTES);
    setField(recorder, "audioRecord", record);
    setField(recorder, "byteBuffer", byteBuffer);
    setField(recorder, "emptyBytes", new byte[byteBuffer.capacity()]);
    setField(recorder, "sampleRate", SAMPLE_RATE);
    setField(recorder, "channelCount", CHANNELS);
  }

  private static @Nullable Thread getReaderThread(WebRtcAudioRecord instance) throws Exception {
    Field field = WebRtcAudioRecord.class.getDeclaredField("audioThread");
    field.setAccessible(true);
    return (Thread) field.get(instance);
  }

  private static void setField(WebRtcAudioRecord instance, String name, Object value)
      throws Exception {
    Field field = WebRtcAudioRecord.class.getDeclaredField(name);
    field.setAccessible(true);
    field.set(instance, value);
  }

  private static void setAtomicBoolean(WebRtcAudioRecord instance, String name, boolean value)
      throws Exception {
    Field field = WebRtcAudioRecord.class.getDeclaredField(name);
    field.setAccessible(true);
    ((AtomicBoolean) field.get(instance)).set(value);
  }

  private static boolean getAtomicBoolean(WebRtcAudioRecord instance, String name)
      throws Exception {
    Field field = WebRtcAudioRecord.class.getDeclaredField(name);
    field.setAccessible(true);
    return ((AtomicBoolean) field.get(instance)).get();
  }

  private static int invokeInitRecording(WebRtcAudioRecord instance, int sampleRate, int channels)
      throws Exception {
    Method method =
        WebRtcAudioRecord.class.getDeclaredMethod("initRecording", int.class, int.class);
    method.setAccessible(true);
    return (int) method.invoke(instance, sampleRate, channels);
  }

  private static boolean invokeStartRecording(WebRtcAudioRecord instance) throws Exception {
    Method method = WebRtcAudioRecord.class.getDeclaredMethod("startRecording");
    method.setAccessible(true);
    return (boolean) method.invoke(instance);
  }

  private static boolean invokeStopRecording(WebRtcAudioRecord instance) throws Exception {
    Method method = WebRtcAudioRecord.class.getDeclaredMethod("stopRecording");
    method.setAccessible(true);
    return (boolean) method.invoke(instance);
  }

  private static void awaitTrue(String message, BooleanSupplier condition)
      throws InterruptedException {
    long deadlineNs = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(AWAIT_TIMEOUT_MS);
    while (!condition.getAsBoolean() && System.nanoTime() < deadlineNs) {
      Thread.sleep(5);
    }
    assertTrue(message, condition.getAsBoolean());
  }
}
