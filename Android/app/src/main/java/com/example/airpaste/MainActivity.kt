package com.example.airpaste

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.text.TextUtils
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.example.airpaste.ui.theme.AirPasteTheme

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        
        // Request battery optimization exemption if needed
        requestBatteryOptimizationExemption()

        // Start the Sentinel Service immediately
        ensureServiceRunning()

        setContent {
            AirPasteTheme {
                Surface(
                    modifier = Modifier.fillMaxSize(),
                    color = MaterialTheme.colorScheme.background
                ) {
                    SetupWizard()
                }
            }
        }
    }

    private fun requestBatteryOptimizationExemption() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                val powerManager = getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
                if (!powerManager.isIgnoringBatteryOptimizations(packageName)) {
                    val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                        data = android.net.Uri.parse("package:$packageName")
                    }
                    startActivity(intent)
                }
            } catch (e: Exception) {
                android.util.Log.e("MainActivity", "Failed to request battery optimization exemption", e)
            }
        }
    }

    override fun onResume() {
        super.onResume()
        ensureServiceRunning()
    }

    private fun ensureServiceRunning() {
        val serviceIntent = Intent(this, SentinelService::class.java)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(serviceIntent)
            } else {
                startService(serviceIntent)
            }
        } catch (e: Exception) {
            android.util.Log.e("MainActivity", "Failed to start SentinelService", e)
        }
    }
}

