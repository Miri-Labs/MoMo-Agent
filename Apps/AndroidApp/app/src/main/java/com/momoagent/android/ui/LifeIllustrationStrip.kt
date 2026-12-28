package com.momoagent.android.ui

import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.DeleteOutline
import androidx.compose.material.icons.filled.LocationOn
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.momoagent.android.R
import com.momoagent.android.data.LifeIllustrationItem
import com.momoagent.android.data.LifeIllustrationRoutePoint
import com.momoagent.android.remote.ContextStore
import java.net.URLEncoder
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlin.math.cos
import kotlin.math.PI
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Horizontal life-illustration sticker strip mounted at the top of a day's
 * Transcripts timeline (`LifeIllustrationStripView.swift` counterpart).
 */
@Composable
fun LifeIllustrationStrip(
    store: ContextStore,
    items: List<LifeIllustrationItem>,
    onJumpToSource: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    if (items.isEmpty()) return
    var selectedIndex by remember { mutableStateOf<Int?>(null) }

    Column(modifier = modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(
            text = stringResource(R.string.illustrations_strip_title),
            style = MoMoType.caption,
            color = LocalMoMoPalette.current.muted,
        )
        LazyRow(
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            contentPadding = PaddingValues(vertical = 2.dp),
        ) {
            itemsIndexed(items, key = { _, item -> item.id }) { idx, item ->
                StickerStampCard(store = store, item = item) { selectedIndex = idx }
            }
        }
    }

    selectedIndex?.let { initialIndex ->
        LifeIllustrationViewerDialog(
            store = store,
            items = items,
            initialIndex = initialIndex.coerceIn(0, items.lastIndex),
            onJumpToSource = { sourceID ->
                selectedIndex = null
                onJumpToSource(sourceID)
            },
            onDelete = { target -> store.deleteIllustration(target.id) },
            onClose = { selectedIndex = null },
        )
    }
}

