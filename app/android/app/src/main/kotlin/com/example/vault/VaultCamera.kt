package com.example.vault

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.ImageDecoder
import android.hardware.camera2.CaptureRequest
import android.hardware.display.DisplayManager
import android.location.Location
import android.location.LocationManager
import android.media.MediaFormat
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.MediaStore
import android.provider.Settings
import android.view.OrientationEventListener
import android.view.Surface
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.OptIn
import androidx.camera.camera2.interop.Camera2CameraControl
import androidx.camera.camera2.interop.CaptureRequestOptions
import androidx.camera.camera2.interop.ExperimentalCamera2Interop
import androidx.camera.core.AspectRatio
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraState
import androidx.camera.core.ImageCapture
import androidx.camera.core.ImageCaptureException
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.SurfaceRequest
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.video.ExperimentalMimeTypeApi
import androidx.camera.video.FallbackStrategy
import androidx.camera.video.FileOutputOptions
import androidx.camera.video.Quality
import androidx.camera.video.QualitySelector
import androidx.camera.video.Recorder
import androidx.camera.video.Recording
import androidx.camera.video.VideoCapture
import androidx.camera.video.VideoRecordEvent
import androidx.core.content.ContextCompat
import androidx.core.location.LocationListenerCompat
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.io.InputStream
import java.nio.ByteBuffer
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

/**
 * The in-vault camera, for `lib/src/features/camera/vault_camera.dart`.
 *
 * What it captures never touches storage unencrypted. CameraX hands over a
 * photo as a JPEG in memory, which is streamed into the Rust core, and a
 * video one encoded frame at a time ([VaultMuxer]). Nothing goes to
 * MediaStore, a temp file or Dart; Dart gets only the new item's id. Photos of
 * a document's pages wait in Rust's memory until the scan is saved. No name,
 * location or exception text is logged or sent in an error.
 */
