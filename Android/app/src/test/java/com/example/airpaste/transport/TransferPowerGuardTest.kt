package com.example.airpaste.transport

import org.junit.Assert.*
import org.junit.Test

class TransferPowerGuardTest {

    @Test
    fun testActiveTransfersReferenceCountingAndTouch() {
        val guard = TransferPowerGuard(null)
        assertEquals(0, guard.currentActiveTransfers)

        // First transfer starts
        guard.acquireForTransfer()
        assertEquals(1, guard.currentActiveTransfers)

        // Touch during chunk streaming
        guard.touch()
        assertEquals(1, guard.currentActiveTransfers)

        // Second parallel transfer starts
        guard.acquireForTransfer()
        assertEquals(2, guard.currentActiveTransfers)

        // First finishes
        guard.releaseForTransfer()
        assertEquals(1, guard.currentActiveTransfers)

        // Second finishes -> count drops to 0, all locks released
        guard.releaseForTransfer()
        assertEquals(0, guard.currentActiveTransfers)

        // ReleaseAllLocks resets counter
        guard.acquireForTransfer()
        assertEquals(1, guard.currentActiveTransfers)
        guard.releaseAllLocks()
        assertEquals(0, guard.currentActiveTransfers)
    }
}
