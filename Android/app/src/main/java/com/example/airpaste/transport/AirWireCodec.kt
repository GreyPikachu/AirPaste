package com.example.airpaste.transport

import android.util.Log
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.SecureRandom
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Унифицированный бинарный кодек AirWire v3.
 *
 * Формат кадра:
 * - 30 байт фиксированный заголовок (передается как AAD в AES-256-GCM)
 * - 12 байт Nonce (IV)
 * - N байт Ciphertext + 16 байт GCM Tag
 *
 * Сессионные ключи деривируются для каждой передачи через HKDF-SHA256 (RFC 5869).
 */
object AirWireCodec {
    private const val TAG = "AirWireCodec"

    const val HEADER_SIZE = 30
    const val GCM_IV_SIZE = 12
    const val GCM_TAG_SIZE = 16
    const val GCM_OVERHEAD = GCM_IV_SIZE + GCM_TAG_SIZE // 28 байт
    const val MAX_CHUNK_SIZE = 64 * 1024 // 65 536 байт

    // Версия протокола (старшие 4 бита байта 0)
    const val PROTOCOL_VERSION = 3

    // Флаги (младшие 4 бита байта 0)
    const val FLAG_URGENT = 0x01
    const val FLAG_FINAL_CHUNK = 0x02

    // Типы кадров AirWire v3
    const val TYPE_PAIR_HANDSHAKE: Byte = 0x01
    const val TYPE_CLIPBOARD_TEXT: Byte = 0x02
    const val TYPE_MEDIA_IMAGE: Byte = 0x03
    const val TYPE_MEDIA_SCREENSHOT: Byte = 0x04
    const val TYPE_FILE_META: Byte = 0x05
    const val TYPE_FILE_CHUNK: Byte = 0x06
    const val TYPE_FILE_EOF: Byte = 0x07
    const val TYPE_ACK_FINAL: Byte = 0xFD.toByte()
    const val TYPE_ACK: Byte = 0xFE.toByte()
    const val TYPE_NACK_RESUME: Byte = 0xFF.toByte()

    private val SHA256_HEX = Regex("^[0-9a-f]{64}$")

    data class FrameHeader(
        val version: Int = PROTOCOL_VERSION,
        val flags: Int = 0,
        val frameType: Byte,
        val transferId: UUID,
        val byteOffset: Long,
        val plaintextLength: Int
    ) {
        val isUrgent: Boolean get() = (flags and FLAG_URGENT) != 0
        val isFinalChunk: Boolean get() = (flags and FLAG_FINAL_CHUNK) != 0
        val totalFrameLength: Int get() = HEADER_SIZE + GCM_OVERHEAD + plaintextLength
    }

    data class DecodedFrame(
        val header: FrameHeader,
        val payload: ByteArray
    ) {
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (javaClass != other?.javaClass) return false
            other as DecodedFrame
            if (header != other.header) return false
            return payload.contentEquals(other.payload)
        }

