package com.example.airpaste

import android.util.Log
import java.io.DataOutputStream
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.Executors

class NetworkClient {

    companion object {
        private const val TAG = "NetworkClient"
        private const val TIMEOUT = 2000 // 2 seconds
        
        // Unencrypted types
        const val TYPE_TEXT = 0x01.toByte()
        const val TYPE_IMAGE = 0x02.toByte()
        const val TYPE_SCREENSHOT = 0x03.toByte()
        const val TYPE_FILE = 0x04.toByte()
        
        // Encrypted types — receiver knows to decrypt these
        const val TYPE_TEXT_ENCRYPTED = 0x11.toByte()
        const val TYPE_IMAGE_ENCRYPTED = 0x12.toByte()
        const val TYPE_SCREENSHOT_ENCRYPTED = 0x13.toByte()
    }

    private val executor = Executors.newSingleThreadExecutor()
    
    /** Optional CryptoManager. If set, data will be encrypted before sending. */
    var cryptoManager: CryptoManager? = null

    /**
     * Sends data, automatically encrypting if a CryptoManager with a key is available.
     * Falls back to unencrypted if encryption fails or no key is configured.
     */
    fun sendData(host: String, port: Int, type: Byte, data: ByteArray, onResult: ((Boolean) -> Unit)? = null) {
        executor.execute {
            val crypto = cryptoManager
            crypto?.reloadKey()
            val (finalType, finalData) = if (crypto != null && crypto.isKeyAvailable) {
                val encrypted = crypto.encrypt(data)
                if (encrypted != null) {
                    val encType = when (type) {
                        TYPE_TEXT -> TYPE_TEXT_ENCRYPTED
                        TYPE_IMAGE -> TYPE_IMAGE_ENCRYPTED
                        TYPE_SCREENSHOT -> TYPE_SCREENSHOT_ENCRYPTED
                        else -> type
                    }
                    Log.d(TAG, "Data encrypted: ${data.size} -> ${encrypted.size} bytes")
                    Pair(encType, encrypted)
                } else {
                    Log.w(TAG, "Encryption failed, sending unencrypted")
                    Pair(type, data)
                }
            } else {
                Pair(type, data)
            }
            
            var socket: Socket? = null
            try {
                Log.d(TAG, "Connecting to $host:$port...")
                socket = Socket()
                socket.connect(InetSocketAddress(host, port), TIMEOUT)
                
                val outputStream = DataOutputStream(socket.getOutputStream())
                
                // Header-first: Type (1 byte) + Size (4 bytes)
                outputStream.writeByte(finalType.toInt())
                outputStream.writeInt(finalData.size)
                
                // Payload
                outputStream.write(finalData)
                outputStream.flush()
                
                val encLabel = if (finalType == TYPE_TEXT_ENCRYPTED || finalType == TYPE_IMAGE_ENCRYPTED || finalType == TYPE_SCREENSHOT_ENCRYPTED) " [ENCRYPTED]" else ""
                Log.i(TAG, "Data sent successfully: ${finalData.size} bytes$encLabel")
                onResult?.invoke(true)
            } catch (e: Exception) {
                Log.e(TAG, "Failed to send data to $host:$port", e)
                onResult?.invoke(false)
            } finally {
                try {
                    socket?.close()
                } catch (e: Exception) {
                    // Ignore
                }
            }
        }
    }

    fun sendStream(host: String, port: Int, type: Byte, size: Long, inputStream: InputStream, onResult: ((Boolean) -> Unit)? = null) {
        executor.execute {
            var socket: Socket? = null
            try {
                Log.d(TAG, "Streaming to $host:$port...")
                socket = Socket()
                socket.connect(InetSocketAddress(host, port), TIMEOUT)
                
                val outputStream = DataOutputStream(socket.getOutputStream())
                
                // Header-first
                outputStream.writeByte(type.toInt())
                // For large files, we might need a Long size, but let's stick to Int for now as per requirements or use a special header
                outputStream.writeInt(size.toInt()) 
                
                val buffer = ByteArray(8192)
                var bytesRead: Int
                var totalSent = 0L
                
                while (inputStream.read(buffer).also { bytesRead = it } != -1) {
                    outputStream.write(buffer, 0, bytesRead)
                    totalSent += bytesRead
                }
                outputStream.flush()
                
                Log.i(TAG, "Stream sent successfully: $totalSent bytes")
                onResult?.invoke(true)
            } catch (e: Exception) {
                Log.e(TAG, "Failed to stream data to $host:$port", e)
                onResult?.invoke(false)
            } finally {
                try {
                    inputStream.close()
                    socket?.close()
                } catch (e: Exception) {
                    // Ignore
                }
            }
        }
    }

    @Volatile
    var cancelCurrentTransfer = false

    fun cancelTransfer() {
        cancelCurrentTransfer = true
    }

    fun sendFileStream(
        host: String, port: Int, filename: String, size: Long, inputStream: java.io.InputStream, 
        onProgress: ((Int) -> Unit)? = null, 
        onResult: ((Boolean) -> Unit)? = null
    ) {
        executor.execute {
            var socket: Socket? = null
            cancelCurrentTransfer = false
            try {
                Log.d(TAG, "Streaming file to $host:$port...")
                socket = Socket()
                socket.connect(InetSocketAddress(host, port), TIMEOUT)
                
                val outputStream = DataOutputStream(socket.getOutputStream())
                
                // Header
                outputStream.writeByte(TYPE_FILE.toInt())
                
                val nameBytes = filename.toByteArray(Charsets.UTF_8)
                outputStream.writeShort(nameBytes.size)
                outputStream.write(nameBytes)
                
                outputStream.writeLong(size) // 8 bytes size
                
                val buffer = ByteArray(8192)
                var bytesRead: Int
                var totalSent = 0L
                var lastProgress = -1
                
                while (inputStream.read(buffer).also { bytesRead = it } != -1) {
                    if (cancelCurrentTransfer) {
                        throw java.util.concurrent.CancellationException("Transfer cancelled by user")
                    }
                    outputStream.write(buffer, 0, bytesRead)
                    totalSent += bytesRead
                    
                    if (size > 0) {
                        val progress = ((totalSent.toDouble() / size.toDouble()) * 100).toInt()
                        if (progress != lastProgress) {
                            lastProgress = progress
                            onProgress?.invoke(progress)
                        }
                    }
                }
                outputStream.flush()
                
                Log.i(TAG, "File stream sent successfully: $totalSent bytes")
                onResult?.invoke(true)
            } catch (e: java.util.concurrent.CancellationException) {
                Log.w(TAG, "Transfer cancelled")
                onResult?.invoke(false)
            } catch (e: Exception) {
                Log.e(TAG, "Failed to stream file to $host:$port", e)
                onResult?.invoke(false)
            } finally {
                try {
                    inputStream.close()
                    socket?.close()
                } catch (e: Exception) {
                    // Ignore
                }
            }
        }
    }
}
