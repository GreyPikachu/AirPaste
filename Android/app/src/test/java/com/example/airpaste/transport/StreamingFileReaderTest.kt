package com.example.airpaste.transport

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest

class StreamingFileReaderTest {

    @Test
    fun testNioReadChunksAndStreamDigest() {
        runBlocking {
            val tempFile = File.createTempFile("streaming_test_", ".bin")
            tempFile.deleteOnExit()

            // Create 128 KB test file: 64 KB of 0xAA and 64 KB of 0xBB
            val part1 = ByteArray(64 * 1024) { 0xAA.toByte() }
            val part2 = ByteArray(64 * 1024) { 0xBB.toByte() }
            val fullData = part1 + part2

            FileOutputStream(tempFile).use { it.write(fullData) }

            val expectedSha256 = MessageDigest.getInstance("SHA-256")
                .digest(fullData)
                .joinToString("") { "%02x".format(it) }

            val reader = StreamingFileReader(tempFile)
            val reportedSize = reader.open()
            assertEquals(128 * 1024L, reportedSize)

            // Read chunk 1 (64 KB)
            val chunk1 = reader.readChunk(0L, 64 * 1024)
            assertEquals(64 * 1024, chunk1.size)
            assertArrayEquals(part1, chunk1)

            // Read chunk 2 (64 KB)
            val chunk2 = reader.readChunk(64 * 1024L, 64 * 1024)
            assertEquals(64 * 1024, chunk2.size)
            assertArrayEquals(part2, chunk2)

            // Check streaming digest
            val calculatedSha256 = reader.getFinalDigestHex()
            assertEquals("Calculated streaming SHA-256 must match full file digest", expectedSha256, calculatedSha256)

            reader.close()
            tempFile.delete()
        }
    }
}
