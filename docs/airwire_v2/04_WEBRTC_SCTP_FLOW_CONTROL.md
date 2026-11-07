# Модуль 04 (Устаревшее имя файла — заменено на `04_IROH_QUIC_P2P_STREAMING.md`): Прямой P2P QUIC-стриминг через Iroh (`iroh-ffi`)

> **ВАЖНОЕ ПРИМЕЧАНИЕ АРХИТЕКТОРА (AirWire v3):**
> По результатам Red-Team аудита стек WebRTC DataChannel был **полностью заменён на [Iroh QUIC P2P (`n0-computer/iroh-ffi`)](https://github.com/n0-computer/iroh-ffi)**, так как WebRTC без платного TURN-сервера не пробивает соединение между мобильным CGNAT (4G/5G) и домашним роутером (Symmetric NAT) в 95% случаев.
> 
> Полная спецификация и готовый к копированию код для Kotlin (`IrohP2PTransport.kt`) и Swift (`IrohNodeManager.swift`) находятся в файле:
> * **[04_IROH_QUIC_P2P_STREAMING.md](file:///Users/test/LittleProjects/AirPaste/docs/airwire_v2/04_IROH_QUIC_P2P_STREAMING.md)**
