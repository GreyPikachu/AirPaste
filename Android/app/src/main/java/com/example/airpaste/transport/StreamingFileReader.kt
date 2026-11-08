package com.example.airpaste.transport

import android.content.ContentResolver
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.util.Log
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.security.MessageDigest

/**
 * Zero-Copy читатель файлов с потоковым вычислением контрольной суммы SHA-256 на лету.
 *
 * Архитектурные свойства:
 * 1. Читает напрямую из системного дескриптора без предварительного копирования файла в /cache (0 байт расхода флеша).
 * 2. Читает чанки по 64 КБ по абсолютному смещению byteOffset через NIO FileChannel.
 * 3. Хэш SHA-256 обновляется на лету во время чтения чанков (0 мс задержки перед стартом отправки).
 */
class StreamingFileReader : AutoCloseable {

    private val contentResolver: ContentResolver?
    private val uri: Uri?
    private val directFile: File?

    private var pfd: ParcelFileDescriptor? = null
    private var fis: FileInputStream? = null
    private var channel: FileChannel? = null
    private val digest = MessageDigest.getInstance("SHA-256")

    constructor(contentResolver: ContentResolver, uri: Uri) {
        this.contentResolver = contentResolver
        this.uri = uri
        this.directFile = null
    }

    constructor(file: File) {
        this.contentResolver = null
        this.uri = null
        this.directFile = file
    }

    fun open(): Long {
        if (directFile != null) {
            val stream = FileInputStream(directFile)
            fis = stream
            val ch = stream.channel
            channel = ch
            return directFile.length()
        }

        val cr = contentResolver ?: throw IllegalStateException("No ContentResolver or File configured")
        val u = uri ?: throw IllegalStateException("No URI configured")
        val descriptor = cr.openFileDescriptor(u, "r")
            ?: throw IllegalStateException("Cannot open ParcelFileDescriptor for URI: $u")
        pfd = descriptor
        val stream = FileInputStream(descriptor.fileDescriptor)
        fis = stream
        val ch = stream.channel
        channel = ch
        return descriptor.statSize
    }

    /**
     * Считывает 64 КБ чанк по абсолютному смещению byteOffset без промежуточного копирования на флеш!
     */
    suspend fun readChunk(byteOffset: Long, bufferSize: Int = 64 * 1024): ByteArray =
        withContext(Dispatchers.IO) {
            val ch = channel ?: throw IllegalStateException("FileReader not open")
            val buf = ByteBuffer.allocate(bufferSize)

            ch.position(byteOffset)
            while (buf.hasRemaining()) {
                val bytesRead = ch.read(buf)
                if (bytesRead == -1) break
            }

            buf.flip()
            val chunk = ByteArray(buf.remaining())
            buf.get(chunk)

            // Обновляем хэш на лету
            if (chunk.isNotEmpty()) {
                digest.update(chunk)
            }
            chunk
        }

    fun getFinalDigestHex(): String {
        val hashBytes = digest.digest()
        return hashBytes.joinToString("") { "%02x".format(it) }
    }

    override fun close() {
        runCatching { channel?.close() }
        runCatching { fis?.close() }
        runCatching { pfd?.close() }
        channel = null
        fis = null
        pfd = null
    }
}