internal class VaultCamera(
    private val activity: FragmentActivity,
    messenger: BinaryMessenger,
    private val textures: TextureRegistry,
) {
    private val channel = MethodChannel(messenger, "vaultberry/camera")
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()

    /** Everything that exists only while the camera is open. */
    private inner class Session(
        val provider: ProcessCameraProvider,
        val album: String?,
        val keepLocation: Boolean,
        val front: Boolean,
        /** The call to open, until it is answered. */
        var opening: MethodChannel.Result?,
    ) {
        val texture = textures.createSurfaceProducer()
        lateinit var camera: Camera
        lateinit var preview: Preview
        var photo: ImageCapture? = null
        var video: VideoCapture<Recorder>? = null

        /** Makes the muxer for the next recording. */
        var muxer: VaultMuxer? = null
        var recording: Recording? = null
        var location: Location? = null
        var ended = false

        fun hasCamera() = ::camera.isInitialized
    }

    private var session: Session? = null

    /** Counts calls to open and close, so that a slow open can tell it is no longer wanted. */
    private var generation = 0
    private var permissionResult: MethodChannel.Result? = null

    private val askPermission = activity.registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) { granted ->
        // For the location, the approximate one is enough.
        permissionResult?.success(granted.values.any { it })
        permissionResult = null
    }

    init {
        channel.setMethodCallHandler(::handle)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        close()
        worker.shutdown()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "request" -> request(call.arguments as? String, result)
            "openSettings" -> {
                val app = Uri.fromParts("package", activity.packageName, null)
                activity.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, app))
                result.success(null)
            }
            "open" -> open(
                front = call.argument<Boolean>("front") == true,
                video = call.argument<Boolean>("video") == true,
                keepLocation = call.argument<Boolean>("keepLocation") == true,
                album = call.argument<String>("albumId"),
                result,
            )
            "close" -> {
                close()
                result.success(null)
            }
            "takePhoto" -> takePhoto(call.argument<String>("flash"), result)
            "scanPage" -> scanPage(call.argument<String>("flash"), result)
            "record" -> record(result)
            "stopRecording" -> {
                session?.recording?.stop()
                result.success(null)
            }
            "sharedMediaCount" -> worker.execute {
                val count = runCatching(::sharedMediaCount).getOrNull()
                main.post { result.success(count) }
            }
            else -> result.notImplemented()
        }
    }

    // ---- permissions ----

    private fun granted(permission: String) =
        ContextCompat.checkSelfPermission(activity, permission) == PackageManager.PERMISSION_GRANTED

    private fun request(what: String?, result: MethodChannel.Result) {
        val permissions = when (what) {
            "camera" -> arrayOf(Manifest.permission.CAMERA)
            "microphone" -> arrayOf(Manifest.permission.RECORD_AUDIO)
            else -> LOCATION_PERMISSIONS
        }
        when {
            permissions.any(::granted) -> result.success(true)
            permissionResult != null -> result.error("busy", null, null)
            else -> {
                permissionResult = result
                askPermission.launch(permissions)
            }
        }
    }

    // ---- preview ----

    private fun open(
        front: Boolean,
        video: Boolean,
        keepLocation: Boolean,
        album: String?,
        result: MethodChannel.Result,
    ) {
        close()
        val current = generation
        if (!granted(Manifest.permission.CAMERA)) {
            result.error("denied", null, null)
            return
        }
        val future = ProcessCameraProvider.getInstance(activity)
        future.addListener({
            if (current != generation) {
                result.error("closed", null, null)
                return@addListener
            }
            try {
                start(future.get(), front, video, keepLocation, album, result)
            } catch (e: Exception) {
                // No camera, or it is not available to us.
                session?.opening = null
                close()
                result.error("unavailable", null, null)
            }
        }, ContextCompat.getMainExecutor(activity))
    }

    private fun start(
        provider: ProcessCameraProvider,
        wantFront: Boolean,
        video: Boolean,
        keepLocation: Boolean,
        album: String?,
        result: MethodChannel.Result,
    ) {
        val hasFront = provider.hasCamera(CameraSelector.DEFAULT_FRONT_CAMERA)
        val hasBack = provider.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)
        val front = hasFront && (wantFront || !hasBack)
        val s = Session(provider, album, keepLocation, front, result)
        session = s

        val shape = if (video) AspectRatio.RATIO_16_9 else AspectRatio.RATIO_4_3
        val size = ResolutionSelector.Builder()
            .setAspectRatioStrategy(
                AspectRatioStrategy(shape, AspectRatioStrategy.FALLBACK_RULE_AUTO),
            )
            .build()
        s.preview = Preview.Builder()
            .setResolutionSelector(size)
            .setTargetRotation(displayRotation())
            .build()
        s.preview.setSurfaceProvider { request ->
            show(s, request) { view ->
                val opening = s.opening
                s.opening = null
                if (opening == null) {
                    channel.invokeMethod("view", view)
                } else {
                    opening.success(view + mapOf("canSwitch" to (hasFront && hasBack)))
                }
            }
        }
        val capture = if (video) {
            videoCapture(s).also { s.video = it }
        } else {
            ImageCapture.Builder()
                .setResolutionSelector(size)
                .setTargetRotation(displayRotation())
                .build()
                .also { s.photo = it }
        }
        val lens = if (front) {
            CameraSelector.DEFAULT_FRONT_CAMERA
        } else {
            CameraSelector.DEFAULT_BACK_CAMERA
        }
        provider.unbindAll()
        s.camera = provider.bindToLifecycle(activity, lens, s.preview, capture)
        s.camera.cameraInfo.cameraState.observe(activity) { state ->
            // Errors CameraX recovers from by itself are not shown.
            if (state.error?.type != CameraState.ErrorType.CRITICAL || s !== session) return@observe
            val opening = s.opening
            s.opening = null
            if (opening == null) {
                channel.invokeMethod("failed", null)
            } else {
                opening.error("unavailable", null, null)
            }
        }
        orientation.enable()
        displays.registerDisplayListener(displayListener, main)
        if (keepLocation) startLocating(s)
    }

    /** Connects the preview to Flutter's texture and reports how to show it. */
    private fun show(s: Session, request: SurfaceRequest, onView: (Map<String, Any>) -> Unit) {
        if (s.ended) {
            request.willNotProvideSurface()
            return
        }
        val resolution = request.resolution
        s.texture.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceAvailable() = Unit // CameraX asks again by itself

            override fun onSurfaceCleanup() {
                request.invalidate()
            }
        })
        val executor = ContextCompat.getMainExecutor(activity)
        request.setTransformationInfoListener(executor) { info ->
            if (s !== session) return@setTransformationInfoListener
            val upright = s.texture.handlesCropAndRotation() && info.hasCameraTransform()
            // Some Flutter surfaces already turn the picture to the phone's
            // natural orientation, and mirror the front camera. For the
            // others the app has to do all of it.
            val turn = if (upright) 360 - degrees(displayRotation()) else info.rotationDegrees
            val mirror = when {
                upright -> false
                info.hasCameraTransform() -> s.front
                else -> info.isMirroring
            }
            onView(
                mapOf(
                    "texture" to s.texture.id(),
                    "width" to resolution.width,
                    "height" to resolution.height,
                    // A surface that turned the picture also swapped its sides.
                    "swapped" to (upright && s.camera.cameraInfo.sensorRotationDegrees % 180 != 0),
                    "quarterTurns" to turn / 90 % 4,
                    "mirror" to mirror,
                ),
            )
        }
        s.texture.setSize(resolution.width, resolution.height)
        val surface = s.texture.getForcedNewSurface()
        request.provideSurface(surface, executor) { surface.release() }
    }

    private fun close() {
        generation++
        val s = session ?: return
        session = null
        s.ended = true
        s.opening?.error("closed", null, null)
        s.recording?.stop()
        orientation.disable()
        displays.unregisterDisplayListener(displayListener)
        locations?.removeUpdates(locationListener)
        if (s.hasCamera()) s.camera.cameraInfo.cameraState.removeObservers(activity)
        s.provider.unbindAll()
        s.texture.release()
    }

    // ---- rotation ----

    private val displays =
        activity.getSystemService(Context.DISPLAY_SERVICE) as DisplayManager

    private fun displayRotation() = ContextCompat.getDisplayOrDefault(activity).rotation

    private fun degrees(rotation: Int) = when (rotation) {
        Surface.ROTATION_90 -> 90
        Surface.ROTATION_180 -> 180
        Surface.ROTATION_270 -> 270
        else -> 0
    }

    /** The preview follows the screen. */
    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(id: Int) = Unit

        override fun onDisplayRemoved(id: Int) = Unit

        override fun onDisplayChanged(id: Int) {
            session?.preview?.targetRotation = displayRotation()
        }
    }

    /** What is captured follows the phone, even if the screen is locked to portrait. */
    private val orientation = object : OrientationEventListener(activity) {
        override fun onOrientationChanged(degrees: Int) {
            if (degrees == ORIENTATION_UNKNOWN) return
            // The phone turned clockwise means the picture turned the other way.
            val rotation = when (degrees) {
                in 45 until 135 -> Surface.ROTATION_270
                in 135 until 225 -> Surface.ROTATION_180
                in 225 until 315 -> Surface.ROTATION_90
                else -> Surface.ROTATION_0
            }
            session?.photo?.targetRotation = rotation
            session?.video?.targetRotation = rotation
        }
    }

    // ---- photo ----

    /** Replies with the new item's id. */
    private fun takePhoto(flash: String?, result: MethodChannel.Result) {
        val vault = VaultNative.session()
        capture(flash, result, { image, s -> store(image, s, vault) }) { reply(result, it) }
    }

    /** Replies with the new page's id. */
    private fun scanPage(flash: String?, result: MethodChannel.Result) {
        val vault = VaultNative.session()
        capture(flash, result, { image, _ -> addPage(image, vault) }) { reply ->
            when {
                reply != null && reply >= 0 -> result.success(reply)
                reply == -VaultNative.LOCKED -> result.error("locked", null, null)
                else -> result.error("failed", null, null)
            }
        }
    }

    /** Takes a photo, gives it to [use] on the worker, and its result to [onDone]. */
    private fun <T : Any> capture(
        flash: String?,
        result: MethodChannel.Result,
        use: (ImageProxy, Session) -> T,
        onDone: (T?) -> Unit,
    ) {
        val s = session
        val capture = s?.photo
        if (capture == null) {
            result.error("closed", null, null)
            return
        }
        capture.flashMode = when (flash) {
            "on" -> ImageCapture.FLASH_MODE_ON
            "auto" -> ImageCapture.FLASH_MODE_AUTO
            else -> ImageCapture.FLASH_MODE_OFF
        }
        capture.takePicture(worker, object : ImageCapture.OnImageCapturedCallback() {
            override fun onCaptureSuccess(image: ImageProxy) {
                // Closing it gives the only copy of the JPEG back to Android.
                val reply = runCatching { image.use { use(it, s) } }.getOrNull()
                main.post { onDone(reply) }
            }

            override fun onError(exception: ImageCaptureException) {
                main.post { result.error("failed", null, null) }
            }
        })
    }

    private fun store(image: ImageProxy, s: Session, vault: Long): String {
        val jpeg = image.planes[0].buffer
        jpeg.rewind()
        val preview = Previews.ofPhoto { ImageDecoder.createSource(jpeg.duplicate()) }
        try {
            val now = System.currentTimeMillis()
            return VaultNative.importStream(
                vault,
                BufferInput(jpeg),
                name("IMG", now, "jpg"),
                VaultNative.KIND_PHOTO,
                now / 1000,
                s.album,
                preview,
                stripLocation = !s.keepLocation,
            )
        } finally {
            preview?.fill(0)
        }
    }

    private fun addPage(image: ImageProxy, vault: Long): Int {
        val jpeg = image.planes[0].buffer
        jpeg.rewind()
        val photo = Previews.ofDocument { ImageDecoder.createSource(jpeg.duplicate()) }
            ?: ByteArray(jpeg.remaining()).also(jpeg::get)
        try {
            return VaultNative.addScanPage(vault, photo)
        } finally {
            photo.fill(0)
        }
    }

    private fun name(prefix: String, time: Long, extension: String): String {
        val stamp = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.ROOT).format(Date(time))
        return "${prefix}_$stamp.$extension"
    }

    /** Replies with an item's id, or why there is none. */
    private fun reply(result: MethodChannel.Result, reply: String?) = when {
        reply != null && VaultNative.isId(reply) -> result.success(reply)
        reply == VaultNative.LOCKED.toString() -> result.error("locked", null, null)
        else -> result.error("failed", null, null)
    }

    private class BufferInput(private val buffer: ByteBuffer) : InputStream() {
        override fun read(): Int = if (buffer.hasRemaining()) buffer.get().toInt() and 0xFF else -1

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (len == 0) return 0
            if (!buffer.hasRemaining()) return -1
            val n = minOf(len, buffer.remaining())
            buffer.get(b, off, n)
            return n
        }
    }

    // ---- video ----

    @SuppressLint("RestrictedApi") // setMuxerFactory; see VaultMuxer
    @OptIn(ExperimentalMimeTypeApi::class)
    private fun videoCapture(s: Session): VideoCapture<Recorder> {
        val recorder = Recorder.Builder()
            .setQualitySelector(
                QualitySelector.fromOrderedList(
                    listOf(Quality.FHD, Quality.HD, Quality.SD),
                    FallbackStrategy.lowerQualityOrHigherThan(Quality.SD),
                ),
            )
            .setVideoMimeType(MediaFormat.MIMETYPE_VIDEO_AVC)
            .setAudioMimeType(MediaFormat.MIMETYPE_AUDIO_AAC)
            .setMuxerFactory { checkNotNull(s.muxer) }
            .build()
        return VideoCapture.Builder(recorder).setTargetRotation(displayRotation()).build()
    }

    /** Replies when the recording has ended and is in the vault. */
    @SuppressLint("MissingPermission") // checked with granted()
    private fun record(result: MethodChannel.Result) {
        val s = session
        val recorder = s?.video?.output
        if (recorder == null || s.recording != null) {
            result.error("closed", null, null)
            return
        }
        val now = System.currentTimeMillis()
        val muxer = VaultMuxer(VaultNative.session(), name("VID", now, "mp4"), now / 1000, s.album)
        s.muxer = muxer
        // The recorder wants a file. VaultMuxer never creates it; the path
        // only tells the recorder which disk to check for free space.
        val nowhere = FileOutputOptions.Builder(File(activity.filesDir, "unused"))
            .setLocation(s.location?.takeIf(::fresh))
            .build()
        val pending = recorder.prepareRecording(activity, nowhere)
        if (granted(Manifest.permission.RECORD_AUDIO)) pending.withAudioEnabled()
        s.recording = pending.start(worker) { event ->
            when (event) {
                is VideoRecordEvent.Start -> main.post { channel.invokeMethod("recording", null) }
                is VideoRecordEvent.Finalize -> {
                    // Whatever ended it, what is in the vault is a complete video.
                    val reply = muxer.reply
                    if (reply != null && VaultNative.isId(reply)) addThumbnail(reply)
                    main.post {
                        s.recording = null
                        reply(result, reply)
                    }
                }
            }
        }
    }

    /** From the video in the vault, since there is no picture before that. */
    private fun addThumbnail(id: String) {
        val size = VaultNative.itemSize(id)
        if (size <= 0) return
        val preview = Previews.ofVideo { it.setDataSource(VaultSource(id, size)) } ?: return
        VaultNative.setThumbnail(id, preview)
        preview.fill(0)
    }

    // ---- location ----

    private val locations = activity.getSystemService(Context.LOCATION_SERVICE)
        as? LocationManager

    private val locationListener = object : LocationListenerCompat {
        override fun onLocationChanged(location: Location) {
            session?.let { use(it, location) }
        }

        // Android before 11 calls these, and has no defaults for them.
        override fun onStatusChanged(provider: String, status: Int, extras: Bundle?) = Unit

        override fun onProviderEnabled(provider: String) = Unit

        override fun onProviderDisabled(provider: String) = Unit
    }

    /** Only while the camera is open, and only if the user asked for it. */
    @SuppressLint("MissingPermission") // checked with granted()
    private fun startLocating(s: Session) {
        val manager = locations ?: return
        if (LOCATION_PERMISSIONS.none(::granted)) return
        for (provider in manager.getProviders(true)) {
            // One of them may need the precise permission that we don't have.
            runCatching {
                manager.getLastKnownLocation(provider)?.takeIf(::fresh)?.let { use(s, it) }
                manager.requestLocationUpdates(
                    provider, LOCATION_INTERVAL_MS, 0f, locationListener, Looper.getMainLooper(),
                )
            }
        }
    }

    private fun fresh(location: Location) =
        SystemClock.elapsedRealtimeNanos() - location.elapsedRealtimeNanos < LOCATION_MAX_AGE_NS

    /** The camera itself writes it into the next photos. */
    @OptIn(ExperimentalCamera2Interop::class)
    private fun use(s: Session, location: Location) {
        val better = s.location?.let {
            !fresh(it) || !it.hasAccuracy() || location.accuracy <= it.accuracy * 2
        } ?: true
        if (!better) return
        s.location = location
        if (s.photo == null) return
        Camera2CameraControl.from(s.camera.cameraControl).setCaptureRequestOptions(
            CaptureRequestOptions.Builder()
                .setCaptureRequestOption(CaptureRequest.JPEG_GPS_LOCATION, location)
                .build(),
        )
    }

    // ---- for the integration test ----

    /**
     * How many photos, videos and files this app has in shared storage.
     * Android lets an app see its own without any permission.
     */
    private fun sharedMediaCount(): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return 0
        val everything = MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL)
        val mine = "${MediaStore.MediaColumns.OWNER_PACKAGE_NAME} = ?"
        return activity.contentResolver.query(
            everything,
            arrayOf(MediaStore.MediaColumns._ID),
            mine,
            arrayOf(activity.packageName),
            null,
        )?.use { it.count } ?: throw IllegalStateException()
    }

    private companion object {
        val LOCATION_PERMISSIONS = arrayOf(
            Manifest.permission.ACCESS_FINE_LOCATION,
            Manifest.permission.ACCESS_COARSE_LOCATION,
        )
        const val LOCATION_INTERVAL_MS = 5_000L
        const val LOCATION_MAX_AGE_NS = 2 * 60 * 1_000_000_000L
    }
}
