package com.example.airpaste

import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log

class MediaSentinel(
    private val context: Context,
    private val onMediaCaptured: (Uri, Boolean) -> Unit
) : ContentObserver(Handler(Looper.getMainLooper())) {

    companion object {
        private const val TAG = "MediaSentinel"
    }

    override fun onChange(selfChange: Boolean, uri: Uri?) {
        super.onChange(selfChange, uri)
        if (uri == null) return

        Log.d(TAG, "Media change detected: $uri")
        
        // Filter for images/screenshots
        if (uri.toString().contains(MediaStore.Images.Media.EXTERNAL_CONTENT_URI.toString())) {
            var isScreenshot = false
            try {
                val projection = arrayOf(MediaStore.Images.Media.DATA)
                context.contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val path = cursor.getString(cursor.getColumnIndexOrThrow(MediaStore.Images.Media.DATA))
                        if (path != null && path.contains("Screenshot", ignoreCase = true)) {
                            isScreenshot = true
                        }
                    }
                }
            } catch (e: Exception) {
                Log.e(TAG, "Failed to query media path", e)
            }
            onMediaCaptured(uri, isScreenshot)
        }
    }

    fun start() {
        context.contentResolver.registerContentObserver(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            true,
            this
        )
        Log.d(TAG, "Media monitoring started")
    }

    fun stop() {
        context.contentResolver.unregisterContentObserver(this)
        Log.d(TAG, "Media monitoring stopped")
    }
}
