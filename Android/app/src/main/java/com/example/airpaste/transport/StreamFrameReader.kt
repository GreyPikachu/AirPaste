package com.example.airpaste.transport

import android.util.Log
import java.io.EOFException
import java.io.InputStream
import java.nio.ByteBuffer
import javax.crypto.SecretKey

/**
 * Потоковый чтец кадров AirWire v3 из сокетов InputStream.
 *
 * Гарантирует корректное чтение без проблемы частичных TCP-пакетов (short reads):
 * 1. Читает ровно 30 байт заголовка.
 * 2. Валидирует версию и размер нагрузки (не более 64 КБ).
 * 3. Читает ровно (plaintextLength + 28) байт зашифрованного тела.
 * 4. Деривирует сессионный ключ через HKDF и расшифровывает с проверкой AAD.
 */
object StreamFrameReader {
    private const val TAG = "StreamFrameReader"

    /**
     * Блокирующее чтение следующего кадра из потока с проверкой целостности.
     *
     * @throws EOFException если поток закрыт удаленной стороной
     * @throws IllegalArgumentException при повреждении заголовка или превышении лимита размера
     */
    fun readNextFrameBlocking(inputStream: InputStream, masterKey: SecretKey): AirWireCodec.DecodedFrame {
        val masterKeyBytes = masterKey.encoded
        require(masterKeyBytes != null && masterKeyBytes.size == 32) {
            "Master key must be a valid 32-byte AES key"
        }

        // 1. Читаем ровно 30 байт заголовка
        val headerBytes = ByteArray(AirWireCodec.HEADER_SIZE)
        readFully(inputStream, headerBytes)

        val header = AirWireCodec.parseHeader(headerBytes)

        // 2. Читаем тело кадра: 12 байт IV + Plaintext + 16 байт GCM Tag
        val bodySize = AirWireCodec.GCM_OVERHEAD + header.plaintextLength
        val bodyBytes = ByteArray(bodySize)
        readFully(inputStream, bodyBytes)

        // 3. Собираем полный кадр для проверки AAD
        val fullRawFrame = ByteBuffer.allocate(AirWireCodec.HEADER_SIZE + bodySize).apply {
            put(headerBytes)
            put(bodyBytes)
        }.array()

        // 4. Деривируем сессионный ключ и расшифровываем
        val sessionKey = AirWireCodec.deriveSessionKey(masterKeyBytes, header.transferId)
        return try {
            AirWireCodec.decodeFrame(sessionKey, fullRawFrame)
        } catch (e: Exception) {
            Log.e(TAG, "Failed to decrypt frame: type=0x${header.frameType.toString(16)}, transfer=${header.transferId}: ${e.message}", e)
            throw e
        }
    }

    /**
     * Читает из потока ровно [buffer.size] байт.
     * Выбрасывает [EOFException], если поток завершился до заполнения буфера.
     */
    fun readFully(inputStream: InputStream, buffer: ByteArray) {
        var totalRead = 0
        val targetSize = buffer.size
        while (totalRead < targetSize) {
            val bytesRead = inputStream.read(buffer, totalRead, targetSize - totalRead)
            if (bytesRead == -1) {
                if (totalRead == 0) {
                    throw EOFException("Stream closed before receiving frame")
                } else {
                    throw EOFException("Incomplete frame: expected $targetSize bytes, got $totalRead bytes")
                }
            }
            totalRead += bytesRead
        }
    }
}
