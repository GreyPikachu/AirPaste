# Модуль 04 (устаревшее имя файла): WebRTC остаётся legacy-fallback, Iroh — backlog

> **Фактическое состояние на 2026-12-12:**
> * WebRTC **не удалён**. В коде остаются `WebRTCSignalingClient.kt` на Android и
>   `WebRTCManager.swift`/`LiveKitWebRTC` на macOS как legacy P2P fallback.
> * Переход на [Iroh QUIC P2P (`n0-computer/iroh-ffi`)](https://github.com/n0-computer/iroh-ffi)
>   — **backlog, не реализовано (TASK-042)**. Iroh не участвует в текущих
>   транспортных потоках.
> * Спецификация Iroh для будущей реализации находится в
>   [`04_IROH_QUIC_P2P_STREAMING.md`](04_IROH_QUIC_P2P_STREAMING.md).
> * WebRTC, как и любой legacy-канал, должен применять общий safe-filename
>   helper и не считаться SHA-256-verified (см. TASK-074/056).