@Composable
fun SetupWizard() {
    val context = LocalContext.current
    var isAccessibilityEnabled by remember { mutableStateOf(isAccessibilityServiceEnabled(context)) }
    var hasReadLogsPermission by remember { mutableStateOf(checkReadLogsPermission(context)) }
    var canDrawOverlays by remember { mutableStateOf(Settings.canDrawOverlays(context)) }
    var isPaired by remember { mutableStateOf(CryptoManager(context).isKeyAvailable) }
    var isServiceRunning by remember { mutableStateOf(isServiceRunning(context)) }
    var hasMediaPermission by remember { mutableStateOf(checkMediaPermission(context)) }
    var deviceName by remember { mutableStateOf(getDeviceName(context)) }
    var macName by remember { mutableStateOf(context.getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE).getString("mac_name", null)) }
    var isIgnoringBattery by remember { mutableStateOf(isIgnoringBatteryOptimizations(context)) }

    // Periodically refresh status
    LaunchedEffect(Unit) {
        while(true) {
            isAccessibilityEnabled = isAccessibilityServiceEnabled(context)
            hasReadLogsPermission = checkReadLogsPermission(context)
            canDrawOverlays = Settings.canDrawOverlays(context)
            isPaired = CryptoManager(context).isKeyAvailable
            isServiceRunning = isServiceRunning(context)
            hasMediaPermission = checkMediaPermission(context)
            isIgnoringBattery = isIgnoringBatteryOptimizations(context)
            macName = context.getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE).getString("mac_name", null)
            kotlinx.coroutines.delay(2000)
        }
    }

    val allPermissionsGranted = isAccessibilityEnabled && hasReadLogsPermission && canDrawOverlays && hasMediaPermission && isIgnoringBattery
    val completedSteps = listOf(isAccessibilityEnabled, canDrawOverlays, hasReadLogsPermission, hasMediaPermission, isIgnoringBattery, isPaired)
        .count { it }
    val totalSteps = 6

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(20.dp),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Spacer(modifier = Modifier.height(16.dp))
        
        // Header
        Text(
            text = "✈️",
            fontSize = 48.sp
        )
        Spacer(modifier = Modifier.height(8.dp))
        Text(
            text = "AirPaste",
            fontSize = 32.sp,
            fontWeight = FontWeight.Bold,
            color = MaterialTheme.colorScheme.primary
        )
        Text(
            text = "Invisible Clipboard Assistant",
            fontSize = 14.sp,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )
        
        Spacer(modifier = Modifier.height(16.dp))
        
        // Progress indicator
        LinearProgressIndicator(
            progress = { completedSteps.toFloat() / totalSteps },
            modifier = Modifier
                .fillMaxWidth()
                .height(8.dp)
                .clip(RoundedCornerShape(4.dp)),
            color = if (completedSteps == totalSteps) Color(0xFF4CAF50) else MaterialTheme.colorScheme.primary,
            trackColor = MaterialTheme.colorScheme.surfaceVariant,
        )
        Text(
            text = "$completedSteps / $totalSteps шагов выполнено",
            fontSize = 12.sp,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(top = 4.dp)
        )
        
        Spacer(modifier = Modifier.height(16.dp))

        OutlinedTextField(
            value = deviceName,
            onValueChange = { 
                deviceName = it
                setDeviceName(context, it)
            },
            label = { Text("Имя устройства (как оно будет видно на Mac)") },
            modifier = Modifier.fillMaxWidth(),
            singleLine = true
        )

        Spacer(modifier = Modifier.height(24.dp))

        // Service Status Card
        ServiceStatusCard(isRunning = isServiceRunning, context = context)

        Spacer(modifier = Modifier.height(16.dp))

        // Setup Steps
        Text(
            text = "Настройка",
            fontSize = 18.sp,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier
                .fillMaxWidth()
                .padding(bottom = 8.dp)
        )

        SetupCard(
            stepNumber = 1,
            title = "Служба спец. возможностей",
            description = "Это разрешение нужно, чтобы приложение могло копировать текст и автоматически отправлять его на Mac в фоновом режиме.",
            isEnabled = isAccessibilityEnabled,
            onAction = {
                context.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
            }
        )

        Spacer(modifier = Modifier.height(8.dp))

        SetupCard(
            stepNumber = 2,
            title = "Поверх других окон",
            description = "Необходимо для создания невидимого окна, через которое будет читаться буфер обмена.",
            isEnabled = canDrawOverlays,
            onAction = {
                val intent = Intent(
                    Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                    android.net.Uri.parse("package:${context.packageName}")
                )
                context.startActivity(intent)
            }
        )

        Spacer(modifier = Modifier.height(8.dp))

        SetupCard(
            stepNumber = 3,
            title = "Доступ к логам (READ_LOGS)",
            description = "Требуется для моментального отслеживания изменения текста в буфере обмена через системные логи.",
            isEnabled = hasReadLogsPermission,
            onAction = null,
            extraContent = if (!hasReadLogsPermission) {
                {
                    Surface(
                        color = MaterialTheme.colorScheme.surfaceContainerHighest,
                        shape = RoundedCornerShape(8.dp),
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(top = 8.dp)
                    ) {
                        Column(modifier = Modifier.padding(12.dp)) {
                            Text(
                                text = "Выполните команды через ADB (на компьютере):",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = MaterialTheme.colorScheme.onSurface
                            )
                            Text(
                                text = "adb shell pm grant com.example.airpaste android.permission.READ_LOGS\n" +
                                       "adb shell cmd appops set com.example.airpaste AUTO_REVOKE_PERMISSIONS_IF_UNUSED ignore\n" +
                                       "adb shell cmd appops set com.example.airpaste READ_CLIPBOARD allow",
                                fontSize = 11.sp,
                                color = MaterialTheme.colorScheme.primary,
                                modifier = Modifier.padding(top = 4.dp)
                            )
                        }
                    }
                }
            } else null
        )

        Spacer(modifier = Modifier.height(8.dp))

        // Media Permission Card
        val requestMediaPermissionLauncher = androidx.activity.compose.rememberLauncherForActivityResult(
            androidx.activity.result.contract.ActivityResultContracts.RequestPermission()
        ) { isGranted ->
            hasMediaPermission = isGranted
        }

        SetupCard(
            stepNumber = 4,
            title = "Доступ к фото и видео",
            description = "Разрешение нужно, чтобы новые скриншоты и скопированные изображения автоматически отправлялись на Mac.",
            isEnabled = hasMediaPermission,
            onAction = {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    requestMediaPermissionLauncher.launch(android.Manifest.permission.READ_MEDIA_IMAGES)
                } else {
                    requestMediaPermissionLauncher.launch(android.Manifest.permission.READ_EXTERNAL_STORAGE)
                }
            }
        )

        Spacer(modifier = Modifier.height(8.dp))

        SetupCard(
            stepNumber = 5,
            title = "Работа в фоне (Батарея)",
            description = "Чтобы система Android не отключала службу специальных возможностей и само приложение, необходимо отключить для него оптимизацию расхода батареи.",
            isEnabled = isIgnoringBattery,
            onAction = {
                val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                    data = android.net.Uri.parse("package:${context.packageName}")
                }
                context.startActivity(intent)
            }
        )

        Spacer(modifier = Modifier.height(8.dp))

        val isXiaomi = Build.MANUFACTURER.equals("Xiaomi", ignoreCase = true) ||
                       Build.BRAND.equals("Xiaomi", ignoreCase = true) ||
                       Build.BRAND.equals("Redmi", ignoreCase = true) ||
                       Build.BRAND.equals("POCO", ignoreCase = true)

        if (isXiaomi) {
            XiaomiSetupCard(context = context)
            Spacer(modifier = Modifier.height(8.dp))
        }

        // Pairing Card
        PairingCard(isPaired = isPaired, macName = macName, context = context)

        Spacer(modifier = Modifier.height(8.dp))

        // Custom Relay Settings Card
        CustomRelayCard(context = context)

        Spacer(modifier = Modifier.height(8.dp))

        // Lossless Media Settings Card
        LosslessMediaCard(context = context)

        Spacer(modifier = Modifier.height(24.dp))

        // Overall status
        if (allPermissionsGranted) {
            Card(
                colors = CardDefaults.cardColors(
                    containerColor = Color(0xFF1B5E20).copy(alpha = 0.1f)
                ),
                modifier = Modifier.fillMaxWidth()
            ) {
                Row(
                    modifier = Modifier.padding(16.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("✅", fontSize = 24.sp)
                    Spacer(modifier = Modifier.width(12.dp))
                    Column {
                        Text(
                            text = "Система готова",
                            fontWeight = FontWeight.Bold,
                            color = Color(0xFF4CAF50)
                        )
                        Text(
                            text = if (isPaired) "Синхронизация зашифрована" else "Синхронизация без шифрования",
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
            }
        }
        
        Spacer(modifier = Modifier.height(32.dp))
    }
}

@Composable
fun ServiceStatusCard(isRunning: Boolean, context: Context) {
    val statusColor by animateColorAsState(
        targetValue = if (isRunning) Color(0xFF4CAF50) else Color(0xFFFF5722),
        label = "statusColor"
    )

    Card(
        colors = CardDefaults.cardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainerHigh
        ),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(
            modifier = Modifier.padding(16.dp).fillMaxWidth()
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                Box(
                    modifier = Modifier
                        .size(12.dp)
                        .clip(CircleShape)
                        .background(statusColor)
                )
                Spacer(modifier = Modifier.width(12.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "Служба AirPaste",
                        fontWeight = FontWeight.SemiBold
                    )
                    Text(
                        text = if (isRunning) "Активна — буфер обмена отслеживается" else "Остановлена",
                        fontSize = 13.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }
            
            Row(
                modifier = Modifier.fillMaxWidth().padding(top = 16.dp),
                horizontalArrangement = Arrangement.End
            ) {
                FilledTonalButton(
                    onClick = {
                        val serviceIntent = Intent(context, SentinelService::class.java)
                        if (isRunning) {
                            context.stopService(serviceIntent)
                        } else {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                context.startForegroundService(serviceIntent)
                            } else {
                                context.startService(serviceIntent)
                            }
                        }
                    }
                ) {
                    Text(if (isRunning) "Остановить" else "Запустить")
                }
            }
        }
    }
}

@Composable
fun SetupCard(
    stepNumber: Int,
    title: String,
    description: String,
    isEnabled: Boolean,
    onAction: (() -> Unit)?,
    extraContent: (@Composable () -> Unit)? = null
) {
    Card(
        colors = CardDefaults.cardColors(
            containerColor = if (isEnabled)
                MaterialTheme.colorScheme.surfaceContainerLow
            else
                MaterialTheme.colorScheme.surfaceContainer
        ),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                // Step number badge
                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .background(
                            if (isEnabled) Color(0xFF4CAF50)
                            else MaterialTheme.colorScheme.primary
                        ),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        text = if (isEnabled) "✓" else "$stepNumber",
                        color = Color.White,
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Bold
                    )
                }
                Spacer(modifier = Modifier.width(12.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(text = title, fontWeight = FontWeight.Medium, fontSize = 15.sp)
                    Text(
                        text = description,
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }
            
            if (onAction != null) {
                Row(
                    modifier = Modifier.fillMaxWidth().padding(top = 12.dp),
                    horizontalArrangement = Arrangement.End
                ) {
                    if (isEnabled) {
                        OutlinedButton(onClick = onAction, contentPadding = PaddingValues(horizontal = 16.dp, vertical = 6.dp)) {
                            Text("Настроено ✓", fontSize = 13.sp)
                        }
                    } else {
                        Button(onClick = onAction, contentPadding = PaddingValues(horizontal = 16.dp, vertical = 6.dp)) {
                            Text("Настроить", fontSize = 13.sp)
                        }
                    }
                }
            }
            
            extraContent?.invoke()
        }
    }
}

