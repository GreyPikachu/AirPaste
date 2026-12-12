# Модуль 01: Бинарный кодек AirWire v3, AAD-аутентификация, HKDF и потоковый конечный автомат (TCP Stream Framing FSM)

> **Статус на 2026-12-12.** Кодек, 30-байтный заголовок, AAD, HKDF и чанки
> 64 КБ реализованы в `AirWireCodec.kt` / `StreamFrameParser.swift`. Контракт
> `FILE_EOF 0x07`, канонический `FILE_META` с `sha256` и `ACK_FINAL` с end-offset
> **ещё не реализованы в текущем коде** (TASK-052/053/055/056). Ниже описаны
> обязательные контрактные semantics; расхождения с текущим кодом отмечены явно.

> **Инструкция для Планировщика и Разработчика:**
> * **Когда обращаться к этому файлу:** при реализации шифрования/дешифрования фреймов, формировании 30-байтного заголовка с абсолютным байтовым смещением `ByteOffset`, выводе сессионных подключей через HKDF-SHA256 и потоковом разборе байтов в сокетах (`PersistentLanSession.kt` и `StreamFrameParser.swift`).
> * **Какие Agent Skills активировать:**
>   * `swift-concurrency-pro` (локально в `.agents/skills/swift-concurrency-pro`).
>   * `claude-android-ninja` (локально в `.agents/skills/claude-android-ninja`).

---

## 1. Спецификация 30-байтного бинарного заголовка кадра AirWire v3

Для исключения рассинхронизации смещений между LAN TCP и relay заголовок кадра
содержит абсолютное 64-битное смещение `ByteOffset`. Iroh/QUIC — backlog и в
текущих транспортах не участвует.

```text
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|Version| Flags |  Frame Type   |                               |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+                               +
|                                                               |
+                   Transfer UUID (16 Bytes)                    +
|                                                               |
+                               +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                               |                               |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+                               +
|                  ByteOffset (UInt64 BE, 8 Bytes)              |
+                               +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                               | PlaintextLen (UInt32 BE, 4 B) |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|            Encrypted Payload + GCM Tag (PlaintextLen + 28 B)  |
|            [IV: 12 B] + [Ciphertext: PlaintextLen B] + [Tag: 16 B] |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

### Поля заголовка (ровно 30 байт):
1. **`Version & Flags` (1 байт, смещение 0):** старшие 4 бита — версия, по
   контракту `0x3`; младшие 4 бита — флаги. Бит 0 — `FLAG_URGENT`, бит 1 —
   `FLAG_FINAL_CHUNK`. Текущий код исторически отправляет `0x22`/`0x23` и
   принимает их наравне с `0x3X`; это переходная совместимость, не новый контракт.
2. **`Frame Type` (1 байт, смещение 1):**
   * `0x01` — `TYPE_PAIR_HANDSHAKE` (pairing/control text)
   * `0x02` — `TYPE_CLIPBOARD_TEXT` (UTF-8 текст буфера обмена)
   * `0x03` — `TYPE_MEDIA_IMAGE` (сжатое изображение/превью)
   * `0x04` — `TYPE_MEDIA_SCREENSHOT` (скриншот)
   * `0x05` — `TYPE_FILE_META` (канонический JSON: имя, общий размер,
     опциональный SHA-256)
   * `0x06` — `TYPE_FILE_CHUNK` (бинарный чанк данных файла, ровно 64 КБ)
   * `0x07` — `TYPE_FILE_EOF` (терминальный кадр: итоговый размер + SHA-256)
   * `0xFD` — `TYPE_ACK_FINAL` (терминальный результат; `byteOffset` = итоговый
     размер файла, `payload[0]` = 0x01 успех / 0x00 ошибка)
   * `0xFE` — `TYPE_ACK` (подтверждение непрерывно записанных байтов)
   * `0xFF` — `TYPE_NACK_RESUME` (запрос докачки с первого пропущенного байта)
3. **`Transfer UUID` (16 байт, смещения 2..17):** Уникальный идентификатор файла или транзакции.
4. **`ByteOffset` (8 байт, смещения 18..25):** Для `0x06` — абсолютное смещение
   первого байта чанка. Для `0xFE` — end offset непрерывно записанных байтов.
   Для `0xFF` — первый missing byte. Для `0xFD` — **итоговый размер файла**, а не
   начало последнего чанка.
5. **`PlaintextLen` (4 байта, смещения 26..29):** Длина расшифрованной полезной нагрузки (`UInt32 BE`, макс. 65 536 байт).

### 1.1. `FILE_META` / `FILE_EOF` / commit (контракт)

`FILE_META` v1 — канонический UTF-8 JSON без дубликатов ключей:

```json
{"v":1,"name":"Кириллица — файл (1).m4a","size":123456789,"sha256":null}
```

`sha256` опционален в META; если присутствует — lowercase 64-hex. После
последнего data-чанка sender обязан отправить `0x07 FILE_EOF`:

```json
{"v":1,"size":123456789,"sha256":"<64 lowercase hex chars>"}
```

Receiver не коммитит файл по одному `FLAG_FINAL_CHUNK`. Commit требует:
`contiguousBytesWritten == meta.size == eof.size`, совпадения потокового SHA-256
с `eof.sha256`, успешного rename staging и collision-safe имени без перезаписи.

**Текущее состояние:** Android отправляет `{"name":...,"size":...}` без `v` и
`sha256`, `0x07` не отправляет; macOS не имеет ветки `0x07` и проверяет SHA-256
только при наличии `sha256` в META. Поэтому текущие файловые передачи нельзя
называть SHA-256-verified. Исправление: TASK-055 (sender), TASK-056 (receiver),
TASK-052 (ACK_FINAL end offset), TASK-053 (Android terminal ACK).

---

## 2. Криптографическая изоляция: HKDF-SHA256 (RFC 5869)

Для исключения коллизий 96-битных случайных Nonce AES-GCM при передаче больших объемов данных каждый файл шифруется на уникальном эфемерном ключе, выведенном из мастер-ключа сопряжения:
$$\text{SessionKey} = \text{HKDF-SHA256}(\text{MasterKey}, \text{salt} = \text{TransferUUID}, \text{info} = \text{"airwire-v3-transfer"})$$

### Реализация HKDF на Kotlin (Android):
```kotlin
package com.example.airpaste.crypto

