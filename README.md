# AirPaste

AirPaste is a cross-platform tool for seamless clipboard synchronization between Android and macOS, operating as an invisible assistant.

## Project Structure
- **Android**: The Android client (Sentinel) built with Kotlin and Jetpack Compose.
- **macOS**: The macOS client built with Swift and SwiftUI.

## Features
- Background clipboard monitoring (text and images).
- Local Network Discovery (mDNS).
- E2EE (End-to-End Encryption) with AES-256-GCM.
- Cloud Relay fallback via Firebase.
- WebRTC P2P direct transfer.