@Composable
fun PairingCard(isPaired: Boolean, macName: String?, context: Context) {
    val scanLauncher = androidx.activity.compose.rememberLauncherForActivityResult(
        com.journeyapps.barcodescanner.ScanContract()
    ) { result ->
        if (result.contents != null) {
            try {
                val contents = result.contents
                if (contents.startsWith("airpaste3://pair")) {
                    val uri = android.net.Uri.parse(contents)
                    val rawKey = uri.getQueryParameter("k")
                    // Защита от декодирования URL: восстанавливаем '+' если парсер query превратил его в пробел
                    val key = rawKey?.replace(" ", "+")?.trim()
                    val ip = uri.getQueryParameter("ip") ?: ""
                    val port = uri.getQueryParameter("port")?.toIntOrNull() ?: 0
                    val macName = uri.getQueryParameter("name") ?: if (ip.isNotEmpty()) "Mac at $ip:$port" else "Mac"
                    val relayUrl = uri.getQueryParameter("relay")

                    if (!key.isNullOrEmpty() && CryptoManager(context).importKey(key)) {
                        val prefs = context.getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
                        val editor = prefs.edit()
                            .putString("direct_ip", ip)
                            .putInt("direct_port", port)
                            .putString("mac_name", macName)
                        if (!relayUrl.isNullOrEmpty()) {
                            editor.putString("custom_relay_url", relayUrl)
                            editor.putBoolean("custom_relay_enabled", true)
                        }
                        editor.commit()

                        val deviceNameForSignal = getDeviceName(context)
                        val pairIntent = android.content.Intent(context, SentinelService::class.java).apply {
                            action = "ACTION_PAIRING_SCANNED"
                            putExtra("ip", ip)
                            putExtra("port", port)
                            putExtra("mac_name", macName)
                            if (!relayUrl.isNullOrEmpty()) {
                                putExtra("custom_relay_url", relayUrl)
                            }
                        }
                        context.startService(pairIntent)

                        val serviceIntent = android.content.Intent(context, SentinelService::class.java).apply {
                            action = "ACTION_SEND_TEXT"
                            putExtra("text", "__PAIR_SUCCESS__:$deviceNameForSignal")
                            putExtra("ip", ip)
                            putExtra("port", port)
                        }
                        context.startService(serviceIntent)
                        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
                            context.startService(serviceIntent)
                        }, 300)

                        android.widget.Toast.makeText(context, "Успешно привязано к $macName", android.widget.Toast.LENGTH_SHORT).show()
                    } else {
                        android.widget.Toast.makeText(context, "Неверный ключ сопряжения", android.widget.Toast.LENGTH_SHORT).show()
                    }
                } else if (contents.startsWith("airpaste:")) {
                    val parts = contents.split(":")
                    if (parts.size >= 4) {
                        val rawKey = parts[1]
                        val key = rawKey.replace(" ", "+").trim()
                        val ip = parts[2]
                        val port = parts[3].toIntOrNull() ?: 0
                        
                        val isRelayIncluded = parts.size >= 8 && (parts.last() == "0" || parts.last() == "1")
                        val macName = if (isRelayIncluded) {
                            val joined = parts.subList(4, parts.size - 3).joinToString(":")
                            if (joined.isNotEmpty()) joined else "Mac at $ip:$port"
                        } else {
                            if (parts.size >= 5) parts.subList(4, parts.size).joinToString(":") else "Mac at $ip:$port"
                        }
                        
                        if (CryptoManager(context).importKey(key)) {
                            val prefs = context.getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
                            val editor = prefs.edit()
                                 .putString("direct_ip", ip)
                                 .putInt("direct_port", port)
                                 .putString("mac_name", macName)
                            
                            if (isRelayIncluded) {
                                val relayEnabled = parts[parts.size - 1] == "1"
                                val relayKey = parts[parts.size - 2]
                                val relayProj = parts[parts.size - 3]
                                editor.putString("cloud_relay_project_id", relayProj)
                                      .putString("cloud_relay_api_key", relayKey)
                                      .putBoolean("cloud_relay_enabled", relayEnabled)
                                android.util.Log.i("MainActivity", "Imported Cloud Relay config from QR: proj=$relayProj enabled=$relayEnabled")
                            }
                            editor.commit()
                            
                            // Send success signal to Mac with explicit direct IP/port
                            val deviceNameForSignal = getDeviceName(context)
                            val pairIntent = android.content.Intent(context, SentinelService::class.java).apply {
                                action = "ACTION_PAIRING_SCANNED"
                                putExtra("ip", ip)
                                putExtra("port", port)
                                putExtra("mac_name", macName)
                            }
                            context.startService(pairIntent)
                            
                            val serviceIntent = android.content.Intent(context, SentinelService::class.java).apply {
                                action = "ACTION_SEND_TEXT"
                                putExtra("text", "__PAIR_SUCCESS__:$deviceNameForSignal")
                                putExtra("ip", ip)
                                putExtra("port", port)
                            }
                            context.startService(serviceIntent)
                            
                            android.widget.Toast.makeText(context, "Успешно привязано к $macName", android.widget.Toast.LENGTH_SHORT).show()
                        } else {
                            android.widget.Toast.makeText(context, "Неверный ключ сопряжения", android.widget.Toast.LENGTH_SHORT).show()
                        }
                    } else {
                        android.widget.Toast.makeText(context, "Неверный формат QR-кода", android.widget.Toast.LENGTH_SHORT).show()
                    }
                } else {
                    // Fallback for old QR codes
                    CryptoManager(context).importKey(contents)
                    val prefs = context.getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
                    prefs.edit().remove("direct_ip").remove("direct_port").apply()
                    android.widget.Toast.makeText(context, "Успешно привязано (старый режим)", android.widget.Toast.LENGTH_SHORT).show()
                }
                
                // Restart service to pick up new IP/Port
                context.startService(Intent(context, SentinelService::class.java))
            } catch (e: Exception) {
                android.widget.Toast.makeText(context, "Ошибка сканирования QR-кода", android.widget.Toast.LENGTH_SHORT).show()
            }
        }
    }

    Card(
        colors = CardDefaults.cardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainer
        ),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .background(
                            if (isPaired) Color(0xFF4CAF50)
                            else MaterialTheme.colorScheme.primary
                        ),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        text = if (isPaired) "✓" else "6",
                        color = Color.White,
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Bold
                    )
                }
                Spacer(modifier = Modifier.width(12.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(text = "Привязка к Mac", fontWeight = FontWeight.Medium, fontSize = 15.sp)
                    Text(
                        text = if (isPaired) "Связано с ${macName ?: "Mac"} (защищено алгоритмом AES-256)" 
                               else "Не связано (данные не защищены)",
                        fontSize = 12.sp,
                        color = if (isPaired) Color(0xFF4CAF50) 
                               else MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }
            
            Row(
                modifier = Modifier.fillMaxWidth().padding(top = 12.dp),
                horizontalArrangement = Arrangement.End
            ) {
                if (isPaired) {
                    OutlinedButton(
                        onClick = {
                            CryptoManager(context).clearKey()
                            val prefs = context.getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
                            prefs.edit().remove("direct_ip").remove("direct_port").remove("mac_name").apply()
                        },
                        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 6.dp)
                    ) {
                        Text("Отвязать", fontSize = 13.sp)
                    }
                } else {
                    Button(
                        onClick = {
                            val options = com.journeyapps.barcodescanner.ScanOptions()
                            options.setDesiredBarcodeFormats(com.journeyapps.barcodescanner.ScanOptions.QR_CODE)
                            options.setPrompt("Наведите камеру на QR-код с экрана Mac")
                            options.setBeepEnabled(false)
                            scanLauncher.launch(options)
                        },
                        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 6.dp)
                    ) {
                        Text("Сканировать QR", fontSize = 13.sp)
                    }
                }
            }
            
            if (!isPaired) {
                Surface(
                    color = MaterialTheme.colorScheme.surfaceContainerHighest,
                    shape = RoundedCornerShape(8.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(top = 12.dp)
                ) {
                    Text(
                        text = "Чтобы привязать устройство, откройте QR-код в приложении на Mac и нажмите кнопку «Сканировать QR» выше. " +
                               "Это обеспечит AES-256 шифрование для всех передаваемых данных.",
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(12.dp)
                    )
                }
            }
        }
    }
}