import java.nio.ByteBuffer
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

object AirWireHkdf {
    fun deriveSessionKey(masterKey: ByteArray, transferId: UUID): ByteArray {
        val salt = ByteBuffer.allocate(16).apply {
            putLong(transferId.mostSignificantBits)
            putLong(transferId.leastSignificantBits)
        }.array()
        val info = "airwire-v3-transfer".toByteArray(Charsets.UTF_8)
        
        // HKDF-Extract
        val macExtract = Mac.getInstance("HmacSHA256")
        macExtract.init(SecretKeySpec(salt, "HmacSHA256"))
        val prk = macExtract.doFinal(masterKey)
        
        // HKDF-Expand (32 байта для AES-256)
        val macExpand = Mac.getInstance("HmacSHA256")
        macExpand.init(SecretKeySpec(prk, "HmacSHA256"))
        macExpand.update(info)
        macExpand.update(0x01.toByte())
        return macExpand.doFinal().copyOf(32)
    }
}
```

### Реализация HKDF на Swift (macOS):
```swift
import Foundation
import CryptoKit

enum AirWireHkdf {
    static func deriveSessionKey(masterKey: SymmetricKey, transferId: UUID) -> SymmetricKey {
        var salt = Data(capacity: 16)
        withUnsafeBytes(of: transferId.uuid) { salt.append(contentsOf: $0) }
        let info = Data("airwire-v3-transfer".utf8)
        
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: salt,
            info: info,
            outputByteCount: 32
        )
        return derived
    }
}
```

---

## 3. Полный бинарный кодек кадра с AAD на Kotlin (`AirWireCodec.kt`)

```kotlin
package com.example.airpaste.crypto

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.SecureRandom
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

