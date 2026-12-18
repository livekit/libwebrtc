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

import static org.junit.Assert.fail;
import static org.mockito.Mockito.mock;

import androidx.test.InstrumentationRegistry;
import androidx.test.filters.SmallTest;
import java.util.Arrays;
import org.junit.Before;
import org.junit.Test;

/** Tests for {@link FrameTransformerChain}. */
public class FrameTransformerChainTest {
  private PeerConnection pc;

  @Before
  public void setUp() {
    PeerConnectionFactory.initialize(PeerConnectionFactory.InitializationOptions
            .builder(InstrumentationRegistry.getTargetContext())
            .setNativeLibraryName(TestConstants.NATIVE_LIBRARY)
            .createInitializationOptions());
    PeerConnectionFactory factory = PeerConnectionFactory.builder().createPeerConnectionFactory();
    PeerConnection.RTCConfiguration config = new PeerConnection.RTCConfiguration(Arrays.asList());
    config.sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN;
    pc = factory.createPeerConnection(config, mock(PeerConnection.Observer.class));
  }

  @Test
  @SmallTest
  public void testNestsDistinctStages() {
    FrameTransformerChain nested = new FrameTransformerChain(
        new FrameTransformerChain(makeSendTransformer(), makeSendTransformer()),
        makeSendTransformer());
    pc.addTransceiver(MediaStreamTrack.MediaType.MEDIA_TYPE_VIDEO)
        .getSender()
        .setFrameTransformer(nested);
  }

  // A transformer has one output, so one that appears twice would loop frames.
  @Test
  @SmallTest
  public void testRejectsATransformerThatAppearsTwice() {
    FrameMetadataTransformer a = makeSendTransformer();
    FrameMetadataTransformer b = makeSendTransformer();
    FrameMetadataTransformer c = makeSendTransformer();
    FrameTransformerChain ab = new FrameTransformerChain(a, b);
    FrameTransformerChain bc = new FrameTransformerChain(b, c);

    assertRejected(a, a);
    assertRejected(a, ab);
    assertRejected(ab, a);
    assertRejected(ab, bc);
    assertRejected(ab, ab);
  }

  private static FrameMetadataTransformer makeSendTransformer() {
    return FrameMetadataTransformerFactory.createFrameMetadataTransformer(
        FrameMetadataTransformer.Direction.SEND);
  }

  private static void assertRejected(FrameTransformer first, FrameTransformer second) {
    try {
      new FrameTransformerChain(first, second);
    } catch (IllegalArgumentException e) {
      return;
    }
    fail("Expected the chain to be rejected.");
  }
}