@Composable
private fun StickerStampCard(
    store: ContextStore,
    item: LifeIllustrationItem,
    onClick: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val sha = item.thumbnailSHA256.ifBlank { item.assetSHA256 }
    var attempt by remember(sha) { mutableStateOf(0) }
    val image = stickerImage(store, sha, 256, attempt)
    val timeLabel = remember(item.windowStart) {
        if (item.windowStart <= 0.0) ""
        else Instant.ofEpochMilli((item.windowStart * 1_000).toLong())
            .atZone(ZoneId.systemDefault())
            .format(DateTimeFormatter.ofPattern("HH:mm"))
    }

    Surface(
        color = palette.paper,
        shape = RoundedCornerShape(14.dp),
        modifier = Modifier
            .width(88.dp)
            .border(0.75.dp, palette.line, RoundedCornerShape(14.dp))
            .clip(RoundedCornerShape(14.dp))
            .clickable(onClick = onClick),
    ) {
        Column(
            modifier = Modifier.padding(8.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Box(
                modifier = Modifier.size(68.dp),
                contentAlignment = Alignment.Center,
            ) {
                if (image.bitmap != null) {
                    Image(
                        bitmap = image.bitmap.asImageBitmap(),
                        contentDescription = item.summary ?: item.place,
                        contentScale = ContentScale.Fit,
                        modifier = Modifier.fillMaxSize(),
                    )
                } else if (image.failed) {
                    TextButton(onClick = { attempt++ }) { Text(stringResource(R.string.chat_retry)) }
                } else {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 1.5.dp, color = palette.muted)
                }
            }
            Text(
                text = item.place?.takeIf { it.isNotBlank() } ?: timeLabel,
                style = MoMoType.caption,
                color = palette.ink,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

@Composable
private fun LifeIllustrationViewerDialog(
    store: ContextStore,
    items: List<LifeIllustrationItem>,
    initialIndex: Int,
    onJumpToSource: (String) -> Unit,
    onDelete: (LifeIllustrationItem) -> Unit,
    onClose: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val state by store.state.collectAsStateWithLifecycle()
    val pagerState = rememberPagerState(initialPage = initialIndex) { items.size }
    val activeIndex = pagerState.currentPage.coerceIn(0, items.lastIndex)
    val active = items[activeIndex]
    androidx.compose.runtime.LaunchedEffect(items.size) {
        if (pagerState.currentPage > items.lastIndex) pagerState.scrollToPage(items.lastIndex)
    }
    var showTrail by remember(active.id) { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf<LifeIllustrationItem?>(null) }

    val hasGeo = items.any { it.routePoints.isNotEmpty() || (it.latitude != null && it.longitude != null) }
    val sha = active.assetSHA256.ifBlank { active.thumbnailSHA256 }
    var sharing by remember { mutableStateOf(false) }
    var shareFailed by remember(sha) { mutableStateOf(false) }

    val timeRange = remember(active.windowStart, active.windowEnd) {
        formatWindowRange(active.windowStart, active.windowEnd)
    }

    Dialog(
        onDismissRequest = onClose,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .background(palette.canvas)
                .safeDrawingPadding()
                .padding(16.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = active.place?.takeIf { it.isNotBlank() } ?: timeRange,
                        style = MoMoType.subheading,
                        color = palette.ink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (items.size > 1) {
                        Text(
                            text = "${activeIndex + 1} / ${items.size}",
                            style = MoMoType.caption,
                            color = palette.muted,
                        )
                    }
                }
                if (hasGeo) {
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.padding(end = 8.dp)) {
                        FilterChip(
                            selected = !showTrail,
                            onClick = { showTrail = false },
                            label = { Text(stringResource(R.string.illustrations_tab_sticker), style = MoMoType.caption) },
                        )
                        FilterChip(
                            selected = showTrail,
                            onClick = { showTrail = true },
                            label = { Text(stringResource(R.string.illustrations_tab_trail), style = MoMoType.caption) },
                        )
                    }
                }
                GlassIconButton(Icons.Filled.Close, stringResource(R.string.chat_dismiss), onClose)
            }

            if (showTrail && hasGeo) {
                RouteTrailPanel(
                    items = items,
                    active = active,
                    modifier = Modifier.fillMaxWidth().weight(1f).padding(vertical = 12.dp),
                )
            } else {
                HorizontalPager(
                    state = pagerState,
                    key = { page -> items.getOrNull(page)?.id ?: page },
                    modifier = Modifier.fillMaxWidth().weight(1f),
                ) { page ->
                    val pageItem = items.getOrNull(page) ?: return@HorizontalPager
                    ZoomableStickerPage(store = store, item = pageItem)
                }
            }

            Column(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Text(timeRange, style = MoMoType.caption, color = palette.muted)
                if (state.failedIllustrationDelete == active.id) {
                    Text(stringResource(R.string.task_hint_failed), style = MoMoType.caption, color = palette.failure)
                }
                active.summary?.takeIf { it.isNotBlank() }?.let { summary ->
                    Text(summary, style = MoMoType.body, color = palette.ink)
                }
            }
            Spacer(Modifier.height(14.dp))
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceEvenly,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(
                    onClick = {
                        sharing = true
                        scope.launch {
                            try {
                                val bytes = store.loadIllustrationImage(sha)
                                shareFailed = bytes == null
                                if (bytes != null) {
                                    shareImageBytes(context, bytes, "MoMo-Sticker-${active.logicalDay}.png", "image/png")
                                }
                            } finally {
                                sharing = false
                            }
                        }
                    },
                    enabled = !sharing,
                ) {
                    Icon(Icons.Filled.Share, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(6.dp))
                    Text(stringResource(if (shareFailed) R.string.chat_retry else R.string.illustrations_share))
                }
                active.sourceIDs.firstOrNull()?.let { sourceID ->
                    TextButton(onClick = { onJumpToSource(sourceID) }) {
                        Text(stringResource(R.string.chat_open_transcripts))
                    }
                }
                TextButton(onClick = { confirmDelete = active }) {
                    Icon(Icons.Filled.DeleteOutline, null, tint = palette.failure, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(4.dp))
                    Text(stringResource(R.string.illustrations_delete), color = palette.failure)
                }
            }
        }
    }

    confirmDelete?.let { target ->
        GlassDialog(
            onDismiss = { confirmDelete = null },
            title = stringResource(R.string.illustrations_delete),
            confirmLabel = stringResource(R.string.illustrations_delete),
            dismissLabel = stringResource(R.string.settings_cancel),
            onConfirm = {
                confirmDelete = null
                onDelete(target)
            },
        ) {
            Text(stringResource(R.string.illustrations_delete_confirm), color = palette.muted)
        }
    }
}

