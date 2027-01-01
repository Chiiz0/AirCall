package org.webrtc.audio;

import static org.junit.Assert.assertEquals;
import org.junit.Test;

public class DigitalAudioClockTest {
    @Test public void skipsMissedTicksWithoutPlaybackBursts() {
        assertEquals(10_000_000L, DigitalAudioClock.nextDeadline(0, 1_000_000));
        assertEquals(1_210_000_000L, DigitalAudioClock.nextDeadline(0, 1_200_000_000L));
    }
}