        override fun hashCode(): Int {
            var result = header.hashCode()
            result = 31 * result + payload.contentHashCode()
            return result
        }
    }

    /**
     * Деривация уникального сессионного подключа через HKDF-SHA256 (RFC 5869).
     * PRK = HMAC-SHA256(salt = transferId, IKM = masterKey)
     * OKM = HMAC-SHA256(PRK, info = "airwire-v3-transfer" || 0x01)
     */
    fun deriveSessionKey(masterKey: ByteArray, transferId: UUID): ByteArray {
        require(masterKey.isNotEmpty()) { "Master key must not be empty" }

        val salt = ByteBuffer.allocate(16).apply {
            putLong(transferId.mostSignificantBits)
            putLong(transferId.leastSignificantBits)
        }.array()

        val info = "airwire-v3-transfer".toByteArray(Charsets.UTF_8)

        try {
            // HKDF-Extract
            val macExtract = Mac.getInstance("HmacSHA256")
            macExtract.init(SecretKeySpec(salt, "HmacSHA256"))
            val prk = macExtract.doFinal(masterKey)

            // HKDF-Expand (32 байта для ключа AES-256)
            val macExpand = Mac.getInstance("HmacSHA256")
            macExpand.init(SecretKeySpec(prk, "HmacSHA256"))
            macExpand.update(info)
            macExpand.update(0x01.toByte())
            return macExpand.doFinal().copyOf(32)
        } catch (e: Exception) {
            Log.e(TAG, "HKDF session key derivation failed: ${e.message}", e)
            throw IllegalStateException("Failed to derive HKDF session key", e)
        }
    }

    /**
     * Создает зашифрованный кадр AirWire v3 с 30-байтным заголовком (AAD).
     */
    fun encodeFrame(
        sessionKey: ByteArray,
        frameType: Byte,
        transferId: UUID,
        byteOffset: Long,
        payload: ByteArray,
        flags: Int = 0
    ): ByteArray {
        require(sessionKey.size == 32) { "Session key must be 32 bytes (AES-256)" }
        require(byteOffset >= 0) { "ByteOffset must be non-negative: $byteOffset" }
        require(payload.size <= MAX_CHUNK_SIZE) { "Payload size ${payload.size} exceeds maximum $MAX_CHUNK_SIZE" }

        val header = ByteArray(HEADER_SIZE)
        val buf = ByteBuffer.wrap(header).order(ByteOrder.BIG_ENDIAN)

        // Байт 0: Version (старшие 4 бита) + Flags (младшие 4 бита)
        val versionAndFlags = ((PROTOCOL_VERSION and 0x0F) shl 4) or (flags and 0x0F)
        buf.put(versionAndFlags.toByte())
        buf.put(frameType)
        buf.putLong(transferId.mostSignificantBits)
        buf.putLong(transferId.leastSignificantBits)
        buf.putLong(byteOffset)
        buf.putInt(payload.size)

        val iv = ByteArray(GCM_IV_SIZE).also { SecureRandom().nextBytes(it) }

        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        val keySpec = SecretKeySpec(sessionKey, "AES")
        val gcmSpec = GCMParameterSpec(128, iv)
        cipher.init(Cipher.ENCRYPT_MODE, keySpec, gcmSpec)
        cipher.updateAAD(header)

        val ciphertextWithTag = cipher.doFinal(payload)

        return ByteBuffer.allocate(HEADER_SIZE + GCM_IV_SIZE + ciphertextWithTag.size).apply {
            put(header)
            put(iv)
            put(ciphertextWithTag)
        }.array()
    }

    /**
     * Парсит 30-байтный заголовок кадра без расшифровки тела.
     */
    fun parseHeader(rawHeader: ByteArray): FrameHeader {
        require(rawHeader.size >= HEADER_SIZE) { "Header size must be at least $HEADER_SIZE bytes (got ${rawHeader.size})" }

        val buf = ByteBuffer.wrap(rawHeader).order(ByteOrder.BIG_ENDIAN)
        val versionAndFlags = buf.get().toInt() and 0xFF
        val version = (versionAndFlags shr 4) and 0x0F
        val flags = versionAndFlags and 0x0F

        // Поддерживаем версию 3, а также толерантность к legacy маркерам 0x22 / 0x23
        require(version == PROTOCOL_VERSION || versionAndFlags == 0x22 || versionAndFlags == 0x23) {
            "Invalid AirWire protocol version: $version (raw: 0x${versionAndFlags.toString(16)})"
        }

        val frameType = buf.get()
        val mostSig = buf.long
        val leastSig = buf.long
        val transferId = UUID(mostSig, leastSig)
        val byteOffset = buf.long
        val plaintextLen = buf.int

        require(byteOffset >= 0L) { "Negative byteOffset: $byteOffset" }
        require(plaintextLen in 0..MAX_CHUNK_SIZE) { "Plaintext length $plaintextLen exceeds limit $MAX_CHUNK_SIZE" }

        val normalizedFlags = if (versionAndFlags == 0x23) FLAG_URGENT else flags
        return FrameHeader(
            version = if (version == PROTOCOL_VERSION) PROTOCOL_VERSION else 3,
            flags = normalizedFlags,
            frameType = frameType,
            transferId = transferId,
            byteOffset = byteOffset,
            plaintextLength = plaintextLen
        )
    }

    /**
     * Расшифровывает и валидирует входящий зашифрованный кадр с проверкой AAD.
     */
    fun decodeFrame(sessionKey: ByteArray, rawFrame: ByteArray): DecodedFrame {
        require(rawFrame.size >= HEADER_SIZE + GCM_OVERHEAD) {
            "Frame size ${rawFrame.size} is smaller than minimum ${HEADER_SIZE + GCM_OVERHEAD}"
        }

        val headerBytes = rawFrame.copyOfRange(0, HEADER_SIZE)
        val header = parseHeader(headerBytes)

        val expectedTotal = HEADER_SIZE + GCM_OVERHEAD + header.plaintextLength
        require(rawFrame.size == expectedTotal) {
            "Frame length mismatch: expected $expectedTotal bytes, got ${rawFrame.size}"
        }

        val iv = rawFrame.copyOfRange(HEADER_SIZE, HEADER_SIZE + GCM_IV_SIZE)
        val ciphertextWithTag = rawFrame.copyOfRange(HEADER_SIZE + GCM_IV_SIZE, rawFrame.size)

        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        val keySpec = SecretKeySpec(sessionKey, "AES")
        val gcmSpec = GCMParameterSpec(128, iv)
        cipher.init(Cipher.DECRYPT_MODE, keySpec, gcmSpec)
        cipher.updateAAD(headerBytes)

        val plaintext = cipher.doFinal(ciphertextWithTag)
        return DecodedFrame(header, plaintext)
    }

    /**
     * Вспомогательный метод сборки контрольных кадров (ACK, ACK_FINAL, NACK_RESUME)
     * с автоматической деривацией сессионного ключа из мастер-ключа.
     */
    fun buildControlFrame(
        frameType: Byte,
        transferId: UUID,
        byteOffset: Long,
        payload: ByteArray = ByteArray(0),
        masterKey: ByteArray
    ): ByteArray {
        val sessionKey = deriveSessionKey(masterKey, transferId)
        return encodeFrame(
            sessionKey = sessionKey,
            frameType = frameType,
            transferId = transferId,
            byteOffset = byteOffset,
            payload = payload,
            flags = FLAG_URGENT
        )
    }

    /**
     * Canonical FILE_META v1:
     * {"v":1,"name":"...","size":123,"sha256":null}
     *
     * The name is escaped by a real JSON string serializer (quotes, backslashes and
     * all U+0000..U+001F control characters). At META time the digest is unknown
     * because the sender must not pre-read the file; it is delivered in FILE_EOF.
     */
    fun encodeFileMetaJson(
        fileName: String,
        size: Long,
        sha256: String? = null
    ): ByteArray {
        require(size >= 0L) { "File size must be non-negative: $size" }
        val digestJson = if (sha256 == null) {
            "null"
        } else {
            require(SHA256_HEX.matches(sha256)) {
                "FILE_META sha256 must be 64 lowercase hex characters"
            }
            canonicalJsonString(sha256)
        }
        val json = "{\"v\":1,\"name\":${canonicalJsonString(fileName)}," +
            "\"size\":$size,\"sha256\":$digestJson}"
        return json.toByteArray(Charsets.UTF_8)
    }

    /**
     * Canonical FILE_EOF v1:
     * {"v":1,"size":123,"sha256":"<64 lowercase hex chars>"}
     */
    fun encodeFileEofJson(size: Long, sha256: String): ByteArray {
        require(size >= 0L) { "File size must be non-negative: $size" }
        require(SHA256_HEX.matches(sha256)) {
            "FILE_EOF sha256 must be 64 lowercase hex characters"
        }
        val json = "{\"v\":1,\"size\":$size,\"sha256\":${canonicalJsonString(sha256)}}"
        return json.toByteArray(Charsets.UTF_8)
    }

    /**
     * RFC 8259 JSON string encoder. Non-ASCII text stays as raw UTF-8, matching the
     * frozen contract examples for Cyrillic filenames.
     */
    private fun canonicalJsonString(value: String): String {
        val out = StringBuilder(value.length + 2)
        out.append('"')
        for (ch in value) {
            when (ch) {
                '"' -> out.append("\\\"")
                '\\' -> out.append("\\\\")
                '\b' -> out.append("\\b")
                '\u000C' -> out.append("\\f")
                '\n' -> out.append("\\n")
                '\r' -> out.append("\\r")
                '\t' -> out.append("\\t")
                else -> {
                    if (ch < ' ') {
                        out.append("\\u")
                        out.append(ch.code.toString(16).padStart(4, '0'))
                    } else {
                        out.append(ch)
                    }
                }
            }
        }
        out.append('"')
        return out.toString()
    }
}
