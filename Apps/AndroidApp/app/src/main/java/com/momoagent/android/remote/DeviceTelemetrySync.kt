package com.momoagent.android.remote

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.os.StatFs
import com.momoagent.android.R
import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AgentHttpException
import com.momoagent.android.data.DeviceTelemetrySnapshot
import java.io.IOException
import java.util.TimeZone
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

data class DeviceTelemetryState(
    val enabled: Boolean = true,
    val syncing: Boolean = false,
    val lastSyncedAtMs: Long = 0L,
    val lastError: String? = null,
)

/**
 * Mirrors iOS `PhoneDeviceTelemetrySync` (`POST /context/v1/device-telemetry`),
 * sharing Android battery, low-power, thermal, free-storage, and active audio route
 * state with the paired Mac.
 */
class DeviceTelemetrySync(
    private val context: Context,
    private val api: AgentApi,
    private val scope: CoroutineScope,
    private val connectionProvider: () -> AgentConnection,
    private val credential: String,
    private val deviceID: String,
    initialEnabled: Boolean,
    private val onPersistEnabled: (Boolean) -> Unit,
) {
    private val _state = MutableStateFlow(DeviceTelemetryState(enabled = initialEnabled))
    val state: StateFlow<DeviceTelemetryState> = _state
    private val publisher = TelemetryPublisher(deviceID, ::readPhoneTelemetry) {
        api.syncDeviceTelemetry(connectionProvider(), credential, it)
    }
    private val syncLock = Mutex()

    fun setEnabled(enabled: Boolean) {
        onPersistEnabled(enabled)
        _state.update { it.copy(enabled = enabled, lastError = null) }
        syncNow(force = true)
    }

    fun syncIfDue(minimumIntervalMs: Long = 180_000L) {
        val now = System.currentTimeMillis()
        val current = state.value
        if (current.syncing || (!current.enabled && current.lastError == null)) return
        if (current.lastError == null && now - current.lastSyncedAtMs < minimumIntervalMs) return
        syncNow(force = !current.enabled)
    }

    fun syncNow(force: Boolean = true) {
        scope.launch {
            syncLock.withLock {
                if (!force && !state.value.enabled) return@withLock
                _state.update { it.copy(syncing = true, lastError = null) }
                try {
                    withContext(Dispatchers.IO) { publisher.publish { state.value.enabled } }
                    _state.update { it.copy(lastSyncedAtMs = System.currentTimeMillis()) }
                } catch (_: AgentHttpException) {
                    failed(R.string.task_hint_failed)
                } catch (_: IOException) {
                    failed(R.string.connect_unavailable)
                } catch (_: IllegalArgumentException) {
                    failed(R.string.task_hint_failed)
                } catch (_: SecurityException) {
                    failed(R.string.task_hint_failed)
                } finally {
                    _state.update { it.copy(syncing = false) }
                }
            }
        }
    }

    private fun failed(message: Int) {
        _state.update { it.copy(lastError = context.getString(message)) }
    }

    private fun readPhoneTelemetry(): DeviceTelemetrySnapshot.PhoneTelemetry {
        val appCtx = context.applicationContext
        val batteryIntent = appCtx.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = batteryIntent?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = batteryIntent?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val batteryLevel = if (level >= 0 && scale > 0) level.toDouble() / scale.toDouble() else null
        val status = batteryIntent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val batteryState = when (status) {
            BatteryManager.BATTERY_STATUS_CHARGING -> "charging"
            BatteryManager.BATTERY_STATUS_FULL -> "full"
            BatteryManager.BATTERY_STATUS_DISCHARGING, BatteryManager.BATTERY_STATUS_NOT_CHARGING -> "unplugged"
            else -> "unknown"
        }

        val pm = appCtx.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val lowPower = pm?.isPowerSaveMode == true
        val thermalState = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && pm != null) {
            when (pm.currentThermalStatus) {
                PowerManager.THERMAL_STATUS_NONE -> 0
                PowerManager.THERMAL_STATUS_LIGHT -> 1
                PowerManager.THERMAL_STATUS_MODERATE -> 2
                PowerManager.THERMAL_STATUS_SEVERE,
                PowerManager.THERMAL_STATUS_CRITICAL,
                PowerManager.THERMAL_STATUS_EMERGENCY,
                PowerManager.THERMAL_STATUS_SHUTDOWN,
                -> 3
                else -> 0
            }
        } else {
            0
        }

        val freeBytes = StatFs(appCtx.filesDir.absolutePath).availableBytes
        val audioRoute = readActiveAudioRoute(appCtx)
        return DeviceTelemetrySnapshot.PhoneTelemetry(
            batteryLevel = batteryLevel,
            batteryState = batteryState,
            lowPowerMode = lowPower,
            thermalState = thermalState,
            freeStorageBytes = freeBytes,
            audioRoute = audioRoute,
        )
    }

    private fun readActiveAudioRoute(appCtx: Context): DeviceTelemetrySnapshot.AudioRoute? {
        val am = appCtx.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return null
        val outputs = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        val preferred = outputs.firstOrNull {
            it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
                it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && it.type == AudioDeviceInfo.TYPE_BLE_HEADSET) ||
                it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                it.type == AudioDeviceInfo.TYPE_USB_HEADSET
        } ?: outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
            ?: return null
        val portType = when (preferred.type) {
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "bluetoothA2DP"
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "bluetoothHFP"
            AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "headphones"
            AudioDeviceInfo.TYPE_USB_HEADSET -> "usbAudio"
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "builtInSpeaker"
            else -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && preferred.type == AudioDeviceInfo.TYPE_BLE_HEADSET) {
                "bluetoothLE"
            } else {
                "other"
            }
        }
        val name = preferred.productName?.toString()?.takeIf { it.isNotBlank() } ?: portType
        return DeviceTelemetrySnapshot.AudioRoute(portType = portType, portName = name.take(256))
    }
}

/** Called serially by DeviceTelemetrySync. Mac returns no revision hint on conflict. */
internal class TelemetryPublisher(
    private val deviceID: String,
    private val readPhone: () -> DeviceTelemetrySnapshot.PhoneTelemetry,
    private val send: (DeviceTelemetrySnapshot) -> Unit,
) {
    private var revision = 0L

    suspend fun publish(enabled: () -> Boolean) {
        val phone = if (enabled()) readPhone() else null
        for (attempt in 0..1) {
            currentCoroutineContext().ensureActive()
            val now = System.currentTimeMillis()
            revision = maxOf(revision + 1, now)
            val sharing = phone != null && enabled()
            val snapshot = DeviceTelemetrySnapshot(
                deviceID = deviceID,
                revision = revision,
                state = if (sharing) "enabled" else "disabled",
                observedAt = now / 1_000.0,
                timezone = TimeZone.getDefault().id,
                phone = if (sharing) phone else null,
            )
            try {
                send(snapshot)
                return
            } catch (error: AgentHttpException) {
                if (error.status != 409 || attempt != 0) throw error
            }
        }
    }
}