object AirWireCodec {
    const val HEADER_SIZE = 30
    const val GCM_IV_SIZE = 12
    const val GCM_TAG_SIZE = 16
    const val GCM_OVERHEAD = GCM_IV_SIZE + GCM_TAG_SIZE // 28 байт
    const val STANDARD_CHUNK_SIZE = 64 * 1024 // 65 536 байт

    data class FrameHeader(
        val isUrgent: Boolean,
        val frameType: Byte,
        val transferId: UUID,
        val byteOffset: Long,
        val plaintextLength: Int
    )

    fun encodeFrame(
        sessionKey: ByteArray,
        frameType: Byte,
        transferId: UUID,
        byteOffset: Long,
        payload: ByteArray,
        isUrgent: Boolean = false
    ): ByteArray {
        val header = ByteArray(HEADER_SIZE)
        val buf = ByteBuffer.wrap(header).order(ByteOrder.BIG_ENDIAN)
        buf.put(if (isUrgent) 0x23.toByte() else 0x22.toByte())
        buf.put(frameType)
        buf.putLong(transferId.mostSignificantBits)
        buf.putLong(transferId.leastSignificantBits)
        buf.putLong(byteOffset)
        buf.putInt(payload.size)

        val iv = ByteArray(GCM_IV_SIZE).also { SecureRandom().nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(sessionKey, "AES"), GCMParameterSpec(128, iv))
        cipher.updateAAD(header)
        val encryptedPayload = cipher.doFinal(payload)

        return ByteBuffer.allocate(HEADER_SIZE + GCM_IV_SIZE + encryptedPayload.size)
            .put(header)
            .put(iv)
            .put(encryptedPayload)
            .array()
    }

    fun parseHeader(rawHeader: ByteArray): FrameHeader {
        require(rawHeader.size >= HEADER_SIZE) { "Header size must be at least 30 bytes" }
        val buf = ByteBuffer.wrap(rawHeader).order(ByteOrder.BIG_ENDIAN)
        val magic = buf.get()
        require((magic.toInt() and 0xFE) == 0x22) { "Invalid AirWire magic: $magic" }
        val isUrgent = (magic.toInt() and 0x01) == 0x01
        val frameType = buf.get()
        val transferId = UUID(buf.long, buf.long)
        val byteOffset = buf.long
        val plaintextLen = buf.int
        require(byteOffset >= 0) { "Negative byteOffset: $byteOffset" }
        require(plaintextLen in 0..STANDARD_CHUNK_SIZE) { "Plaintext length $plaintextLen exceeds $STANDARD_CHUNK_SIZE" }

        return FrameHeader(isUrgent, frameType, transferId, byteOffset, plaintextLen)
    }

    fun decodeFrame(sessionKey: ByteArray, rawFrame: ByteArray): Pair<FrameHeader, ByteArray> {
        val header = parseHeader(rawFrame.copyOfRange(0, HEADER_SIZE))
        val expectedTotal = HEADER_SIZE + GCM_OVERHEAD + header.plaintextLength
        require(rawFrame.size == expectedTotal) { "Frame size mismatch: expected $expectedTotal, got ${rawFrame.size}" }

        val iv = rawFrame.copyOfRange(HEADER_SIZE, HEADER_SIZE + GCM_IV_SIZE)
        val ciphertextWithTag = rawFrame.copyOfRange(HEADER_SIZE + GCM_IV_SIZE, rawFrame.size)

        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(sessionKey, "AES"), GCMParameterSpec(128, iv))
        cipher.updateAAD(rawFrame.copyOfRange(0, HEADER_SIZE))
        val plaintext = cipher.doFinal(ciphertextWithTag)

        return Pair(header, plaintext)
    }
}
```

---

## 4. Потоковый конечный автомат парсера на macOS (`StreamFrameParser.swift`)

В потоковом сокете TCP байты приходят произвольными фрагментами. `StreamFrameParser` изолирован внутри соединения и гарантированно сбрасывает аккумулятор при ошибках:

```swift
import Foundation
import CryptoKit

