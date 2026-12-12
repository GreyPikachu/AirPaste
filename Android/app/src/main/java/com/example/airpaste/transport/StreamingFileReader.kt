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

    // Сколько байт уже подано в digest. Позволяет пересчитать хэш при
    // перемотке NACK_RESUME и не хэшировать один чанк дважды в нормальном пути.
    private var digestedOffset: Long = 0L
    private var openedSize: Long = -1L
    private var finalDigestHex: String? = null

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
        digest.reset()
        digestedOffset = 0L
        finalDigestHex = null

        if (directFile != null) {
            val stream = FileInputStream(directFile)
            fis = stream
            val ch = stream.channel
            channel = ch
            openedSize = directFile.length()
            return openedSize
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
        openedSize = descriptor.statSize.toLong()
        return openedSize
    }

    /**
     * Считывает 64 КБ чанк по абсолютному смещению byteOffset без промежуточного копирования на флеш!
     *
     * SHA-256 обновляется только новыми байтами: при последовательном чтении —
     * ровно один раз на чанк, а при перемотке назад digest пересчитывается с нуля
     * до запрошенного смещения.
     */
    suspend fun readChunk(byteOffset: Long, bufferSize: Int = 64 * 1024): ByteArray =
        withContext(Dispatchers.IO) {
            require(byteOffset >= 0L) { "byteOffset must be non-negative: $byteOffset" }
            val ch = channel ?: throw IllegalStateException("FileReader not open")
            check(finalDigestHex == null) { "Cannot read after the final digest was finalized" }

            alignDigestTo(ch, byteOffset)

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
                digestedOffset = byteOffset + chunk.size
            }
            chunk
        }

    fun getFinalDigestHex(): String {
        finalDigestHex?.let { return it }
        if (openedSize >= 0L) {
            check(digestedOffset == openedSize) {
                "SHA-256 covers $digestedOffset of $openedSize bytes; cannot finalize an incomplete digest"
            }
        }
        val hashBytes = digest.digest()
        return hashBytes.joinToString("") { "%02x".format(it) }.also { finalDigestHex = it }
    }

    /**
     * Количество байт, уже поданных в потоковый SHA-256.
     */
    fun getDigestedByteCount(): Long = digestedOffset

    /**
     * Приводит состояние digest к позиции [byteOffset]. Нормальный путь —
     * offset == digestedOffset (без чтения). После NACK_RESUME offset меньше
     * digestedOffset, поэтому digest сбрасывается и пересчитывается с начала
     * файла до запрошенной позиции; весь файл заранее не читается.
     */
    private fun alignDigestTo(ch: FileChannel, byteOffset: Long) {
        if (byteOffset == digestedOffset) return

        if (byteOffset < digestedOffset) {
            digest.reset()
            digestedOffset = 0L
        }

        if (byteOffset > digestedOffset) {
            val scratch = ByteBuffer.allocate(64 * 1024)
            var position = digestedOffset
            while (position < byteOffset) {
                scratch.clear()
                scratch.limit(minOf(scratch.capacity().toLong(), byteOffset - position).toInt())
                ch.position(position)
                val read = ch.read(scratch)
                if (read <= 0) break
                scratch.flip()
                val bytes = ByteArray(scratch.remaining())
                scratch.get(bytes)
                digest.update(bytes)
                position += read
                digestedOffset = position
            }
        }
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
