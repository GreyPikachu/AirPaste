package com.example.airpaste

import java.io.ByteArrayInputStream
import java.io.File
import java.util.concurrent.Executors
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class MediaDispatchOffMainTest {

    @Test
    fun mediaReadAndCompressionRunOnInjectedIoDispatcher() = runBlocking {
        val executor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "airpaste-media-io-test")
        }
        val dispatcher = executor.asCoroutineDispatcher()
        try {
            val compressor = ImageCompressor(dispatcher)
            val caller = Thread.currentThread()

            var readThread: Thread? = null
            val bytes = compressor.readBytesOffMain {
                readThread = Thread.currentThread()
                ByteArrayInputStream(byteArrayOf(1, 2, 3, 4))
            }

            assertArrayEquals(byteArrayOf(1, 2, 3, 4), bytes)
            assertNotNull(readThread)
            assertNotSame("media read must not run on the caller/main thread", caller, readThread)
            assertEquals("airpaste-media-io-test", readThread!!.name)

            var compressionThread: Thread? = null
            val result = compressor.processOffMain {
                compressionThread = Thread.currentThread()
                "decode+resize+webp"
            }

            assertEquals("decode+resize+webp", result)
            assertNotNull(compressionThread)
            assertNotSame("compression must not run on the caller/main thread", caller, compressionThread)
            assertEquals("airpaste-media-io-test", compressionThread!!.name)
        } finally {
            dispatcher.close()
            executor.shutdownNow()
        }
    }

    @Test
    fun productionMediaPathWiresHeavyWorkThroughIoSeam() {
        val observer = readSource("MediaSentinel.kt")
        val service = readSource("SentinelService.kt")
        val compressor = readSource("ImageCompressor.kt")

        val onChange = functionSlice(
            observer,
            "override fun onChange",
            "private suspend fun processMediaUri"
        )
        assertFalse("ContentObserver must not query MediaStore inline", onChange.contains("contentResolver.query"))
        assertFalse("ContentObserver must not open media streams inline", onChange.contains("openInputStream"))
        assertTrue("ContentObserver must enqueue detection", onChange.contains("launch"))
        assertTrue("MediaSentinel must process on an IO dispatcher", observer.contains("Dispatchers.IO"))

        val setup = functionSlice(
            service,
            "private fun setupMediaMonitoring",
            "private fun setupDirectClipboardMonitoring"
        )
        assertTrue(
            "setupMediaMonitoring must launch sendMedia on the media IO scope",
            setup.contains("mediaScope.launch") && setup.contains("sendMedia")
        )

        val sendMedia = functionSlice(
            service,
            "private suspend fun sendMedia",
            "private fun dispatchMediaFallback"
        )
        assertTrue("sendMedia must read media through the async seam", sendMedia.contains("readBytesAsync"))
        assertTrue("sendMedia must compress through the async seam", sendMedia.contains("compressAsync"))
        assertFalse("sendMedia must not call readBytes() inline", sendMedia.contains("readBytes()"))
        assertFalse("sendMedia must not call blocking compress() inline", sendMedia.contains("imageCompressor.compress("))
        assertTrue("sendMedia fallback stream open must hop to IO", sendMedia.contains("withContext(Dispatchers.IO)"))

        val cloudFallback = functionSlice(
            service,
            "private fun sendFirebaseWithSafetyCompression",
            "// ======== Monitoring setup ========"
        )
        assertFalse(
            "Cloud fallback must not compress inline",
            cloudFallback.contains("imageCompressor.compress(")
        )
        assertTrue(
            "Cloud fallback compression must run through mediaScope/compressAsync",
            cloudFallback.contains("mediaScope.launch") && cloudFallback.contains("compressAsync")
        )

        assertTrue("ImageCompressor must expose readBytesAsync", compressor.contains("suspend fun readBytesAsync"))
        assertTrue("ImageCompressor must expose compressAsync", compressor.contains("suspend fun compressAsync"))
    }

    private fun functionSlice(text: String, startMarker: String, endMarker: String): String {
        val start = text.indexOf(startMarker)
        assertTrue("missing source marker: $startMarker", start >= 0)
        val end = text.indexOf(endMarker, start + startMarker.length)
        return text.substring(start, if (end >= 0) end else text.length)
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