public struct AirWireHeader: Sendable {
    public let isUrgent: Bool
    public let frameType: UInt8
    public let transferId: UUID
    public let byteOffset: UInt64
    public let plaintextLength: UInt32
    public var totalFrameLength: Int {
        30 + 12 + Int(plaintextLength) + 16 // 30B Header + 12B IV + Plaintext + 16B Tag
    }
}

public final class StreamFrameParser: @unchecked Sendable {
    private enum State {
        case waitingHeader
        case waitingPayload(AirWireHeader)
    }

    public static let headerSize = 30
    private var state: State = .waitingHeader
    private var accumulator = Data()

    public init() {}

    /// Сбрасывает состояние парсера при разрыве соединения или сетевых сбоях.
    public func reset() {
        accumulator.removeAll()
        state = .waitingHeader
    }

    /// Скармливает входящие TCP-байты конечному автомату.
    public func feed(
        _ incomingBytes: Data,
        onFrameParsed: (AirWireHeader, Data) -> Void,
        onError: (Error) -> Void
    ) {
        accumulator.append(incomingBytes)

        while true {
            switch state {
            case .waitingHeader:
                guard accumulator.count >= Self.headerSize else { return }
                let headerBytes = accumulator.prefix(Self.headerSize)
                do {
                    let header = try parseHeader(Data(headerBytes))
                    state = .waitingPayload(header)
                } catch {
                    reset() // Очищаем отравленный аккумулятор при мусорном заголовке
                    onError(error)
                    return
                }

            case .waitingPayload(let header):
                guard accumulator.count >= header.totalFrameLength else { return }
                let fullFrame = accumulator.prefix(header.totalFrameLength)
                accumulator.removeFirst(header.totalFrameLength)
                state = .waitingHeader
                onFrameParsed(header, Data(fullFrame))
            }
        }
    }

    public static func parseHeader(_ bytes: Data) throws -> AirWireHeader {
        guard bytes.count >= headerSize else { throw NSError(domain: "AirWire", code: 1, userInfo: [NSLocalizedDescriptionKey: "Short header"]) }
        let magic = bytes[0]
        guard (magic & 0xFE) == 0x22 else { throw NSError(domain: "AirWire", code: 2, userInfo: [NSLocalizedDescriptionKey: "Bad magic: \(magic)"]) }
        let isUrgent = (magic & 0x01) == 0x01
        let frameType = bytes[1]

        let uuidBytes = bytes.subdata(in: 2..<18)
        let transferId = uuidBytes.withUnsafeBytes { $0.load(as: uuid_t.self) }
        let uuid = UUID(uuid: transferId)

        let offset = bytes.subdata(in: 18..<26).withUnsafeBytes { $0.load(as: UInt64.self).bigEndian }
        let plainLen = bytes.subdata(in: 26..<30).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }

        guard plainLen <= 65536 else { throw NSError(domain: "AirWire", code: 3, userInfo: [NSLocalizedDescriptionKey: "Payload too large: \(plainLen)"]) }

        return AirWireHeader(isUrgent: isUrgent, frameType: frameType, transferId: uuid, byteOffset: offset, plaintextLength: plainLen)
    }

    public static func decodeSingleFrame(_ rawFrame: Data, using sessionKey: SymmetricKey) throws -> (header: AirWireHeader, payload: Data) {
        guard rawFrame.count >= headerSize + 28 else {
            throw NSError(domain: "AirWire", code: 4, userInfo: [NSLocalizedDescriptionKey: "Frame too short"])
        }
        let headerData = rawFrame.prefix(headerSize)
        let header = try parseHeader(headerData)

        let ivData = rawFrame.subdata(in: headerSize..<headerSize + 12)
        let cipherAndTag = rawFrame.suffix(from: headerSize + 12)

        let nonce = try AES.GCM.Nonce(data: ivData)
        let tag = cipherAndTag.suffix(16)
        let ciphertext = cipherAndTag.dropLast(16)

        let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: Data(ciphertext), tag: Data(tag))
        let decrypted = try AES.GCM.open(sealedBox, using: sessionKey, authenticating: Data(headerData))

        return (header, decrypted)
    }
}
```
