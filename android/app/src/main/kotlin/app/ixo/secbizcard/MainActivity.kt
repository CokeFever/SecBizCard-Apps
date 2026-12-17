package app.ixo.secbizcard

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

import org.opencv.android.OpenCVLoader
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val CHANNEL_HCE = "app.ixo.secbizcard/hce"
    private val CHANNEL_OPENCV = "app.ixo.secbizcard/opencv"
    private val ocvProcessor = OpenCVProcessor()
    private val ocvExecutor = Executors.newSingleThreadExecutor()

    override fun onDestroy() {
        ocvExecutor.shutdown()
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        if (OpenCVLoader.initDebug()) {
            android.util.Log.i("SecBizCard", "OpenCV loaded successfully")
        } else {
            android.util.Log.e("SecBizCard", "OpenCV initialization failed!")
        }

        super.configureFlutterEngine(flutterEngine)
        
        // HCE Channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_HCE).setMethodCallHandler { call, result ->
            if (call.method == "setSharingUrl") {
                val url = call.argument<String>("url")
                if (url != null) {
                    HostCardEmulatorService.setSharingUrl(url)
                    result.success(null)
                } else {
                    result.error("INVALID_ARGUMENT", "URL is null", null)
                }
            } else {
                result.notImplemented()
            }
        }

        // OpenCV Channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_OPENCV).setMethodCallHandler { call, result ->
            if (call.method == "processCard") {
                val inputPath = call.argument<String>("inputPath")
                val outputPath = call.argument<String>("outputPath")
                val isVertical = call.argument<Boolean>("isVertical") ?: false
                @Suppress("UNCHECKED_CAST")
                val guideRect = call.argument<Map<String, Double>>("guideRect")
                @Suppress("UNCHECKED_CAST")
                val imageGuideRect = call.argument<Map<String, Double>>("imageGuideRect")
                val previewAspectUsed = call.argument<Double>("previewAspectUsed")
                val tuning = call.argument<Map<*, *>>("tuning")

                if (inputPath != null && outputPath != null) {
                    ocvExecutor.execute {
                        try {
                            // New args (imageGuideRect, previewAspectUsed) sit in
                            // positions 5-6, before tuning — see OpenCVProcessor
                            // signature. The differing types make a wrong-slot order a
                            // compile error (the intended guardrail).
                            val resultMap = ocvProcessor.processBusinessCard(
                                inputPath, outputPath, isVertical, guideRect,
                                imageGuideRect, previewAspectUsed, tuning
                            )
                            val success = resultMap["success"] as Boolean
                            runOnUiThread {
                                if (success) {
                                    result.success(resultMap)
                                } else {
                                    result.error("PROCESSING_FAILED", "Could not detect card or process image", null)
                                }
                            }
                        } catch (e: Exception) {
                            runOnUiThread {
                                result.error("PROCESSING_ERROR", e.message ?: "Unexpected OpenCV error", null)
                            }
                        }
                    }
                } else {
                    result.error("INVALID_ARGUMENT", "Path is null", null)
                }
            } else if (call.method == "manualCrop") {
                val inputPath = call.argument<String>("inputPath")
                val outputPath = call.argument<String>("outputPath")
                val points = call.argument<List<Double>>("points")
                val isVertical = call.argument<Boolean>("isVertical") ?: false
                val tuning = call.argument<Map<*, *>>("tuning")
                
                if (inputPath != null && outputPath != null && points != null) {
                    ocvExecutor.execute {
                        try {
                            val success = ocvProcessor.manualCrop(inputPath, points, outputPath, isVertical, tuning)
                            runOnUiThread {
                                result.success(success)
                            }
                        } catch (e: Exception) {
                            runOnUiThread {
                                result.error("PROCESSING_ERROR", e.message ?: "Unexpected OpenCV error", null)
                            }
                        }
                    }
                } else {
                    result.error("INVALID_ARGUMENT", "Args missing", null)
                }
            } else {
                result.notImplemented()
            }
        }
    }
}
