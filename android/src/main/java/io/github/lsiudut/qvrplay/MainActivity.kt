package io.github.lsiudut.qvrplay

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.*
import org.json.JSONArray
import org.json.JSONObject

val Mint = Color(0xff56e0c3)
val Alarm = Color(0xffffa95a)
val Panel = Color(0xff17212e)
val Muted = Color(0xffa4b4c8)
fun JSONArray.rows() = List(length()) { getJSONObject(it) }

class MainActivity : ComponentActivity() {
    private var foreground by mutableStateOf(false)
    override fun onStart() { super.onStart(); foreground = true }
    override fun onStop() { foreground = false; super.onStop() }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            MaterialTheme(colorScheme = darkColorScheme(primary = Mint, surface = Panel,
                background = Color(0xff0c1016), onPrimary = Color(0xff102425))) {
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    var session by remember { mutableStateOf<JSONObject?>(null) }
                    var camera by remember { mutableStateOf<JSONObject?>(null) }
                    val scope = rememberCoroutineScope()
                    val account = session
                    val selected = camera
                    fun disconnect() {
                        val key = account?.getLong("session") ?: return
                        session = null
                        scope.launch(Dispatchers.IO) {
                            runCatching { request(JSONObject().put("op", "logout").put("session", key)) }
                        }
                    }
                    val options = remember { PlaybackOptions(applicationContext) }
                    CompositionLocalProvider(LocalPlayback provides options) {
                        NotificationHost {
                            Box(Modifier.safeDrawingPadding().fillMaxSize()) {
                                when {
                                    account == null -> Login { session = it }
                                    selected == null -> {
                                        BackHandler { disconnect() }
                                        Cameras(account, foreground, { camera = it }, { disconnect() })
                                    }
                                    else -> Review(account, selected, foreground) { camera = null }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun Login(connected: (JSONObject) -> Unit) {
    Column(Modifier.fillMaxSize().imePadding(), horizontalAlignment = Alignment.CenterHorizontally) {
        LoginForm(Modifier.weight(1f).fillMaxWidth(), connected)
        Text(BuildConfig.VERSION_NAME, Modifier.padding(vertical = 8.dp),
            style = MaterialTheme.typography.labelSmall, color = Muted)
    }
}

@Composable
private fun LoginForm(modifier: Modifier, connected: (JSONObject) -> Unit) {
    val context = LocalContext.current
    val notifications = LocalNotifications.current
    val store = remember { Accounts(context) }
    var accounts by remember { mutableStateOf(store.list()) }
    var host by remember { mutableStateOf(accounts.firstOrNull()?.host.orEmpty()) }
    var user by remember { mutableStateOf(accounts.firstOrNull()?.user.orEmpty()) }
    var password by remember { mutableStateOf("") }
    val recent = accounts.find { it.host == host && it.user == user }
    val saved = recent?.takeIf { it.encrypted.isNotEmpty() }
    var keep by remember(saved) { mutableStateOf(saved != null) }
    var allow by remember(host, user, recent) { mutableStateOf(recent?.allow == true) }
    var attempt by remember { mutableLongStateOf(0L) }
    var saving by remember { mutableStateOf(false) }
    val busy = attempt != 0L || saving
    var seconds by remember { mutableIntStateOf(0) }
    LaunchedEffect(attempt) {
        while (attempt != 0L) {
            delay(1000)
            seconds++
        }
    }
    DisposableEffect(Unit) {
        onDispose {
            if (attempt != 0L) request(JSONObject().put("op", "cancelLogin").put("attempt", attempt))
        }
    }
    var error by remember { mutableStateOf("") }
    var about by remember { mutableStateOf(false) }
    if (about) {
        AlertDialog(
            onDismissRequest = { about = false },
            title = { Text("About QVR Play") },
            text = {
                SelectionContainer {
                    Text("QVR Play ${BuildConfig.VERSION_NAME}\nBuild ${BuildConfig.VERSION_CODE}\n" +
                        "Android ${android.os.Build.VERSION.RELEASE} · ARM64")
                }
            },
            confirmButton = { TextButton(onClick = { about = false }) { Text("Close") } }
        )
    }
    val scope = rememberCoroutineScope()
    val field = Modifier.fillMaxWidth()
    LazyColumn(modifier.padding(horizontal = 24.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item {
            Spacer(Modifier.height(32.dp))
            Row(field, verticalAlignment = Alignment.CenterVertically) {
                // The adaptive launcher foreground has a 180-unit viewport around the 120-unit logo.
                Image(painterResource(R.drawable.camera), contentDescription = null,
                    modifier = Modifier.size(36.dp).background(Mint, RoundedCornerShape(9.dp)).scale(1.5f))
                Spacer(Modifier.width(10.dp))
                Text("QVR Play", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge,
                    maxLines = 1, overflow = TextOverflow.Ellipsis, color = Mint)
                NotificationBell()
                PlaybackSettings()
                IconButton(onClick = { about = true }) {
                    Icon(painterResource(R.drawable.info), contentDescription = "About QVR Play")
                }
            }
            Text("Connect to your recorder", color = Muted)
        }
        item { OutlinedTextField(host, { host = it; password = "" }, field, enabled = !busy,
            label = { Text("Host or IP and HTTPS port") }, singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri)) }
        item { OutlinedTextField(user, { user = it; password = "" }, field, enabled = !busy,
            label = { Text("Username") }, singleLine = true) }
        item { OutlinedTextField(password, { password = it }, field, enabled = !busy,
            label = { Text(if (saved != null && password.isEmpty()) "Use saved password" else "Password") },
            singleLine = true, visualTransformation = PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password)) }
        item {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Checkbox(keep, { keep = it }, enabled = !busy)
                Text("Remember password on this device")
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Checkbox(allow, { allow = it }, enabled = !busy)
                Text("Allow untrusted certificate for this recorder")
            }
            if (allow) Text("The recorder’s identity cannot be verified. Only use on a trusted network.", color = Alarm)
            if (error.isNotEmpty()) Text(error, color = Alarm)
        }
        item {
            if (saving) Text("Saving preferences…", color = Muted) else if (busy) {
                Row(field, verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                    Text("Connecting…  $seconds s", Modifier.weight(1f).padding(start = 12.dp))
                    OutlinedButton(enabled = seconds >= 3, onClick = {
                        request(JSONObject().put("op", "cancelLogin").put("attempt", attempt))
                        attempt = 0
                    }) { Text("Cancel") }
                }
            } else Button(enabled = host.isNotBlank() && user.isNotBlank() && (password.isNotEmpty() || saved != null),
                modifier = field, onClick = {
                    seconds = 0
                    val key = request(JSONObject().put("op", "beginLogin")).getLong("attempt")
                    attempt = key
                    error = ""
                    val account = Account(host.trim(), user, allow = allow)
                    scope.launch {
                        try {
                            val (result, secret) = withContext(Dispatchers.IO) {
                                val secret = password.ifEmpty { store.password(checkNotNull(saved)) }
                                val reply = request(JSONObject().put("op","login").put("host",account.host)
                                    .put("user",account.user).put("password",secret).put("allow",account.allow)
                                    .put("attempt", key))
                                reply.put("host", account.host) to secret
                            }
                            if (key != attempt) return@launch
                            val rememberSecret = if (keep) secret else null
                            saving = true
                            attempt = 0
                            password = ""
                            withContext(Dispatchers.IO) {
                                runCatching { store.save(account, rememberSecret) }
                                    .onFailure { result.put("warning", "Could not update saved credentials") }
                            }
                            if (result.has("warning")) notifications.post(Notice.Credentials)
                            if (result.getJSONArray("cams").length() == 0) notifications.post(Notice.NoCameras)
                            connected(result)
                        } catch (e: CancellationException) { throw e }
                        catch (e: Exception) {
                            if (attempt != key) return@launch
                            notifications.post(Notice.SignInFailed)
                            error = e.message ?: "Could not sign in. Try entering the password again."
                        } finally { if (attempt == key) attempt = 0 }
                    }
                }) { Text("Connect") }
        }
        if (accounts.isNotEmpty()) item { Text("Recent recorders", color = Muted) }
        items(accounts) { a ->
            Row(field, verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f).clickable(enabled = !busy) {
                    host = a.host; user = a.user; password = ""; error = ""; allow = a.allow; keep = a.encrypted.isNotEmpty()
                }.padding(vertical = 8.dp)) {
                    Text(a.host)
                    Text(a.user, color = Muted)
                }
                TextButton(enabled = !busy, onClick = { store.forget(a); accounts = store.list() }) { Text("Forget") }
            }
        }
    }
}

@Composable
private fun Cameras(session: JSONObject, foreground: Boolean, select: (JSONObject) -> Unit, logout: () -> Unit) {
    val cameras = remember(session) { session.getJSONArray("cams").rows() }
    val quality = LocalPlayback.current.quality
    val images = remember(session, quality) { mutableStateMapOf<String, android.graphics.Bitmap>() }
    LaunchedEffect(session, foreground, quality) {
        if (!foreground) return@LaunchedEffect
        while (isActive) {
            val until = android.os.SystemClock.elapsedRealtime() + 30000
            coroutineScope {
                for (cam in cameras) launch {
                    val id = cam.getString("id")
                    val frame = preview(session.getLong("session"), id, 0, quality, cam.optInt("streams", 0))
                    if (frame == null) images.remove(id) else images[id] = frame
                }
            }
            delay(maxOf(1000L, until - android.os.SystemClock.elapsedRealtime()))
        }
    }
    Column(Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("Cameras", style = MaterialTheme.typography.headlineMedium)
                Text(session.getString("host"), color = Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            NotificationBell()
            PlaybackSettings()
            TextButton(onClick = logout) { Text("Disconnect") }
        }
        LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            if (session.has("warning")) item { Text(session.getString("warning"), color = Alarm) }
            if (cameras.isEmpty()) item { Text("Signed in. No cameras are available to this account.") }
            items(cameras) { cam ->
                Surface(onClick = { select(cam) }, shape = MaterialTheme.shapes.large, color = Panel) {
                    Row(Modifier.fillMaxWidth().padding(18.dp), verticalAlignment = Alignment.CenterVertically) {
                        PreviewImage(images[cam.getString("id")])
                        Spacer(Modifier.width(12.dp))
                        Column(Modifier.weight(1f)) {
                            Text(cam.getString("name"), style = MaterialTheme.typography.titleMedium)
                            if (quality.unavailable(cam.optInt("streams", 0)))
                                Text("Substream unavailable", color = Alarm)
                            val state = cam.optString("connection")
                            Text(listOf(state,cam.optString("resolution")).filter { it.isNotBlank() }.joinToString("  ·  "),
                                color = when (state) { "Connected" -> Mint; "Inactive" -> Alarm; else -> Muted })
                        }
                        Text("▶", color = Mint)
                    }
                }
            }
        }
    }
}