@Composable
fun CustomRelayCard(context: Context) {
    val prefs = remember { context.getSharedPreferences(CustomServerRelay.PREFS_NAME, Context.MODE_PRIVATE) }
    var relayEnabled by remember { mutableStateOf(prefs.getBoolean(CustomServerRelay.KEY_CUSTOM_RELAY_ENABLED, false)) }
    var relayUrl by remember { mutableStateOf(prefs.getString(CustomServerRelay.KEY_CUSTOM_RELAY_URL, CustomServerRelay.DEFAULT_SERVER_URL) ?: CustomServerRelay.DEFAULT_SERVER_URL) }
    var relayToken by remember { mutableStateOf(prefs.getString(CustomServerRelay.KEY_CUSTOM_RELAY_TOKEN, "") ?: "") }

    var isTesting by remember { mutableStateOf(false) }
    var testResultText by remember { mutableStateOf<String?>(null) }
    var testResultSuccess by remember { mutableStateOf<Boolean?>(null) }

    fun notifyServiceRelayChanged() {
        try {
            val intent = Intent(context, SentinelService::class.java).apply {
                action = "ACTION_RECONNECT_RELAY"
            }
            context.startService(intent)
        } catch (e: Exception) {
            android.util.Log.e("MainActivity", "Failed to send ACTION_RECONNECT_RELAY", e)
        }
    }

    Card(
        colors = CardDefaults.cardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainer
        ),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "Собственный сервер ретрансляции",
                        fontWeight = FontWeight.Medium,
                        fontSize = 15.sp
                    )
                    Text(
                        text = "Пересылка буфера обмена и файлов через частный VPS-сервер",
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
                Spacer(modifier = Modifier.width(8.dp))
                Switch(
                    checked = relayEnabled,
                    onCheckedChange = { isChecked ->
                        relayEnabled = isChecked
                        prefs.edit().putBoolean(CustomServerRelay.KEY_CUSTOM_RELAY_ENABLED, isChecked).apply()
                        notifyServiceRelayChanged()
                    }
                )
            }

            if (relayEnabled) {
                Spacer(modifier = Modifier.height(12.dp))

                OutlinedTextField(
                    value = relayUrl,
                    onValueChange = { newUrl ->
                        relayUrl = newUrl
                        prefs.edit().putString(CustomServerRelay.KEY_CUSTOM_RELAY_URL, newUrl).apply()
                        testResultText = null
                        testResultSuccess = null
                        notifyServiceRelayChanged()
                    },
                    label = { Text("Адрес сервера WebSocket (URL)") },
                    placeholder = { Text(CustomServerRelay.DEFAULT_SERVER_URL) },
                    modifier = Modifier.fillMaxWidth(),
                    singleLine = true
                )

                Spacer(modifier = Modifier.height(8.dp))

                OutlinedTextField(
                    value = relayToken,
                    onValueChange = { newToken ->
                        relayToken = newToken
                        prefs.edit().putString(CustomServerRelay.KEY_CUSTOM_RELAY_TOKEN, newToken).apply()
                        testResultText = null
                        testResultSuccess = null
                        notifyServiceRelayChanged()
                    },
                    label = { Text("Секретный токен (опционально)") },
                    modifier = Modifier.fillMaxWidth(),
                    singleLine = true
                )

                Spacer(modifier = Modifier.height(12.dp))

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    OutlinedButton(
                        onClick = {
                            if (!isTesting) {
                                isTesting = true
                                testResultText = "Проверка соединения..."
                                testResultSuccess = null
                                CustomServerRelay.testConnection(relayUrl, relayToken) { success, latencyMs, message ->
                                    isTesting = false
                                    testResultSuccess = success
                                    testResultText = if (success && latencyMs != null) {
                                        "Подключение успешно (задержка: $latencyMs мс)"
                                    } else {
                                        message
                                    }
                                }
                            }
                        },
                        enabled = !isTesting,
                        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 6.dp)
                    ) {
                        if (isTesting) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(16.dp),
                                strokeWidth = 2.dp
                            )
                            Spacer(modifier = Modifier.width(8.dp))
                        }
                        Text(if (isTesting) "Проверка..." else "Проверить соединение", fontSize = 13.sp)
                    }
                }

                if (testResultText != null) {
                    Spacer(modifier = Modifier.height(8.dp))
                    Text(
                        text = testResultText!!,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Medium,
                        color = when (testResultSuccess) {
                            true -> Color(0xFF4CAF50)
                            false -> MaterialTheme.colorScheme.error
                            else -> MaterialTheme.colorScheme.onSurfaceVariant
                        }
                    )
                }
            }
        }
    }
}