@Composable
private fun ZoomableStickerPage(
    store: ContextStore,
    item: LifeIllustrationItem,
) {
    val palette = LocalMoMoPalette.current
    val sha = item.assetSHA256.ifBlank { item.thumbnailSHA256 }
    var attempt by remember(sha) { mutableStateOf(0) }
    val image = stickerImage(store, sha, 2048, attempt)
    var scale by remember(item.id) { mutableFloatStateOf(1f) }
    var offset by remember(item.id) { mutableStateOf(Offset.Zero) }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .padding(16.dp)
            .pointerInput(item.id) {
                detectTapGestures(
                    onDoubleTap = {
                        if (scale > 1.05f) {
                            scale = 1f
                            offset = Offset.Zero
                        } else {
                            scale = 2.4f
                        }
                    },
                )
            }
            .pointerInput(item.id) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false)
                    do {
                        val event = awaitPointerEvent()
                        val zoomChange = event.calculateZoom()
                        val panChange = event.calculatePan()
                        val multiTouch = event.changes.size >= 2
                        if (multiTouch || scale > 1.02f) {
                            val nextScale = (scale * zoomChange).coerceIn(1f, 4f)
                            scale = nextScale
                            if (nextScale <= 1.02f) {
                                offset = Offset.Zero
                            } else {
                                val maxX = size.width * (nextScale - 1f) / 2f
                                val maxY = size.height * (nextScale - 1f) / 2f
                                offset = Offset(
                                    (offset.x + panChange.x).coerceIn(-maxX, maxX),
                                    (offset.y + panChange.y).coerceIn(-maxY, maxY),
                                )
                                event.changes.forEach { it.consume() }
                            }
                        }
                    } while (event.changes.any { it.pressed })
                }
            },
        contentAlignment = Alignment.Center,
    ) {
        val loadedBitmap = image.bitmap
        if (loadedBitmap != null) {
            Image(
                bitmap = loadedBitmap.asImageBitmap(),
                contentDescription = item.summary,
                contentScale = ContentScale.Fit,
                modifier = Modifier
                    .fillMaxSize()
                    .graphicsLayer(
                        scaleX = scale,
                        scaleY = scale,
                        translationX = offset.x,
                        translationY = offset.y,
                    ),
            )
        } else if (image.failed) {
            TextButton(onClick = { attempt++ }) { Text(stringResource(R.string.chat_retry)) }
        } else {
            CircularProgressIndicator(color = palette.muted)
        }
    }
}

private data class StickerImage(val bitmap: Bitmap? = null, val failed: Boolean = false)

@Composable
private fun stickerImage(store: ContextStore, sha: String, maxEdge: Int, attempt: Int): StickerImage =
    androidx.compose.runtime.key(store, sha, maxEdge, attempt) {
        produceState(initialValue = StickerImage()) {
            val bytes = store.loadIllustrationImage(sha)
            val bitmap = if (bytes == null) null else withContext(Dispatchers.Default) {
                val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
                options.inJustDecodeBounds = false
                options.inSampleSize = 1
                while (maxOf(options.outWidth, options.outHeight) / options.inSampleSize > maxEdge) {
                    options.inSampleSize *= 2
                }
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
            }
            value = StickerImage(bitmap, failed = bitmap == null)
        }.value
    }

