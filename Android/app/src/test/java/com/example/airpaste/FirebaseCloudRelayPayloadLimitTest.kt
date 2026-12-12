package com.example.airpaste

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FirebaseCloudRelayPayloadLimitTest {

    @Test
    fun base64ExpansionRoundsUpAfterMultiplication() {
        assertEquals(0L, FirestorePayloadLimit.base64ExpandedLength(0))
        assertEquals(2L, FirestorePayloadLimit.base64ExpandedLength(1))
        assertEquals(3L, FirestorePayloadLimit.base64ExpandedLength(2))
        assertEquals(4L, FirestorePayloadLimit.base64ExpandedLength(3))
        assertEquals(6L, FirestorePayloadLimit.base64ExpandedLength(4))
        assertEquals(1_133_334L, FirestorePayloadLimit.base64ExpandedLength(850_000))
    }

    @Test
    fun payloadLimitAccountsForBase64Expansion() {
        // 850 KB raw becomes ~1.13 MB of Base64 and must be rejected.
        assertFalse(FirestorePayloadLimit.acceptsRawPayload(850_000))
    }

    @Test
    fun maximumAcceptedRawPayloadFitsButNextByteDoesNot() {
        val maximum = FirestorePayloadLimit.MAX_RAW_PAYLOAD_BYTES
        assertTrue(FirestorePayloadLimit.acceptsRawPayload(maximum))
        assertFalse(FirestorePayloadLimit.acceptsRawPayload(maximum + 1))

        val expanded = FirestorePayloadLimit.paddedBase64Length(maximum)
        assertTrue(expanded <= FirestorePayloadLimit.MAX_BASE64_FIELD_BYTES)
        assertTrue(
            FirestorePayloadLimit.paddedBase64Length(maximum + 1) >
                FirestorePayloadLimit.MAX_BASE64_FIELD_BYTES
        )
    }

    @Test
    fun envelopeReserveKeepsTheDocumentUnderFirestoreLimit() {
        assertTrue(
            FirestorePayloadLimit.MAX_BASE64_FIELD_BYTES +
                FirestorePayloadLimit.ENVELOPE_RESERVE_BYTES <=
                FirestorePayloadLimit.DOCUMENT_LIMIT_BYTES
        )
    }

    @Test
    fun negativePayloadIsRejected() {
        assertFalse(FirestorePayloadLimit.acceptsRawPayload(-1))
    }
}
