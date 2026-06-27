package com.example.airpaste

import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.util.Log

/**
 * Quick Settings Tile for AirPaste.
 *
 * Allows the user to quickly toggle the Sentinel monitoring service
 * from the notification shade without opening the app.
 *
 * States:
 * - ACTIVE: Sentinel is monitoring clipboard and media
 * - INACTIVE: Sentinel is paused (useful when copying sensitive data)
 */
class SentinelTileService : TileService() {

    companion object {
        private const val TAG = "SentinelTile"
        
        /** Broadcast action to toggle the service */
        const val ACTION_TOGGLE = "com.example.airpaste.TOGGLE_SERVICE"
        
        /** Shared preference key for service enabled state */
        private const val PREFS_NAME = "airpaste_prefs"
        private const val KEY_SERVICE_ENABLED = "service_enabled"
    }

    override fun onStartListening() {
        super.onStartListening()
        updateTileState()
    }

    override fun onClick() {
        super.onClick()
        val isCurrentlyEnabled = isServiceEnabled()
        val newState = !isCurrentlyEnabled
        
        setServiceEnabled(newState)
        
        if (newState) {
            Log.i(TAG, "Starting Sentinel service via Quick Settings")
            val serviceIntent = Intent(this, SentinelService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(serviceIntent)
            } else {
                startService(serviceIntent)
            }
        } else {
            Log.i(TAG, "Stopping Sentinel service via Quick Settings")
            val serviceIntent = Intent(this, SentinelService::class.java)
            stopService(serviceIntent)
        }
        
        updateTileState()
    }

    private fun updateTileState() {
        val tile = qsTile ?: return
        val isEnabled = isServiceEnabled()
        
        tile.state = if (isEnabled) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        tile.label = "AirPaste"
        tile.subtitle = if (isEnabled) "Syncing" else "Paused"
        
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            tile.stateDescription = if (isEnabled) "AirPaste is actively syncing clipboard" 
                                    else "AirPaste sync is paused"
        }
        
        tile.updateTile()
    }

    private fun isServiceEnabled(): Boolean {
        val prefs = getSharedPreferences(PREFS_NAME, MODE_PRIVATE)
        return prefs.getBoolean(KEY_SERVICE_ENABLED, true) // Default: enabled
    }

    private fun setServiceEnabled(enabled: Boolean) {
        val prefs = getSharedPreferences(PREFS_NAME, MODE_PRIVATE)
        prefs.edit().putBoolean(KEY_SERVICE_ENABLED, enabled).apply()
    }
}
