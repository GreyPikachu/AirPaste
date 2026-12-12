package com.example.airpaste

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LegacyFileFallbackSourceTest {

    @Test
    fun senderNeverWritesPlaintextFileType() {
        val networkClient = readSource("NetworkClient.kt")
        val sendFileStream = functionSlice(
            networkClient,
            "fun sendFileStream",
            "\n    }\n}"
        )

        assertTrue("legacy file sender must require CryptoManager", sendFileStream.contains("cryptoManager"))
        assertTrue("legacy file sender must encrypt chunks", sendFileStream.contains("encrypt"))
        assertTrue("legacy file sender must use type 0x14", sendFileStream.contains("TYPE_FILE_ENCRYPTED"))
        assertFalse(
            "legacy file sender must never write plaintext TYPE_FILE",
            sendFileStream.contains("writeByte(TYPE_FILE.toInt())")
        )
    }

    @Test
    fun airWireFileAttemptOnlyFallsBackOnRetryableNoFrameOutcome() {
        val service = readSource("SentinelService.kt")
        val sendFile = functionSlice(
            service,
            "private fun sendFile(",
            "private fun sendEncryptedLegacyFile("
        )

        assertTrue("AirWire file path must still be present", sendFile.contains("engine.enqueueFileTransfer"))
        assertTrue(
            "AirWire outcome must be routed through the safe cascade coordinator",
            sendFile.contains("FileCascadeCoordinator") &&
                sendFile.contains("cascade.onTransferOutcome(outcome)")
        )
        val airWireCompletion = sendFile.substringAfter("engine.enqueueFileTransfer(")
        assertFalse(
            "AirWire completion must not directly trigger WebRTC resend",
            airWireCompletion.contains("sendFileViaWebRTC")
        )
        assertFalse(
            "AirWire completion must not directly trigger the legacy stream sender",
            airWireCompletion.contains("networkClient.sendFileStream")
        )
        assertFalse(
            "Legacy fallback must stay behind the retryable coordinator branch",
            sendFile.substringBefore("tryLegacyFallback").contains("sendEncryptedLegacyFile")
        )
        val fallbackBranch = sendFile
            .substringAfter("tryLegacyFallback = {")
            .substringBefore("complete = {")
        assertTrue(
            "Retryable no-frame outcome must invoke the encrypted legacy fallback",
            fallbackBranch.contains("sendEncryptedLegacyFile")
        )
        assertTrue(
            "Terminal failures must report the no-resend policy",
            sendFile.contains("not resending")
        )
    }

    private fun functionSlice(text: String, startMarker: String, endMarker: String): String {
        val start = text.indexOf(startMarker)
        assertTrue("missing source marker: $startMarker", start >= 0)
        val end = text.indexOf(endMarker, start + startMarker.length)
        assertTrue("missing end marker: $endMarker", end >= 0)
        return text.substring(start, end)
    }

    private fun readSource(fileName: String): String {
        val relative = "app/src/main/java/com/example/airpaste/$fileName"
        val workingDir = System.getProperty("user.dir") ?: "."
        var dir: File? = File(workingDir).absoluteFile
        while (dir != null) {
            val candidates = listOf(File(dir, relative), File(dir, "Android/$relative"))
            candidates.firstOrNull { it.isFile }?.let { return it.readText() }
            dir = dir.parentFile
        }
        throw AssertionError("Could not locate $relative from $workingDir")
    }
}
