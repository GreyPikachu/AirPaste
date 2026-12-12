package com.example.airpaste

import android.content.ContentResolver
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.InputStream
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * In-memory image compression utility for AirPaste.
 *
 * Loads an image from a content URI, optionally resizes it to fit within
 * [MAX_DIMENSION] pixels on the longest side, and compresses it to WebP format.
 * All processing happens in memory to avoid disk I/O latency.
 *
 * Callers on the Android main looper must use [readBytesAsync] / [compressAsync],
 * which move the blocking stream read, decode, resize and WebP compression onto
 * [ioDispatcher]. The synchronous [compress] entry point remains available for
 * tests and non-UI callers.
 */
class ImageCompressor(
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO
) {

    companion object {
        private const val TAG = "ImageCompressor"

        /** Maximum dimension (width or height) before auto-resize kicks in. */
        private const val MAX_DIMENSION = 1600

        /** WebP compression quality (0-100). 60 is a good balance to ensure it fits in Firestore 1MB limit. */
        private const val COMPRESSION_QUALITY = 60
    }

    /**
     * Result of image compression.
     *
     * @property bytes The compressed image bytes (WebP format).
     * @property width Width of the (possibly resized) image in pixels.
     * @property height Height of the (possibly resized) image in pixels.
     * @property originalSize Approximate size of the original image data in bytes.
     * @property compressedSize Size of the compressed output in bytes.
     * @property compressionTimeMs Total time taken for load + resize + compress in milliseconds.
     */
    data class CompressedImage(
        val bytes: ByteArray,
        val width: Int,
        val height: Int,
        val originalSize: Long,
        val compressedSize: Int,
        val compressionTimeMs: Long
    )

    /**
     * Testable seam for all blocking media work. The supplied block is always
     * executed on [ioDispatcher], never inline on the caller (main) thread.
     */
    internal suspend fun <T> processOffMain(block: () -> T): T =
        withContext(ioDispatcher) { block() }

    /** Reads raw media bytes off the caller thread. */
    suspend fun readBytesAsync(contentResolver: ContentResolver, uri: Uri): ByteArray? =
        readBytesOffMain { contentResolver.openInputStream(uri) }

    internal suspend fun readBytesOffMain(openStream: () -> InputStream?): ByteArray? =
        processOffMain { openStream()?.use { it.readBytes() } }

    /** Decodes, resizes and WebP-compresses the image off the caller thread. */
    suspend fun compressAsync(contentResolver: ContentResolver, uri: Uri): CompressedImage? =
        processOffMain { compress(contentResolver, uri) }

    /**
     * Compresses an image from a content URI.
     *
     * Steps:
     * 1. Decode bounds to determine original dimensions without loading full bitmap.
     * 2. Calculate inSampleSize for efficient memory usage on very large images.
     * 3. Load the bitmap.
     * 4. Resize if the longest side exceeds [MAX_DIMENSION].
     * 5. Compress to WebP in memory.
     *
     * @param contentResolver The ContentResolver to open the URI.
     * @param uri The content URI of the image.
     * @return A [CompressedImage] on success, or null if the image could not be processed.
     */
    fun compress(contentResolver: ContentResolver, uri: Uri): CompressedImage? {
        val startTime = System.currentTimeMillis()

        try {
            // Step 1: Decode bounds only (no pixel allocation)
            val options = BitmapFactory.Options().apply {
                inJustDecodeBounds = true
            }
            contentResolver.openInputStream(uri)?.use { stream ->
                BitmapFactory.decodeStream(stream, null, options)
            }

            val originalWidth = options.outWidth
            val originalHeight = options.outHeight
            if (originalWidth <= 0 || originalHeight <= 0) {
                Log.e(TAG, "Failed to decode image bounds from URI: $uri")
                return null
            }
            Log.d(TAG, "Original dimensions: ${originalWidth}x${originalHeight}")

            // Estimate original size (rough: w * h * 4 bytes for ARGB_8888)
            val estimatedOriginalSize = originalWidth.toLong() * originalHeight * 4

            // Step 2: Calculate inSampleSize for memory-efficient loading
            // If the image is much larger than MAX_DIMENSION, subsample during decode
            options.inSampleSize = calculateInSampleSize(originalWidth, originalHeight, MAX_DIMENSION)
            options.inJustDecodeBounds = false

            val loadStart = System.currentTimeMillis()

            // Step 3: Load bitmap
            val rawBitmap = contentResolver.openInputStream(uri)?.use { stream ->
                BitmapFactory.decodeStream(stream, null, options)
            }

            if (rawBitmap == null) {
                Log.e(TAG, "Failed to decode bitmap from URI: $uri")
                return null
            }

            val loadTimeMs = System.currentTimeMillis() - loadStart
            Log.d(TAG, "Bitmap loaded in ${loadTimeMs}ms: ${rawBitmap.width}x${rawBitmap.height} (inSampleSize=${options.inSampleSize})")

            // Step 4: Resize if needed
            val resizeStart = System.currentTimeMillis()
            val resizedBitmap = resizeIfNeeded(rawBitmap)
            val resizeTimeMs = System.currentTimeMillis() - resizeStart

            if (resizedBitmap !== rawBitmap) {
                Log.d(TAG, "Resized to ${resizedBitmap.width}x${resizedBitmap.height} in ${resizeTimeMs}ms")
                rawBitmap.recycle() // Free the original bitmap
            } else {
                Log.d(TAG, "No resize needed (${resizedBitmap.width}x${resizedBitmap.height})")
            }

            // Step 5: Compress to WebP in memory
            val compressStart = System.currentTimeMillis()
            val outputStream = ByteArrayOutputStream()

            val compressFormat = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                Bitmap.CompressFormat.WEBP_LOSSY
            } else {
                @Suppress("DEPRECATION")
                Bitmap.CompressFormat.WEBP
            }

            val success = resizedBitmap.compress(compressFormat, COMPRESSION_QUALITY, outputStream)

            if (!success) {
                Log.e(TAG, "Bitmap.compress() returned false")
                resizedBitmap.recycle()
                return null
            }

            val compressTimeMs = System.currentTimeMillis() - compressStart
            val compressedBytes = outputStream.toByteArray()
            val totalTimeMs = System.currentTimeMillis() - startTime

            val ratio = if (estimatedOriginalSize > 0) {
                (compressedBytes.size.toFloat() / estimatedOriginalSize * 100).toInt()
            } else 0

            Log.i(TAG, "Compression complete in ${totalTimeMs}ms: " +
                    "${resizedBitmap.width}x${resizedBitmap.height}, " +
                    "${compressedBytes.size / 1024}KB (${ratio}% of estimated raw), " +
                    "load=${loadTimeMs}ms resize=${resizeTimeMs}ms compress=${compressTimeMs}ms")

            val result = CompressedImage(
                bytes = compressedBytes,
                width = resizedBitmap.width,
                height = resizedBitmap.height,
                originalSize = estimatedOriginalSize,
                compressedSize = compressedBytes.size,
                compressionTimeMs = totalTimeMs
            )

            resizedBitmap.recycle()
            return result

        } catch (e: OutOfMemoryError) {
            Log.e(TAG, "OOM while compressing image from $uri", e)
            return null
        } catch (e: Exception) {
            Log.e(TAG, "Error compressing image from $uri", e)
            return null
        }
    }

    /**
     * Resizes a bitmap so that neither dimension exceeds [MAX_DIMENSION],
     * preserving aspect ratio. Returns the same bitmap reference if no resize is needed.
     */
    private fun resizeIfNeeded(bitmap: Bitmap): Bitmap {
        val width = bitmap.width
        val height = bitmap.height
        val maxSide = maxOf(width, height)

        if (maxSide <= MAX_DIMENSION) {
            return bitmap // No resize needed
        }

        val scale = MAX_DIMENSION.toFloat() / maxSide
        val newWidth = (width * scale).toInt()
        val newHeight = (height * scale).toInt()

        return Bitmap.createScaledBitmap(bitmap, newWidth, newHeight, true)
    }

    /**
     * Calculates an appropriate inSampleSize for [BitmapFactory.Options] to subsample
     * a large image during decoding. This reduces memory usage significantly.
     *
     * The returned sample size is a power of 2 such that the decoded image dimensions
     * are at least [targetMaxDimension] on the longest side.
     */
    private fun calculateInSampleSize(width: Int, height: Int, targetMaxDimension: Int): Int {
        var inSampleSize = 1
        val maxSide = maxOf(width, height)

        if (maxSide > targetMaxDimension) {
            val halfMaxSide = maxSide / 2
            // Calculate the largest inSampleSize value that is a power of 2 and keeps
            // the resulting dimension larger than the target
            while (halfMaxSide / inSampleSize >= targetMaxDimension) {
                inSampleSize *= 2
            }
        }

        return inSampleSize
    }
}