@Composable
fun LosslessMediaCard(context: Context) {
    val prefs = remember { context.getSharedPreferences(CustomServerRelay.PREFS_NAME, Context.MODE_PRIVATE) }
    var losslessEnabled by remember {
        mutableStateOf(prefs.getBoolean(CustomServerRelay.KEY_LOSSLESS_MEDIA_ENABLED, false))
    }

    Card(
        colors = CardDefaults.cardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainer
        ),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "Оригинальное качество фото",
                        fontWeight = FontWeight.Medium,
                        fontSize = 15.sp
                    )
                    Text(
                        text = "Передача фото и скриншотов без сжатия через Wi-Fi и личный релей (для Firebase действует ограничение 1 МБ)",
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
                Spacer(modifier = Modifier.width(8.dp))
                Switch(
                    checked = losslessEnabled,
                    onCheckedChange = { isChecked ->
                        losslessEnabled = isChecked
                        prefs.edit().putBoolean(CustomServerRelay.KEY_LOSSLESS_MEDIA_ENABLED, isChecked).apply()
                    }
                )
            }
        }
    }
}

fun isAccessibilityServiceEnabled(context: Context): Boolean {
    val service = "${context.packageName}/${ClipboardSentinel::class.java.canonicalName}"
    val enabledServices = Settings.Secure.getString(
        context.contentResolver,
        Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
    )
    return enabledServices?.contains(service) == true
}