@Composable
private fun RouteTrailPanel(
    items: List<LifeIllustrationItem>,
    active: LifeIllustrationItem,
    modifier: Modifier = Modifier,
) {
    val palette = LocalMoMoPalette.current
    val context = LocalContext.current
    val points = remember(items, active) {
        val all = buildList {
            for (entry in items) {
                if (entry.routePoints.isNotEmpty()) {
                    addAll(entry.routePoints)
                } else if (entry.latitude != null && entry.longitude != null) {
                    add(
                        LifeIllustrationRoutePoint(
                            latitude = entry.latitude,
                            longitude = entry.longitude,
                            timestamp = entry.placeStart ?: entry.windowStart,
                            endTimestamp = entry.placeEnd ?: entry.windowEnd,
                            kind = "visit",
                            title = entry.place,
                        ),
                    )
                }
            }
        }
        all.distinctBy { Triple(it.timestamp, it.latitude, it.longitude) }.sortedBy { it.timestamp }
    }

    Column(modifier = modifier, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (points.size >= 2) {
            Surface(
                color = palette.surface,
                shape = RoundedCornerShape(16.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .height(200.dp)
                    .border(0.75.dp, palette.line, RoundedCornerShape(16.dp)),
            ) {
                Canvas(modifier = Modifier.fillMaxSize().padding(22.dp)) {
                    // Aspect-corrected equirectangular/Mercator projection using cos(midLat) so routes aren't skewed.
                    val midLatRad = points.map { it.latitude }.average() * (PI / 180.0)
                    val lonScale = cos(midLatRad).coerceAtLeast(0.15)
                    val projected = points.map { pt -> (pt.longitude * lonScale) to pt.latitude }
                    val minX = projected.minOf { it.first }
                    val maxX = projected.maxOf { it.first }
                    val minY = projected.minOf { it.second }
                    val maxY = projected.maxOf { it.second }
                    val spanX = (maxX - minX).coerceAtLeast(0.0005)
                    val spanY = (maxY - minY).coerceAtLeast(0.0005)
                    val scale = minOf(size.width / spanX.toFloat(), size.height / spanY.toFloat())
                    val offsetX = (size.width - spanX.toFloat() * scale) / 2f
                    val offsetY = (size.height - spanY.toFloat() * scale) / 2f

                    // Subtle coordinate grid background.
                    val gridColor = palette.line.copy(alpha = 0.45f)
                    for (i in 1..3) {
                        val gx = size.width * i / 4f
                        val gy = size.height * i / 4f
                        drawLine(gridColor, Offset(gx, 0f), Offset(gx, size.height), strokeWidth = 1f)
                        drawLine(gridColor, Offset(0f, gy), Offset(size.width, gy), strokeWidth = 1f)
                    }

                    val mapped = projected.map { (px, py) ->
                        Offset(
                            x = offsetX + ((px - minX).toFloat() * scale),
                            y = offsetY + ((maxY - py).toFloat() * scale),
                        )
                    }
                    val path = Path().apply {
                        moveTo(mapped.first().x, mapped.first().y)
                        for (i in 1 until mapped.size) {
                            val prev = mapped[i - 1]
                            val cur = mapped[i]
                            val mid = Offset((prev.x + cur.x) / 2f, (prev.y + cur.y) / 2f)
                            quadraticTo(prev.x, prev.y, mid.x, mid.y)
                        }
                        lineTo(mapped.last().x, mapped.last().y)
                    }
                    drawPath(
                        path = path,
                        color = palette.ink.copy(alpha = 0.65f),
                        style = Stroke(width = 4.5f, cap = StrokeCap.Round, join = StrokeJoin.Round),
                    )
                    mapped.forEachIndexed { idx, offset ->
                        val isEnd = idx == 0 || idx == mapped.lastIndex
                        drawCircle(
                            color = palette.canvas,
                            radius = if (isEnd) 11f else 7f,
                            center = offset,
                        )
                        drawCircle(
                            color = if (isEnd) palette.ink else palette.muted,
                            radius = if (isEnd) 8f else 4.5f,
                            center = offset,
                        )
                    }
                }
            }
        }
        LazyColumn(
            modifier = Modifier.fillMaxWidth().weight(1f),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            items(points) { pt ->
                val range = if (pt.endTimestamp != null && pt.endTimestamp > pt.timestamp) {
                    formatWindowRange(pt.timestamp, pt.endTimestamp)
                } else {
                    Instant.ofEpochMilli((pt.timestamp * 1_000).toLong())
                        .atZone(ZoneId.systemDefault())
                        .format(DateTimeFormatter.ofPattern("HH:mm"))
                }
                val coords = String.format(Locale.US, "%.4f, %.4f", pt.latitude, pt.longitude)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(12.dp))
                        .clickable {
                            val label = URLEncoder.encode(pt.title ?: active.place ?: "MoMo", "UTF-8")
                            val uri = "geo:${pt.latitude},${pt.longitude}?q=${pt.latitude},${pt.longitude}($label)".toUri()
                            runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, uri)) }
                        }
                        .padding(horizontal = 8.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Icon(Icons.Filled.LocationOn, contentDescription = null, tint = palette.ink, modifier = Modifier.size(18.dp))
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = pt.title?.takeIf { it.isNotBlank() } ?: coords,
                            style = MoMoType.menu,
                            color = palette.ink,
                        )
                        Text(
                            text = "$range · $coords",
                            style = MoMoType.caption,
                            color = palette.muted,
                        )
                    }
                }
                HorizontalDivider(color = palette.line)
            }
        }
    }
}

private fun formatWindowRange(startSec: Double, endSec: Double): String {
    val fmt = DateTimeFormatter.ofPattern("HH:mm")
    val start = Instant.ofEpochMilli((startSec * 1_000).toLong()).atZone(ZoneId.systemDefault()).format(fmt)
    val end = Instant.ofEpochMilli((endSec * 1_000).toLong()).atZone(ZoneId.systemDefault()).format(fmt)
    return "$start–$end"
}
