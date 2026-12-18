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

package org.webrtc;

import java.util.Collections;
import java.util.HashSet;
import java.util.Set;

/**
 * Runs every frame through two transformers in the order given. It doesn't know what its stages
 * are, so the caller sets the order. A chain is itself a FrameTransformer, so chains can nest, but
 * a transformer can appear only once at any depth: it has one output, so a second appearance would
 * loop frames.
 *
 * <p>Disposing a chain doesn't dispose its stages. Each Java object is disposed separately, and the
 * native references make the order safe.
 */
public class FrameTransformerChain implements FrameTransformer {
  private long nativeFrameTransformerChain;
  // The native pointers of the stages that aren't chains, at any depth. The native chain holds
  // them, so none is freed, and its address reused, while this chain exists.
  private final Set<Long> leaves = new HashSet<>();

  /**
   * @throws IllegalArgumentException if a stage is null, or if a transformer would appear in the
   *     chain more than once, at any depth.
   */
  public FrameTransformerChain(FrameTransformer first, FrameTransformer second) {
    if (first == null || second == null) {
      throw new IllegalArgumentException("Chain stages must not be null.");
    }
    long nativeFirst = first.getNativeFrameTransformer();
    long nativeSecond = second.getNativeFrameTransformer();
    // Each chain built here has distinct leaves, so a transformer can only appear twice if it's in
    // both stages.
    leaves.addAll(leavesOf(first, nativeFirst));
    for (long leaf : leavesOf(second, nativeSecond)) {
      if (!leaves.add(leaf)) {
        throw new IllegalArgumentException("A transformer can't appear in a chain twice.");
      }
    }
    nativeFrameTransformerChain = nativeCreateFrameTransformerChain(nativeFirst, nativeSecond);
  }

  @Override
  public long getNativeFrameTransformer() {
    checkExists();
    return nativeFrameTransformerChain;
  }

  /**
   * Releases this object's reference. An installed chain keeps running until the native objects
   * holding it are destroyed or it's replaced.
   */
  public void dispose() {
    checkExists();
    JniCommon.nativeReleaseRef(nativeFrameTransformerChain);
    nativeFrameTransformerChain = 0;
  }

  private static Set<Long> leavesOf(FrameTransformer stage, long nativeStage) {
    return stage instanceof FrameTransformerChain ? ((FrameTransformerChain) stage).leaves
                                                  : Collections.singleton(nativeStage);
  }

  private void checkExists() {
    if (nativeFrameTransformerChain == 0) {
      throw new IllegalStateException("FrameTransformerChain has been disposed.");
    }
  }

  private static native long nativeCreateFrameTransformerChain(long first, long second);
}
