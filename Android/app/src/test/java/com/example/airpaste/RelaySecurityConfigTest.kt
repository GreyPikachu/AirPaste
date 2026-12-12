package com.example.airpaste

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class RelaySecurityConfigTest {

    @Test
    fun bareHostDefaultsToWss() {
        val result = CustomServerRelay.normalizeRelayUrl("relay.example.com:8765", allowCleartext = false)

        assertEquals("wss://relay.example.com:8765", result.url)
        assertNull(result.error)
    }

    @Test
    fun releaseRejectsRemoteCleartextRelay() {
        val result = CustomServerRelay.normalizeRelayUrl("ws://relay.example.com:8765", allowCleartext = false)

        assertNull(result.url)
        assertNotNull(result.error)
    }

    @Test
    fun releaseRejectsCleartextEvenForLanHosts() {
        val result = CustomServerRelay.normalizeRelayUrl("ws://192.168.1.5:8765", allowCleartext = false)

        assertNull(result.url)
        assertTrue(result.error!!.contains("ws://"))
    }

    @Test
    fun debugAllowsCleartextLanRelay() {
        val result = CustomServerRelay.normalizeRelayUrl("ws://192.168.1.5:8765/", allowCleartext = true)

        assertEquals("ws://192.168.1.5:8765", result.url)
        assertNull(result.error)
    }

    @Test
    fun unsupportedSchemeAndQueryAreRejected() {
        assertNull(CustomServerRelay.normalizeRelayUrl("http://relay.example.com", allowCleartext = true).url)
        assertNull(CustomServerRelay.normalizeRelayUrl("wss://relay.example.com?token=x", allowCleartext = false).url)
    }

    @Test
    fun relayEndpointMustBeConfiguredExplicitly() {
        val result = CustomServerRelay.normalizeRelayUrl("", allowCleartext = true)

        assertNull(result.url)
        assertNotNull(result.error)
        assertTrue(relaySource().contains("const val DEFAULT_SERVER_URL = \"\""))
    }

    @Test
    fun androidReleaseRejectsCleartextAndDebugConfigIsScopedToDebug() {
        val manifest = withoutXmlComments(repoFile("Android/app/src/main/AndroidManifest.xml").readText())
        assertFalse(
            "main manifest must not opt into global cleartext traffic",
            Regex("""usesCleartextTraffic\s*=\s*"true"""").containsMatchIn(manifest)
        )
        assertTrue(
            "main manifest must reference the network security config",
            manifest.contains("""android:networkSecurityConfig="@xml/network_security_config"""")
        )

        val mainConfigFile = repoFile("Android/app/src/main/res/xml/network_security_config.xml")
        val mainConfig = withoutXmlComments(mainConfigFile.readText())
        assertTrue(mainConfig.contains("""cleartextTrafficPermitted="false""""))

        val debugConfigFile = repoFile("Android/app/src/debug/res/xml/network_security_config.xml")
        val debugConfig = withoutXmlComments(debugConfigFile.readText())
        assertTrue(debugConfig.contains("""cleartextTrafficPermitted="true""""))
        assertTrue(
            "cleartext override must live in the debug source set",
            debugConfigFile.path.replace('\\', '/').contains("/src/debug/")
        )
    }

    @Test
    fun productionDefaultsContainNoPublicRelayOrMachineSpecificPath() {
        val androidRelay = relaySource()
        assertFalse(androidRelay.contains("45.91.248.78"))

        val macRelay = repoFile("macOS/AirPaste/CustomServerRelay.swift").readText()
        assertFalse(macRelay.contains("45.91.248.78"))

        val macSettings = repoFile("macOS/AirPaste/SettingsViewModel.swift").readText()
        assertFalse(macSettings.contains("45.91.248.78"))

        val cloudRelay = repoFile("macOS/AirPaste/CloudRelayManager.swift").readText()
        assertFalse(cloudRelay.contains("/Users/test"))

        val infoPlist = repoFile("macOS/AirPaste/Info.plist").readText()
        assertFalse(infoPlist.contains("NSAllowsArbitraryLoads"))
        assertTrue(infoPlist.contains("NSAllowsLocalNetworking"))
    }

    private fun relaySource(): String =
        repoFile("Android/app/src/main/java/com/example/airpaste/CustomServerRelay.kt").readText()

    private fun withoutXmlComments(text: String): String =
        text.replace(Regex("<!--.*?-->", RegexOption.DOT_MATCHES_ALL), "")

    private fun repoFile(relativePath: String): File {
        var directory: File? = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (directory != null) {
            val candidate = File(directory, relativePath)
            if (candidate.isFile) return candidate
            directory = directory.parentFile
        }
        throw AssertionError("Could not locate $relativePath from ${System.getProperty("user.dir")}")
    }
}