fun checkReadLogsPermission(context: Context): Boolean {
    return context.checkCallingOrSelfPermission(android.Manifest.permission.READ_LOGS) == PackageManager.PERMISSION_GRANTED
}

fun checkMediaPermission(context: Context): Boolean {
    val permission = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        android.Manifest.permission.READ_MEDIA_IMAGES
    } else {
        android.Manifest.permission.READ_EXTERNAL_STORAGE
    }
    return context.checkCallingOrSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
}

@Suppress("DEPRECATION")
fun isServiceRunning(context: Context): Boolean {
    val manager = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
    for (service in manager.getRunningServices(Integer.MAX_VALUE)) {
        if (SentinelService::class.java.name == service.service.className) {
            return true
        }
    }
    return false
}

fun getDeviceName(context: Context): String {
    val prefs = context.getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
    if (!prefs.contains("device_name")) {
        val adjectives = listOf("Crazy", "Sleepy", "Fast", "Brave", "Clever", "Mighty", "Swift", "Silent", "Happy", "Lucky")
        val animals = listOf("Fox", "Tiger", "Bear", "Wolf", "Eagle", "Panda", "Koala", "Lion", "Hawk", "Shark")
        val randomName = "${adjectives.random()} ${animals.random()}"
        prefs.edit().putString("device_name", randomName).apply()
        return randomName
    }
    return prefs.getString("device_name", "Unknown Device") ?: "Unknown Device"
}

