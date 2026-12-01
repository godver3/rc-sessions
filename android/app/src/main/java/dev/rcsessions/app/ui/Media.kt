package dev.rcsessions.app.ui

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.util.LruCache
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.OptIn
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AddPhotoAlternate
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.PlayCircle
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.media3.common.MediaItem
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.PlayerView
import dev.rcsessions.app.SessionStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream

private val imageCache = object : LruCache<String, Bitmap>(48 * 1024 * 1024) {
    override fun sizeOf(key: String, value: Bitmap) = value.byteCount
}

/** An image the helper serves (`/api/images/…` or `/api/file?path=…`), fetched with the token. Tap for full screen. */
@Composable
fun RemoteImage(store: SessionStore, src: String) {
    var bmp by remember(src) { mutableStateOf(imageCache.get(src)) }
    var failed by remember(src) { mutableStateOf(false) }
    var full by remember { mutableStateOf(false) }
    LaunchedEffect(src) {
        if (bmp != null) return@LaunchedEffect
        try {
            val bytes = store.client?.bytes(src) ?: return@LaunchedEffect
            val b = withContext(Dispatchers.Default) { decodeScaled(bytes, 2048) }
            if (b != null) { imageCache.put(src, b); bmp = b } else failed = true
        } catch (_: Exception) { failed = true }
    }
    val b = bmp
    when {
        b != null -> Image(b.asImageBitmap(), null, Modifier.widthIn(max = 300.dp).heightIn(max = 300.dp).clip(RoundedCornerShape(10.dp)).clickable { full = true })
        failed -> Text("Image not available", style = MaterialTheme.typography.bodySmall)
        else -> Box(Modifier.size(120.dp).background(MaterialTheme.colorScheme.surfaceVariant, RoundedCornerShape(10.dp)))
    }
    if (full && b != null) Dialog({ full = false }, DialogProperties(usePlatformDefaultWidth = false)) {
        Box(Modifier.fillMaxSize().background(androidx.compose.ui.graphics.Color.Black).clickable { full = false }, contentAlignment = Alignment.Center) {
            Image(b.asImageBitmap(), null, Modifier.fillMaxWidth(), contentScale = ContentScale.Fit)
        }
    }
}

/** A video streamed from the helper (Range requests) with the token header; poster frame until played. */
@OptIn(UnstableApi::class)
@Composable
fun RemoteVideo(store: SessionStore, src: String, poster: String?) {
    var playing by remember { mutableStateOf(false) }
    if (!playing) {
        Box(Modifier.clickable { playing = true }, contentAlignment = Alignment.Center) {
            if (poster != null) RemoteImage(store, poster) else Box(Modifier.size(240.dp, 135.dp).background(MaterialTheme.colorScheme.surfaceVariant))
            Icon(Icons.Default.PlayCircle, "Play video", Modifier.size(56.dp), tint = androidx.compose.ui.graphics.Color.White)
        }
        return
    }
    val ctx = LocalContext.current
    val client = store.client ?: return
    val player = remember(src) {
        val http = DefaultHttpDataSource.Factory().setDefaultRequestProperties(mapOf("Authorization" to "Bearer ${client.token}"))
        ExoPlayer.Builder(ctx).setMediaSourceFactory(DefaultMediaSourceFactory(http)).build().apply {
            setMediaItem(MediaItem.fromUri(client.urlFor(src))); prepare(); playWhenReady = true
        }
    }
    DisposableEffect(player) { onDispose { player.release() } }
    AndroidView({ PlayerView(it).apply { this.player = player } }, Modifier.fillMaxWidth().aspectRatio(16f / 9f))
}

fun decodeScaled(bytes: ByteArray, maxSide: Int): Bitmap? {
    val o = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, o)
    var sample = 1
    while (maxOf(o.outWidth, o.outHeight) / (sample * 2) >= maxSide) sample *= 2
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
}

/** A screenshot to send: scaled to at most 2000 px and re-encoded as JPEG, like the iOS app. */
class Attachment(val jpeg: ByteArray, val thumb: Bitmap)

fun makeAttachment(ctx: Context, uri: Uri): Attachment? = try {
    val bytes = ctx.contentResolver.openInputStream(uri)!!.use { it.readBytes() }
    var b = decodeScaled(bytes, 2000)!!
    val scale = 2000f / maxOf(b.width, b.height)
    if (scale < 1f) b = Bitmap.createScaledBitmap(b, (b.width * scale).toInt(), (b.height * scale).toInt(), true)
    val out = ByteArrayOutputStream(); b.compress(Bitmap.CompressFormat.JPEG, 85, out)
    Attachment(out.toByteArray(), Bitmap.createScaledBitmap(b, 160, (160f * b.height / b.width).toInt().coerceAtLeast(1), true))
} catch (_: Exception) { null }

@Composable
fun AttachButton(add: (List<Attachment>) -> Unit) {
    val ctx = LocalContext.current
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(6)) { uris ->
        add(uris.mapNotNull { makeAttachment(ctx, it) })
    }
    IconButton({ picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) }) {
        Icon(Icons.Default.AddPhotoAlternate, "Attach screenshots")
    }
}

@Composable
fun AttachmentStrip(list: MutableList<Attachment>) {
    if (list.isEmpty()) return
    Row(Modifier.horizontalScroll(rememberScrollState()).padding(4.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        list.toList().forEach { a ->
            Box {
                Image(a.thumb.asImageBitmap(), null, Modifier.size(64.dp).clip(RoundedCornerShape(8.dp)), contentScale = ContentScale.Crop)
                Icon(Icons.Default.Close, "Remove", Modifier.align(Alignment.TopEnd).size(20.dp)
                    .background(MaterialTheme.colorScheme.surface, RoundedCornerShape(10.dp)).clickable { list.remove(a) })
            }
        }
    }
}
