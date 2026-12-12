package com.example.airpaste

import com.example.airpaste.transport.FileTransferOutcome
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * TASK-080: only a retryable no-frame/no-transport outcome may start the
 * encrypted legacy fallback, and it may start at most once.
 */
class SafeCascadeFallbackTest {

    private class Recorder {
        val fallbackAttempts = AtomicInteger(0)
        val completions = mutableListOf<Boolean>()

        val coordinator = FileCascadeCoordinator(
            tryLegacyFallback = { fallbackAttempts.incrementAndGet() },
            complete = { completions.add(it) }
        )
    }

    @Test
    fun successNeverFallsBack() {
        val recorder = Recorder()

        recorder.coordinator.onTransferOutcome(FileTransferOutcome.SUCCESS)
        recorder.coordinator.onTransferOutcome(FileTransferOutcome.SUCCESS)

        assertEquals(0, recorder.fallbackAttempts.get())
        assertEquals(listOf(true), recorder.completions)
    }

    @Test
    fun terminalFailureNeverFallsBack() {
        val recorder = Recorder()

        recorder.coordinator.onTransferOutcome(FileTransferOutcome.TERMINAL_FAILURE)
        recorder.coordinator.onTransferOutcome(FileTransferOutcome.TERMINAL_FAILURE)

        assertEquals(0, recorder.fallbackAttempts.get())
        assertEquals(listOf(false), recorder.completions)
    }

    @Test
    fun retryableNoTransportStartsExactlyOneFallback() {
        val recorder = Recorder()

        recorder.coordinator.onTransferOutcome(FileTransferOutcome.RETRYABLE_NO_TRANSPORT)
        recorder.coordinator.onTransferOutcome(FileTransferOutcome.RETRYABLE_NO_TRANSPORT)
        recorder.coordinator.onTransferOutcome(FileTransferOutcome.RETRYABLE_NO_TRANSPORT)

        assertEquals(1, recorder.fallbackAttempts.get())
        // The fallback path owns completion; the coordinator must not report a
        // premature failure while the legacy/WebRTC attempt is in flight.
        assertEquals(0, recorder.completions.size)
    }

    @Test
    fun terminalOutcomeAfterRetryableDoesNotFallBackAgainOrCompleteTwice() {
        val recorder = Recorder()

        recorder.coordinator.onTransferOutcome(FileTransferOutcome.RETRYABLE_NO_TRANSPORT)
        recorder.coordinator.onTransferOutcome(FileTransferOutcome.SUCCESS)
        recorder.coordinator.onTransferOutcome(FileTransferOutcome.TERMINAL_FAILURE)

        assertEquals(1, recorder.fallbackAttempts.get())
        assertEquals(0, recorder.completions.size)
    }

    @Test
    fun retryableAfterTerminalNeverFallsBack() {
        val recorder = Recorder()

        recorder.coordinator.onTransferOutcome(FileTransferOutcome.TERMINAL_FAILURE)
        recorder.coordinator.onTransferOutcome(FileTransferOutcome.RETRYABLE_NO_TRANSPORT)

        assertEquals(0, recorder.fallbackAttempts.get())
        assertEquals(listOf(false), recorder.completions)
    }
}