fun setDeviceName(context: Context, name: String) {
    val prefs = context.getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
    prefs.edit().putString("device_name", name).apply()
}

fun isIgnoringBatteryOptimizations(context: Context): Boolean {
    val powerManager = context.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
    return powerManager.isIgnoringBatteryOptimizations(context.packageName)
}

@Composable
fun XiaomiSetupCard(context: Context) {
    Card(
        colors = CardDefaults.cardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainerHigh
        ),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(text = "⚡", fontSize = 20.sp)
                Spacer(modifier = Modifier.width(10.dp))
                Column {
                    Text(
                        text = "Особые настройки Xiaomi (MIUI / HyperOS)",
                        fontWeight = FontWeight.SemiBold,
                        fontSize = 15.sp
                    )
                    Text(
                        text = "Чтобы чтение буфера и фоновый сервис не сбрасывались после блокировки экрана:",
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }

            Spacer(modifier = Modifier.height(12.dp))

            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        text = "1. Автозапуск в фоне",
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Medium
                    )
                    OutlinedButton(
                        onClick = { openXiaomiAutostart(context) },
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)
                    ) {
                        Text("Открыть", fontSize = 12.sp)
                    }
                }

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        text = "2. Всплывающие окна и Буфер",
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Medium
                    )
                    OutlinedButton(
                        onClick = { openXiaomiOtherPermissions(context) },
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)
                    ) {
                        Text("Открыть", fontSize = 12.sp)
                    }
                }

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        text = "3. Контроль активности (Без ограничений)",
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Medium
                    )
                    OutlinedButton(
                        onClick = { openXiaomiBatterySaver(context) },
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)
                    ) {
                        Text("Открыть", fontSize = 12.sp)
                    }
                }
            }

            Surface(
                color = MaterialTheme.colorScheme.surfaceContainerHighest,
                shape = RoundedCornerShape(8.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(top = 12.dp)
            ) {
                Column(modifier = Modifier.padding(12.dp)) {
                    Text(
                        text = "Или зафиксируйте всё одной ADB-командой:",
                        fontSize = 11.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = MaterialTheme.colorScheme.onSurface
                    )
                    Text(
                        text = "adb shell cmd appops set com.example.airpaste 10020 allow && adb shell cmd appops set com.example.airpaste 10008 allow && adb shell cmd appops set com.example.airpaste 10017 allow && adb shell cmd appops set com.example.airpaste AUTO_REVOKE_PERMISSIONS_IF_UNUSED ignore",
                        fontSize = 11.sp,
                        color = MaterialTheme.colorScheme.primary,
                        modifier = Modifier.padding(top = 4.dp)
                    )
                }
            }
        }
    }
}

