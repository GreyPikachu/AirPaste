package com.example.airpaste

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NsdTargetSelectionTest {

    private val subnet24 = WifiSubnet(localIp = "192.168.31.24", prefixLength = 24)

    @Test
    fun freshMdnsEndpointWinsOverDirectIpInSameSubnet() {
        val selection = LanTargetSelectionPolicy.select(
            discovered = LanEndpoint("192.168.31.9", 57697),
            direct = LanEndpoint("192.168.31.50", 57697),
            wifiActive = true,
            wifiSubnet = subnet24
        )

        assertEquals(LanEndpoint("192.168.31.9", 57697), selection.endpoint)
        assertEquals(LanTargetSource.MDNS, selection.source)
    }

    @Test
    fun directIpIsUsedOnWifiWhenItIsInTheSameSubnet() {
        val direct = LanEndpoint("192.168.31.50", 57697)

        val selection = LanTargetSelectionPolicy.select(
            discovered = null,
            direct = direct,
            wifiActive = true,
            wifiSubnet = subnet24
        )

        assertEquals(direct, selection.endpoint)
        assertEquals(LanTargetSource.DIRECT_IP, selection.source)
    }

    @Test
    fun staleDirectIpIsRejectedOnWifiWhenOutsideSubnet() {
        val selection = LanTargetSelectionPolicy.select(
            discovered = null,
            direct = LanEndpoint("192.168.1.50", 57697),
            wifiActive = true,
            wifiSubnet = subnet24
        )

        assertNull(selection.endpoint)
        assertNull(selection.source)
        assertTrue(selection.rejectionReason!!.contains("outside"))
    }

    @Test
    fun directIpIsRejectedOnWifiWhenLocalSubnetIsUnknown() {
        val selection = LanTargetSelectionPolicy.select(
            discovered = null,
            direct = LanEndpoint("192.168.31.50", 57697),
            wifiActive = true,
            wifiSubnet = null
        )

        assertNull(selection.endpoint)
        assertTrue(selection.rejectionReason!!.contains("unknown"))
    }

    @Test
    fun directIpIsUsedOffWifiWithoutSubnetValidation() {
        val direct = LanEndpoint("10.0.0.42", 57697)

        val selection = LanTargetSelectionPolicy.select(
            discovered = null,
            direct = direct,
            wifiActive = false,
            wifiSubnet = null
        )

        assertEquals(direct, selection.endpoint)
        assertEquals(LanTargetSource.DIRECT_IP, selection.source)
    }

    @Test
    fun invalidEndpointsAreNeverSelected() {
        assertNull(LanEndpoint.of("", 57697))
        assertNull(LanEndpoint.of("192.168.31.50", 0))
        assertNull(LanEndpoint.of("192.168.31.50", 65_536))

        val selection = LanTargetSelectionPolicy.select(
            discovered = LanEndpoint(" ", 57697),
            direct = LanEndpoint("192.168.31.50", 0),
            wifiActive = false,
            wifiSubnet = null
        )

        assertNull(selection.endpoint)
    }

    @Test
    fun ipv4SubnetMatchingHandlesPrefixBoundaries() {
        assertTrue(
            LanTargetSelectionPolicy.isSameIpv4Subnet(
                candidateIp = "192.168.31.50",
                localIp = "192.168.31.24",
                prefixLength = 24
            )
        )
        assertFalse(
            LanTargetSelectionPolicy.isSameIpv4Subnet(
                candidateIp = "192.168.32.50",
                localIp = "192.168.31.24",
                prefixLength = 24
            )
        )
        assertTrue(
            LanTargetSelectionPolicy.isSameIpv4Subnet(
                candidateIp = "192.168.32.50",
                localIp = "192.168.31.24",
                prefixLength = 16
            )
        )
        assertFalse(
            LanTargetSelectionPolicy.isSameIpv4Subnet(
                candidateIp = "192.168.31.25",
                localIp = "192.168.31.24",
                prefixLength = 32
            )
        )
        assertFalse(
            LanTargetSelectionPolicy.isSameIpv4Subnet(
                candidateIp = "mac.local",
                localIp = "192.168.31.24",
                prefixLength = 24
            )
        )
        assertFalse(
            LanTargetSelectionPolicy.isSameIpv4Subnet(
                candidateIp = "192.168.31.50",
                localIp = "192.168.31.24",
                prefixLength = 33
            )
        )
    }

    @Test
    fun lateLossOfOldServiceCannotMatchNewTarget() {
        val newTarget = LanEndpoint("192.168.31.9", 57697)

        val matches = NsdTargetOwnership.lostServiceMatchesActive(
            activeServiceName = "AirPaste Mac",
            activeEndpoint = newTarget,
            lostServiceName = "AirPaste Mac (old)",
            lostEndpoint = LanEndpoint("192.168.31.8", 57697)
        )

        assertFalse(matches)
    }

    @Test
    fun lossOfActiveServiceInstanceMatches() {
        val active = LanEndpoint("192.168.31.9", 57697)

        assertTrue(
            NsdTargetOwnership.lostServiceMatchesActive(
                activeServiceName = "AirPaste Mac",
                activeEndpoint = active,
                lostServiceName = "AirPaste Mac",
                lostEndpoint = null
            )
        )
    }

    @Test
    fun lossWithoutNameMatchesByEndpoint() {
        val active = LanEndpoint("192.168.31.9", 57697)

        assertTrue(
            NsdTargetOwnership.lostServiceMatchesActive(
                activeServiceName = "AirPaste Mac",
                activeEndpoint = active,
                lostServiceName = null,
                lostEndpoint = active
            )
        )
    }

    @Test
    fun sameNameButDifferentResolvedEndpointDoesNotMatch() {
        assertFalse(
            NsdTargetOwnership.lostServiceMatchesActive(
                activeServiceName = "AirPaste Mac",
                activeEndpoint = LanEndpoint("192.168.31.9", 57697),
                lostServiceName = "AirPaste Mac",
                lostEndpoint = LanEndpoint("192.168.31.8", 57697)
            )
        )
    }
}
