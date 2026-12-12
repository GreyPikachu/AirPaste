#!/usr/bin/env python3
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

passed = 0
failed = 0


def check(name: str, condition: bool, detail: str) -> None:
    global passed, failed
    if condition:
        passed += 1
        print(f"PASS  {name}")
    else:
        failed += 1
        print(f"FAIL  {name}\n      {detail}")


def read(rel: str) -> str:
    return (ROOT / rel).read_text(encoding="utf-8")


def without_xml_comments(text: str) -> str:
    return re.sub(r"<!--.*?-->", "", text, flags=re.DOTALL)


def git_show(commit: str, path: str) -> str:
    try:
        return subprocess.check_output(
            ["git", "-C", str(ROOT), "show", f"{commit}:{path}"],
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except subprocess.CalledProcessError:
        return ""


outbox = read("Android/app/src/main/java/com/example/airpaste/transport/ResumableOutboxEngine.kt")
codec = read("Android/app/src/main/java/com/example/airpaste/transport/AirWireCodec.kt")
streaming_reader = read("Android/app/src/main/java/com/example/airpaste/transport/StreamingFileReader.kt")
network = read("macOS/AirPaste/NetworkService.swift")
parser = read("macOS/AirPaste/StreamFrameParser.swift")
tracker = read("macOS/AirPaste/FileTransferResumeTracker.swift")
receiver_actor = read("macOS/AirPaste/AirWireReceiverActor.swift")
ctor = read("Android/app/src/main/java/com/example/airpaste/CryptoManager.kt")
manifest = read("Android/app/src/main/AndroidManifest.xml")
mac_security = read("macOS/AirPaste/SecurityManager.swift")
settings = read("macOS/AirPaste/SettingsView.swift")
relay = read("server/relay.go")
service = read("server/airpaste-relay.service")
android_relay = read("Android/app/src/main/java/com/example/airpaste/CustomServerRelay.kt")
mac_relay = read("macOS/AirPaste/CustomServerRelay.swift")
sentinel = read("Android/app/src/main/java/com/example/airpaste/SentinelService.kt")
media_sentinel = read("Android/app/src/main/java/com/example/airpaste/MediaSentinel.kt")
network_client = read("Android/app/src/main/java/com/example/airpaste/NetworkClient.kt")
legacy_file_manager = read("macOS/AirPaste/FileTransferManager.swift")
webrtc_manager = read("macOS/AirPaste/WebRTCManager.swift")


def function_slice(text: str, start_marker: str, end_marker: str) -> str:
    start = text.find(start_marker)
    if start < 0:
        return ""
    end = text.find(end_marker, start + len(start_marker))
    return text[start:] if end < 0 else text[start:end]


meta_block = function_slice(outbox, "private suspend fun executeFileStreaming", "// 2.")
meta_line = next((line for line in meta_block.splitlines() if "metaJson" in line), "")
uses_json_serializer = any(
    marker in meta_block
    for marker in (
        "JSONObject",
        "buildJsonObject",
        "Json.encodeToString",
        "kotlinx.serialization",
    )
)
quoted_name = 'a"b.m4a'
check(
    "FILE_META carries and escapes SHA-256",
    bool(meta_block)
    and "sha256" in meta_block.lower()
    and uses_json_serializer
    and '"name":"${task.fileName}"' not in outbox,
    f"metadata is raw string interpolation without sha256/JSON escaping; filename {quoted_name!r} breaks the frame: {meta_line.strip()}",
)

check(
    "Sender emits FILE_EOF (0x07) with a streaming SHA-256",
    (
        "TYPE_FILE_EOF" in codec
        or re.search(r"\b0x07\b", codec) is not None
        or "FILE_EOF" in codec
    )
    and (
        "TYPE_FILE_EOF" in outbox
        or re.search(r"\b0x07\b", outbox) is not None
        or "FILE_EOF" in outbox
    )
    and (
        "sha256" in outbox.lower()
        or "getFinalDigestHex" in outbox
        or "StreamingFileReader" in outbox
    )
    and (
        "getFinalDigestHex" in streaming_reader
        or "MessageDigest" in streaming_reader
    ),
    "ResumableOutboxEngine sends only FILE_META (name,size) and FILE_CHUNK; it never hashes the stream nor emits 0x07 FILE_EOF{size,sha256}",
)

check(
    "Receiver verifies FILE_EOF SHA-256 before commit",
    (
        "typeFileEof" in parser
        or re.search(r"\b0x07\b", parser) is not None
    )
    and (
        "typeFileEof" in receiver_actor
        or re.search(r"\b0x07\b", receiver_actor) is not None
    )
    and re.search(r"eof", tracker, re.IGNORECASE) is not None,
    "StreamFrameParser/AirWireReceiverActor have no FILE_EOF (0x07) type and FileTransferResumeTracker commits from META/FLAG_FINAL_CHUNK without an EOF digest",
)

check(
    "AirWire detection buffers at least a full 30-byte header",
    "minimumIncompleteLength: StreamFrameParser.headerSize" in network,
    "NetworkService classifies legacy vs AirWire from a receive that can return only 1 byte; a fragmented first TCP segment is misclassified",
)

check(
    "Receiver rejects '/' as a destination basename",
    "SafeFilename.sanitize(name, transferId: transferId)" in tracker
    and "SafeFilename.destination(for: fileName, in: saveDirectory)" in tracker,
    "FileTransferResumeTracker must route metadata through SafeFilename.sanitize and containment before creating a destination",
)

check(
    "Android master key uses EncryptedSharedPreferences/Keystore",
    any(
        marker in ctor
        for marker in (
            "import androidx.security.crypto.EncryptedSharedPreferences",
            "EncryptedSharedPreferences.create(",
            "KeyGenParameterSpec.Builder(",
            "AndroidKeyStore",
        )
    ),
    "CryptoManager stores the AES master key as base64 in a plain MODE_PRIVATE SharedPreferences file",
)

check(
    "Android backup excludes pairing material",
    'android:allowBackup="false"' in manifest
    or re.search(
        r'<exclude[^>]+sharedpref',
        without_xml_comments(read("Android/app/src/main/res/xml/backup_rules.xml")),
    )
    is not None,
    "allowBackup=true and backup/data-extraction rules contain no sharedpref exclusion",
)

check(
    "Android backup rules explicitly exclude airpaste_crypto and relay token",
    'android:allowBackup="false"' in manifest
    or (
        re.search(
            r'<exclude[^>]+path="airpaste_crypto(?:\.xml)?"',
            without_xml_comments(read("Android/app/src/main/res/xml/backup_rules.xml")),
        )
        is not None
        and re.search(
            r'<exclude[^>]+path="airpaste_prefs(?:\.xml)?"',
            without_xml_comments(read("Android/app/src/main/res/xml/backup_rules.xml")),
        )
        is not None
    ),
    "backup rules are still the empty sample; the AES master key (airpaste_crypto) and relay token (airpaste_prefs) are eligible for cloud backup",
)

check(
    "macOS master key uses Keychain",
    "SecItemAdd" in mac_security or "kSecClassGenericPassword" in mac_security,
    "SecurityManager persists AirPasteSharedKey as plain base64 in UserDefaults",
)

check(
    "Recommended Firestore rules are authenticated",
    "allow read, write: if true" not in settings,
    "SettingsView ships an allow-all rule for /airpaste/{roomId}, enabling arbitrary reads/writes and quota burn",
)

check(
    "Relay service starts with an auth token",
    re.search(r"ExecStart=.*-token\s+\S+", service) is not None,
    "systemd unit launches the public relay without -token; Hub treats an empty token as open access",
)

check(
    "Relay rejects wildcard browser origins",
    'OriginPatterns:  []string{"*"}' not in relay,
    "Go relay explicitly accepts every Origin; an empty token makes it a public cross-site relay",
)

check(
    "Production default relay is not a cleartext public IPv4",
    "ws://45.91.248.78:8765" not in android_relay and "ws://45.91.248.78:8765" not in mac_relay,
    "Both clients default to the same cleartext ws:// public IP",
)

check(
    "Platform-wide cleartext HTTP is disabled",
    'android:usesCleartextTraffic="true"' not in manifest
    and '"NSAllowsArbitraryLoads" => true' not in read("macOS/AirPaste/Info.plist"),
    "Android allows cleartext traffic globally and macOS ATS permits arbitrary loads",
)

check(
    "Logcat clipboard fallback is not active after TASK-046",
    "LogcatWatcher(" not in sentinel and "setupLogcatWatcher()" not in sentinel,
    "TASK-046 records LogcatWatcher as removed, but SentinelService still starts it and the UI still requires READ_LOGS",
)

history_clean = (
    "AIza" not in git_show("79f1f05", "macOS/AirPaste/GoogleService-Info.plist")
    and "AIza" not in git_show("79f1f05", "Android/app/google-services.json")
)
if history_clean:
    check("No Firebase keys remain in git history", True, "")
else:
    print(
        "WARN  Firebase API keys remain in Git history; "
        "rotation + user-approved git filter-repo is required (see .memory_bank/runbooks/)"
    )

check(
    "No machine-specific absolute source path in app code",
    "/Users/test/LittleProjects/AirPaste" not in read("macOS/AirPaste/CloudRelayManager.swift"),
    "CloudRelayManager contains a hard-coded developer path as local_secrets.json fallback",
)

check(
    "Media read/compression runs off the main looper",
    "withContext(Dispatchers.IO)" in sentinel
    or "scope.launch(Dispatchers.IO)" in sentinel
    or "Dispatchers.IO" in media_sentinel,
    "MediaSentinel uses Handler(Looper.getMainLooper()) and calls sendMedia(), which synchronously reads 50 MB or compresses WebP on the UI thread",
)

media_dispatch = function_slice(sentinel, "private fun setupMediaMonitoring", "private fun setupDirectClipboardMonitoring")
send_media_body = function_slice(sentinel, "private fun sendMedia", "private fun dispatchMediaFallback")
check(
    "Media callback is dispatched off the Android main looper",
    "Dispatchers.IO" in media_dispatch
    or "Dispatchers.IO" in send_media_body
    or "Looper.getMainLooper()" not in media_sentinel,
    "MediaSentinel delivers onChange on the main looper and setupMediaMonitoring calls sendMedia() inline; no IO dispatcher wraps the read/decode/compress path",
)

check(
    "Legacy file fallback is encrypted",
    "cryptoManager" in network_client[network_client.find("fun sendFileStream"):network_client.find("fun sendFileStream") + 2500]
    and "encrypt" in network_client[network_client.find("fun sendFileStream"):network_client.find("fun sendFileStream") + 2500],
    "NetworkClient.sendFileStream writes TYPE_FILE and raw bytes directly, violating the E2EE promise when AirWire falls back",
)

check(
    "Legacy and WebRTC receivers sanitize filenames",
    "lastPathComponent" in legacy_file_manager[legacy_file_manager.find("func startTransfer"):legacy_file_manager.find("func startTransfer") + 800]
    and "lastPathComponent" in webrtc_manager[webrtc_manager.find("private func handleMetadata"):webrtc_manager.find("private func handleMetadata") + 1800],
    "FileTransferManager and WebRTCManager append the remote filename directly to saveDirectory",
)

print(f"\nStatic contract summary: {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
