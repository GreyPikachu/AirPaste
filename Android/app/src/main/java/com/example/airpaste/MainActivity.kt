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
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.text.font.FontFamily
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
        
        // Initialize Resilient AppLogger
        AppLogger.init(this)
        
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
                                       "adb shell cmd appops set com.example.airpaste AUTO_REVOKE_PERMISSIONS_IF_UNUSED ignore",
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

        // Diagnostics Card
        DiagnosticsCard(context = context)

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
                if (contents.startsWith("airpaste:")) {
                    val parts = contents.split(":")
                    if (parts.size >= 4) {
                        val key = parts[1]
                        val ip = parts[2]
                        val port = parts[3].toIntOrNull() ?: 0
                        val macName = if (parts.size >= 5) parts[4] else "Mac at $ip:$port"
                        
                        CryptoManager(context).importKey(key)
                        
                        val prefs = context.getSharedPreferences("airpaste_prefs", Context.MODE_PRIVATE)
                        prefs.edit()
                             .putString("direct_ip", ip)
                             .putInt("direct_port", port)
                             .putString("mac_name", macName)
                             .apply()
                        
                        // Send success signal to Mac
                        val deviceNameForSignal = getDeviceName(context)
                        val pairIntent = android.content.Intent(context, SentinelService::class.java).apply {
                            action = "ACTION_PAIRING_SCANNED"
                        }
                        context.startService(pairIntent)
                        
                        val serviceIntent = android.content.Intent(context, SentinelService::class.java).apply {
                            action = "ACTION_SEND_TEXT"
                            putExtra("text", "__PAIR_SUCCESS__:$deviceNameForSignal")
                        }
                        context.startService(serviceIntent)
                        
                        android.widget.Toast.makeText(context, "Успешно привязано к $macName", android.widget.Toast.LENGTH_SHORT).show()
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

@Composable
fun DiagnosticsCard(context: Context) {
    var isDebug by remember { mutableStateOf(AppLogger.isDebugEnabled) }
    var logSize by remember { mutableStateOf(AppLogger.getLogFileSize()) }
    var showLogsDialog by remember { mutableStateOf(false) }

    // Periodically update file size
    LaunchedEffect(Unit) {
        while (true) {
            logSize = AppLogger.getLogFileSize()
            kotlinx.coroutines.delay(2000)
        }
    }

    Card(
        colors = CardDefaults.cardColors(
            containerColor = MaterialTheme.colorScheme.surfaceVariant
        ),
        shape = RoundedCornerShape(16.dp),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(16.dp)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
                modifier = Modifier.fillMaxWidth()
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("🛠️", fontSize = 20.sp)
                    Spacer(modifier = Modifier.width(8.dp))
                    Text(
                        text = "Диагностика и логи",
                        fontSize = 16.sp,
                        fontWeight = FontWeight.Bold,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
                Text(
                    text = "${logSize / 1024} KB / 2 MB",
                    fontSize = 11.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.7f)
                )
            }

            Spacer(modifier = Modifier.height(12.dp))

            // Toggle Debug Mode
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
                modifier = Modifier.fillMaxWidth()
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "Режим расширенной отладки",
                        fontSize = 13.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    Text(
                        text = if (isDebug) "Включен уровень DEBUG (сокеты, mDNS)" else "Уровень INFO (только события)",
                        fontSize = 11.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.7f)
                    )
                }
                Switch(
                    checked = isDebug,
                    onCheckedChange = {
                        isDebug = it
                        AppLogger.setDebugEnabled(it)
                    }
                )
            }

            Spacer(modifier = Modifier.height(12.dp))

            // Action Buttons
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Button(
                    onClick = { showLogsDialog = true },
                    modifier = Modifier.weight(1f),
                    colors = ButtonDefaults.buttonColors(
                        containerColor = MaterialTheme.colorScheme.primary
                    ),
                    shape = RoundedCornerShape(8.dp),
                    contentPadding = PaddingValues(horizontal = 4.dp, vertical = 6.dp)
                ) {
                    Text("Логи", fontSize = 12.sp)
                }

                OutlinedButton(
                    onClick = {
                        try {
                            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager
                            val timeStr = java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.getDefault()).format(java.util.Date())
                            cm.setPrimaryClip(android.content.ClipData.newPlainText("airpaste_test", "Тест AirPaste [$timeStr]"))
                            android.widget.Toast.makeText(context, "Скопировано! Проверьте Mac", android.widget.Toast.LENGTH_SHORT).show()
                        } catch (e: Exception) {
                            AppLogger.e("MainActivity", "Test clip copy failed", e)
                        }
                    },
                    modifier = Modifier.weight(1f),
                    shape = RoundedCornerShape(8.dp),
                    contentPadding = PaddingValues(horizontal = 4.dp, vertical = 6.dp)
                ) {
                    Text("Тест", fontSize = 12.sp)
                }

                OutlinedButton(
                    onClick = { AppLogger.shareLogs(context) },
                    modifier = Modifier.weight(1f),
                    shape = RoundedCornerShape(8.dp),
                    contentPadding = PaddingValues(horizontal = 4.dp, vertical = 6.dp)
                ) {
                    Text("Экспорт", fontSize = 12.sp)
                }

                OutlinedButton(
                    onClick = {
                        AppLogger.clear()
                        logSize = 0L
                    },
                    modifier = Modifier.weight(1f),
                    shape = RoundedCornerShape(8.dp),
                    contentPadding = PaddingValues(horizontal = 4.dp, vertical = 6.dp)
                ) {
                    Text("Сброс", fontSize = 12.sp)
                }
            }
        }
    }

    if (showLogsDialog) {
        LogsViewerDialog(onDismiss = { showLogsDialog = false }, context = context)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LogsViewerDialog(onDismiss: () -> Unit, context: Context) {
    var selectedLevel by remember { mutableStateOf<LogLevel?>(null) }
    var searchQuery by remember { mutableStateOf("") }
    var logs by remember { mutableStateOf(AppLogger.getSnapshot()) }

    // Auto-refresh snapshot every 1.5s
    LaunchedEffect(Unit) {
        while (true) {
            logs = AppLogger.getSnapshot()
            kotlinx.coroutines.delay(1500)
        }
    }

    val filteredLogs = remember(logs, selectedLevel, searchQuery) {
        logs.filter { entry ->
            val levelMatches = selectedLevel == null || entry.level == selectedLevel
            val searchMatches = searchQuery.isEmpty() ||
                entry.message.contains(searchQuery, ignoreCase = true) ||
                entry.tag.contains(searchQuery, ignoreCase = true) ||
                (entry.errorSnippet?.contains(searchQuery, ignoreCase = true) == true)
            levelMatches && searchMatches
        }
    }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false)
    ) {
        Surface(
            modifier = Modifier
                .fillMaxSize()
                .padding(16.dp),
            shape = RoundedCornerShape(16.dp),
            color = MaterialTheme.colorScheme.surface,
            tonalElevation = 6.dp
        ) {
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(16.dp)
            ) {
                // Header
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column {
                        Text(
                            text = "Системные логи AirPaste",
                            fontSize = 18.sp,
                            fontWeight = FontWeight.Bold
                        )
                        Text(
                            text = "Записей: ${filteredLogs.size} из ${logs.size}",
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    TextButton(onClick = onDismiss) {
                        Text("Закрыть", fontWeight = FontWeight.Bold)
                    }
                }

                Spacer(modifier = Modifier.height(8.dp))

                // Search Bar
                OutlinedTextField(
                    value = searchQuery,
                    onValueChange = { searchQuery = it },
                    placeholder = { Text("Поиск по логам...", fontSize = 12.sp) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                    shape = RoundedCornerShape(8.dp)
                )

                Spacer(modifier = Modifier.height(8.dp))

                // Filter Chips
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    val levels = listOf(
                        null to "ALL",
                        LogLevel.ERROR to "ERR",
                        LogLevel.WARN to "WARN",
                        LogLevel.INFO to "INFO",
                        LogLevel.DEBUG to "DEBUG"
                    )
                    for ((lvl, label) in levels) {
                        val isSelected = selectedLevel == lvl
                        FilterChip(
                            selected = isSelected,
                            onClick = { selectedLevel = lvl },
                            label = { Text(label, fontSize = 11.sp) },
                            shape = RoundedCornerShape(6.dp)
                        )
                    }
                }

                Spacer(modifier = Modifier.height(8.dp))

                // Log entries list
                Surface(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth(),
                    color = Color(0xFF1E1E1E),
                    shape = RoundedCornerShape(8.dp)
                ) {
                    if (filteredLogs.isEmpty()) {
                        Box(
                            modifier = Modifier.fillMaxSize(),
                            contentAlignment = Alignment.Center
                        ) {
                            Text(
                                text = "Логи отсутствуют или отфильтрованы",
                                color = Color.Gray,
                                fontSize = 12.sp
                            )
                        }
                    } else {
                        LazyColumn(
                            modifier = Modifier
                                .fillMaxSize()
                                .padding(8.dp),
                            reverseLayout = true
                        ) {
                            items(filteredLogs.reversed(), key = { it.id }) { entry ->
                                val color = when (entry.level) {
                                    LogLevel.ERROR -> Color(0xFFEF5350)
                                    LogLevel.WARN -> Color(0xFFFFB74D)
                                    LogLevel.INFO -> Color(0xFF81C784)
                                    LogLevel.DEBUG -> Color(0xFF64B5F6)
                                    LogLevel.VERBOSE -> Color(0xFF9E9E9E)
                                    LogLevel.OFF -> Color.White
                                }
                                Text(
                                    text = entry.formatLine().trimEnd(),
                                    color = color,
                                    fontFamily = FontFamily.Monospace,
                                    fontSize = 10.sp,
                                    lineHeight = 13.sp,
                                    modifier = Modifier.padding(vertical = 2.dp)
                                )
                            }
                        }
                    }
                }

                Spacer(modifier = Modifier.height(12.dp))

                // Bottom actions
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Button(
                        onClick = { AppLogger.shareLogs(context) },
                        modifier = Modifier.weight(1f),
                        shape = RoundedCornerShape(8.dp)
                    ) {
                        Text("Поделиться", fontSize = 13.sp)
                    }

                    OutlinedButton(
                        onClick = {
                            AppLogger.clear()
                            logs = emptyList()
                        },
                        modifier = Modifier.weight(1f),
                        shape = RoundedCornerShape(8.dp)
                    ) {
                        Text("Очистить", fontSize = 13.sp)
                    }
                }
            }
        }
    }
}