fun openXiaomiAutostart(context: Context) {
    try {
        val intent = Intent().apply {
            component = android.content.ComponentName(
                "com.miui.securitycenter",
                "com.miui.permcenter.autostart.AutoStartManagementActivity"
            )
        }
        context.startActivity(intent)
    } catch (e: Exception) {
        openAppSettings(context)
    }
}

fun openXiaomiOtherPermissions(context: Context) {
    try {
        val intent = Intent("miui.intent.action.APP_PERM_EDITOR").apply {
            setClassName("com.miui.securitycenter", "com.miui.permcenter.permissions.PermissionsEditorActivity")
            putExtra("extra_pkgname", context.packageName)
        }
        context.startActivity(intent)
    } catch (e: Exception) {
        openAppSettings(context)
    }
}

fun openXiaomiBatterySaver(context: Context) {
    try {
        val intent = Intent().apply {
            component = android.content.ComponentName(
                "com.miui.powerkeeper",
                "com.miui.powerkeeper.ui.HiddenAppsConfigActivity"
            )
            putExtra("package_name", context.packageName)
            putExtra("package_label", "AirPaste")
        }
        context.startActivity(intent)
    } catch (e: Exception) {
        openAppSettings(context)
    }
}

fun openAppSettings(context: Context) {
    try {
        val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
            data = android.net.Uri.parse("package:${context.packageName}")
        }
        context.startActivity(intent)
    } catch (e: Exception) {
        // ignore
    }
}
