package app.ixo.secbizcard

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import org.opencv.android.Utils
import org.opencv.core.*
import org.opencv.imgproc.Imgproc
import java.io.File
import java.io.FileOutputStream
import java.util.ArrayList
import kotlin.math.abs
import kotlin.math.acos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/**
 * Business-card detection + perspective correction.
 *
 * OpenCV is used only to PRODUCE candidate quadrilaterals. The candidate is
 * chosen and validated by the shared geometric scoring model documented in
 * docs/card_detection_scoring.md, which is implemented identically on iOS
 * (AppDelegate.swift). A business card is a rigid rectangle, so under camera
 * perspective it stays a convex quad with near-90° corners and roughly
 * parallel opposite edges — CardScoring exploits exactly that.
 */
class OpenCVProcessor {

    // ---- Shared scoring constants (MUST match AppDelegate.swift) -----------
    // These are the BUILT-IN DEFAULTS. They can be overridden per-invocation by
    // a `tuning` map passed from Dart (Firebase Remote Config, route A). Any key
    // absent from the map falls back to the default here, so behavior is
    // identical to the shipped build when no tuning is supplied.
    private object S {
        const val CARD_ASPECT_RATIO = 1.586
        const val ANGLE_TOLERANCE_DEG = 35.0
        const val MIN_AREA_RATIO = 0.10
        const val MAX_AREA_RATIO = 0.99
        const val PARALLEL_TOLERANCE_DEG = 25.0
        const val MIN_ACCEPT_SCORE = 0.55
        const val W_ANGLE = 0.40
        const val W_PARALLEL = 0.20
        const val W_ASPECT = 0.15
        const val W_AREA = 0.10
        const val W_GUIDE = 0.15
        const val CANNY_LOW_A = 75.0
        const val CANNY_HIGH_A = 200.0
        const val CANNY_LOW_B = 30.0
        const val CANNY_HIGH_B = 120.0
    }

    /**
     * Per-invocation resolved tuning. Populated from the optional `tuning` map
     * (keys match `CardDetectionConfig` in Dart). Missing keys keep the S
     * default, so an empty/absent map reproduces the shipped behavior exactly.
     */
    private class Tuning(private val map: Map<*, *>?) {
        private fun d(key: String, def: Double): Double {
            val v = map?.get(key)
            return when (v) {
                is Double -> v
                is Float -> v.toDouble()
                is Int -> v.toDouble()
                is Number -> v.toDouble()
                else -> def
            }
        }
        private fun b(key: String, def: Boolean): Boolean {
            val v = map?.get(key)
            return v as? Boolean ?: def
        }

        val cardAspectRatio = d("cardAspectRatio", S.CARD_ASPECT_RATIO)
        val angleToleranceDeg = d("angleToleranceDeg", S.ANGLE_TOLERANCE_DEG)
        val minAreaRatio = d("minAreaRatio", S.MIN_AREA_RATIO)
        val maxAreaRatio = d("maxAreaRatio", S.MAX_AREA_RATIO)
        val parallelToleranceDeg = d("parallelToleranceDeg", S.PARALLEL_TOLERANCE_DEG)
        val minAcceptScore = d("minAcceptScore", S.MIN_ACCEPT_SCORE)
        val wAngle = d("wAngle", S.W_ANGLE)
        val wParallel = d("wParallel", S.W_PARALLEL)
        val wAspect = d("wAspect", S.W_ASPECT)
        val wArea = d("wArea", S.W_AREA)
        val wGuide = d("wGuide", S.W_GUIDE)
        val cannyLowA = d("cannyLowA", S.CANNY_LOW_A)
        val cannyHighA = d("cannyHighA", S.CANNY_HIGH_A)
        val cannyLowB = d("cannyLowB", S.CANNY_LOW_B)
        val cannyHighB = d("cannyHighB", S.CANNY_HIGH_B)

        // Gradual-rollout flag. useCentroidCornerSort defaults ON: it fixes the
        // tilted-card corner mislabeling bug and is the new default behavior;
        // the flag lets it be turned OFF (back to legacy x+y) from the console
        // as an emergency rollback. See docs/card_detection_scoring.md.
        val useCentroidCornerSort = b("useCentroidCornerSort", true)

        // Guide+25% pre-crop (route A). usePrecrop defaults ON; it runs edge
        // detection on the guide region (expanded by precropMarginRatio) FIRST,
        // then falls back to full-image detection on a miss. The mandatory
        // full-image fallback makes ON-by-default unable to regress detection.
        // Flip OFF from the console as a remote kill-switch. See
        // docs/card_detection_scoring.md.
        val usePrecrop = b("usePrecrop", true)
        val precropMarginRatio = d("precropMarginRatio", 0.25)

        // STATE 2 guide-crop fallback margin (+20% per side by default). When
        // card-edge detection fails, the saved/OCR image is the guide region
        // expanded by THIS fraction (not the full frame). Distinct from
        // precropMarginRatio (detection ROI). See docs/card_detection_scoring.md.
        val fallbackGuideMarginRatio = d("fallbackGuideMarginRatio", 0.20)

        // PREVIEW-ONLY knobs (SCOPE FENCE: these feed the _preview JPEG ONLY —
        // the user-visible "original scan". They MUST NEVER be read in the
        // OCR-input write path, which stays brightness-free contrast-only). The
        // preview image exists so we could drop the washout-causing brightness
        // bump from the OCR input without the stored scan looking flat.
        //  - previewContrast: contrast multiplier for the preview (default 1.2,
        //    range-clamped in Dart to [1.0, 2.0]). NO brightness offset.
        //  - previewEnhanceEnabled: when false, the preview is a plain copy of
        //    the clean crop (no contrast) — a remote rollback kill-switch.
        val previewContrast = d("previewContrast", 1.2)
        val previewEnhanceEnabled = b("previewEnhanceEnabled", true)
    }

    fun processBusinessCard(
        inputPath: String,
        outputPath: String,
        isVertical: Boolean,
        guideRect: Map<String, Double>? = null,
        imageGuideRect: Map<String, Double>? = null,
        previewAspectUsed: Double? = null,
        tuningMap: Map<*, *>? = null,
    ): Map<String, Any> {
        val resultData = HashMap<String, Any>()
        val t = Tuning(tuningMap)
        try {
            val src = loadMatWithExif(inputPath) ?: throw Exception("Failed to load")
            val originalWidth = src.cols()
            val originalHeight = src.rows()

            // Capture/preview aspect-divergence guard (capture-aspect guard).
            // The Dart transform assumes the captured photo's aspect equals the
            // orientation-free sensor ratio it sent as previewAspectUsed. Both
            // sides are orientation-free (max/min), so compare directly; a
            // divergence is logged once and surfaced in the result map. The 25%
            // margin + full-image fallback bound the worst case to "no worse
            // than today" even when it diverges.
            var aspectMismatch = false
            if (previewAspectUsed != null && originalWidth > 0 && originalHeight > 0) {
                val captureAspect =
                    max(originalWidth, originalHeight).toDouble() /
                        min(originalWidth, originalHeight)
                if (abs(captureAspect - previewAspectUsed) > 0.02) {
                    android.util.Log.w(
                        "SecBizCard",
                        "precrop: capture/preview aspect divergence " +
                            "capture=$captureAspect preview=$previewAspectUsed",
                    )
                    aspectMismatch = true
                }
            }

            val maxDim = 1000.0
            val scale = if (src.cols() > maxDim || src.rows() > maxDim) {
                min(maxDim / src.cols(), maxDim / src.rows())
            } else {
                1.0
            }

            val resized = Mat()
            Imgproc.resize(src, resized, Size(), scale, scale, Imgproc.INTER_AREA)

            val imgArea = (resized.rows() * resized.cols()).toDouble()

            // Guide rect in RESIZED image pixels (from normalized 0..1 input).
            val guide: Rect? = guideRect?.let {
                val l = (it["left"] ?: 0.0) * resized.cols()
                val t = (it["top"] ?: 0.0) * resized.rows()
                val w = (it["width"] ?: 0.0) * resized.cols()
                val h = (it["height"] ?: 0.0) * resized.rows()
                Rect(l.toInt(), t.toInt(), w.toInt(), h.toInt())
            }

            // Detect on a (sub-)region: collect candidates, translate their
            // ROI-local corners into FULL resized-image coords via roiOffset
            // BEFORE scoring, so guide IoU + areaRatio stay in the same frame
            // as today (imgArea is always the FULL resized area). Returns the
            // best quad (in full resized coords) and its score.
            val detect = fun(roi: Mat, roiOffset: Point): Pair<Array<Point>?, Double> {
                val cands = collectCandidates(roi, t)
                var bq: Array<Point>? = null
                var bs = 0.0
                for (q in cands) {
                    val qFull = Array(q.size) { Point(q[it].x + roiOffset.x, q[it].y + roiOffset.y) }
                    val s = scoreQuad(qFull, imgArea, guide, t)
                    if (s > bs) { bs = s; bq = qFull }
                }
                return Pair(bq, bs)
            }

            var bestQuad: Array<Point>? = null
            var bestScore = 0.0

            // STAGE 1: pre-crop ROI (guide + margin), only if enabled & present.
            if (t.usePrecrop && imageGuideRect != null) {
                val roiRect = expandAndClamp(
                    imageGuideRect, resized.cols(), resized.rows(), t.precropMarginRatio,
                )
                if (roiRect.width > 0 && roiRect.height > 0) {
                    val roi = Mat(resized, roiRect) // submat view; no copy
                    val (bq, bs) = detect(roi, Point(roiRect.x.toDouble(), roiRect.y.toDouble()))
                    bestQuad = bq
                    bestScore = bs
                } else {
                    android.util.Log.d("SecBizCard", "precrop: empty ROI, skipping stage 1")
                }
            }

            // STAGE 2: full-image detection if pre-crop missed (or was off).
            if (bestQuad == null || bestScore < t.minAcceptScore) {
                val (bq, bs) = detect(resized, Point(0.0, 0.0))
                if (bs > bestScore) { bestScore = bs; bestQuad = bq }
            }

            if (bestQuad != null && bestScore >= t.minAcceptScore) {
                // Scale corners back to original resolution.
                val scaledPoints = ArrayList<Double>()
                val origCorners = arrayOfNulls<Point>(4)
                for (i in bestQuad.indices) {
                    val x = bestQuad[i].x / scale
                    val y = bestQuad[i].y / scale
                    origCorners[i] = Point(x, y)
                    scaledPoints.add(x)
                    scaledPoints.add(y)
                }

                val cardContour = MatOfPoint2f(*origCorners.map { it!! }.toTypedArray())
                val result = warpPerspective(src, cardContour, t.useCentroidCornerSort)
                // OCR-INPUT image: contrast-only (NO brightness) — see enhanceImage.
                var processed = enhanceImage(result)
                // PREVIEW image: the SAME clean warp, oriented identically, but
                // enhanced only for display (preview knobs). Kept separate so
                // the OCR bytes never gain the preview's contrast/offset.
                var previewClean = result

                if (isVertical) {
                    if (processed.cols() > processed.rows()) {
                        Core.rotate(processed, processed, Core.ROTATE_90_CLOCKWISE)
                        Core.rotate(previewClean, previewClean, Core.ROTATE_90_CLOCKWISE)
                    }
                } else {
                    if (processed.rows() > processed.cols()) {
                        Core.rotate(processed, processed, Core.ROTATE_90_CLOCKWISE)
                        Core.rotate(previewClean, previewClean, Core.ROTATE_90_CLOCKWISE)
                    }
                }

                saveMatAsJpeg(processed, outputPath)
                // Write the preview sibling; degrade to the OCR path on failure.
                val previewPath = writePreview(previewClean, outputPath, t) ?: outputPath

                resultData["success"] = true
                resultData["fallback"] = false
                resultData["fallbackState"] = "state3"
                resultData["previewPath"] = previewPath
                resultData["aspectMismatch"] = aspectMismatch
                resultData["score"] = bestScore
                // Fraction of the frame the detected card occupies. A small
                // value means we found a card but it's tiny in the frame (poor
                // edge detection / user too far), which the feedback predictor
                // uses. Computed in the resized space (same scale as imgArea).
                resultData["areaRatio"] = polygonArea(bestQuad) / imgArea
                resultData["imageWidth"] = originalWidth
                resultData["imageHeight"] = originalHeight
                resultData["points"] = scaledPoints
                return resultData
            }

            // 3. Fallback (detection miss). Degrade STATE 3 → STATE 2 → STATE 1:
            //    save the GUIDE region cropped from the ORIGINAL frame
            //    (STATE 2, guide + fallbackGuideMarginRatio), NOT the full
            //    uncropped frame. Only when no usable guide ROI exists do we
            //    save the full frame (STATE 1). The saved file is BOTH the
            //    stored original AND the OCR input (same bytes), so this fixes
            //    the "full portrait photo as original scan" bug.
            //
            //    Coordinate space: imageGuideRect is in PHOTO-normalized space
            //    (cover-crop- and orientation-corrected by Dart's
            //    imageNormalizedGuide). We expand+clamp it in RESIZED pixels via
            //    the same expandAndClamp used for detection, then scale that ROI
            //    back to ORIGINAL src pixels for the crop.
            //    OCR-input bytes in STATE 1/2 stay RAW on Android (we do NOT
            //    newly enhance them — preserving the documented iOS-enhances-
            //    STATE-2 / Android-does-not divergence for OCR input). The
            //    contrast-enhanced sibling is the PREVIEW only.
            var fallbackState = "state1"
            // Holds the oriented RAW crop/frame that the preview is derived
            // from (same orientation as the saved OCR-input bytes).
            var previewSource: Mat? = null
            if (imageGuideRect != null) {
                val roiResized = expandAndClamp(
                    imageGuideRect, resized.cols(), resized.rows(),
                    t.fallbackGuideMarginRatio,
                )
                if (roiResized.width > 0 && roiResized.height > 0) {
                    // Scale ROI from resized space back to original src pixels,
                    // then clamp to the original bounds.
                    val ox = (roiResized.x / scale).toInt().coerceIn(0, originalWidth)
                    val oy = (roiResized.y / scale).toInt().coerceIn(0, originalHeight)
                    val ow = (roiResized.width / scale).toInt()
                        .coerceIn(0, originalWidth - ox)
                    val oh = (roiResized.height / scale).toInt()
                        .coerceIn(0, originalHeight - oy)
                    if (ow > 0 && oh > 0) {
                        var cropped = Mat(src, Rect(ox, oy, ow, oh))
                        // Match the success path's orientation handling so a
                        // STATE 2 crop lands in the same upright orientation.
                        if (isVertical) {
                            if (cropped.cols() > cropped.rows()) {
                                Core.rotate(cropped, cropped, Core.ROTATE_90_CLOCKWISE)
                            }
                        } else {
                            if (cropped.rows() > cropped.cols()) {
                                Core.rotate(cropped, cropped, Core.ROTATE_90_CLOCKWISE)
                            }
                        }
                        saveMatAsJpeg(cropped, outputPath) // OCR input: RAW crop
                        previewSource = cropped
                        fallbackState = "state2"
                    }
                }
            }
            if (fallbackState == "state1") {
                // No usable guide ROI → last-resort full frame (STATE 1). OCR
                // input is the RAW full frame (orientation as captured/baked).
                saveMatAsJpeg(src, outputPath)
                previewSource = src
            }

            // PREVIEW sibling for the fallback states: contrast-only enhanced
            // copy of the RAW crop/frame (never brightness). Degrade to the
            // OCR path on write failure.
            val previewPath =
                (previewSource?.let { writePreview(it, outputPath, t) }) ?: outputPath

            resultData["success"] = true
            resultData["fallback"] = true
            resultData["fallbackState"] = fallbackState
            resultData["previewPath"] = previewPath
            resultData["aspectMismatch"] = aspectMismatch
            resultData["score"] = bestScore
            resultData["areaRatio"] = 0.0 // no card detected
            resultData["imageWidth"] = originalWidth
            resultData["imageHeight"] = originalHeight
            // Manual-crop seed. Prefer the best sub-threshold detected quad (in
            // ORIGINAL pixels) if one exists; else the guide-region corners.
            // Never the loose 80% default. On STATE 2 the saved image is already
            // the guide crop, so Dart seeds manual-crop over that image.
            val subThresholdQuad = bestQuad
            if (subThresholdQuad != null) {
                val quadPts = ArrayList<Double>()
                for (p in subThresholdQuad) {
                    quadPts.add(p.x / scale)
                    quadPts.add(p.y / scale)
                }
                resultData["points"] = quadPts
            } else {
                resultData["points"] =
                    fallbackPoints(guide, scale, originalWidth, originalHeight)
            }
            return resultData
        } catch (e: Exception) {
            e.printStackTrace()
            resultData["success"] = false
            return resultData
        }
    }

    /** Corner points for the fallback crop: the guide region if available,
     *  otherwise the full image. Returned in ORIGINAL image pixels. */
    private fun fallbackPoints(
        guide: Rect?,
        scale: Double,
        origW: Int,
        origH: Int,
    ): List<Double> {
        if (guide != null) {
            val gx = guide.x / scale
            val gy = guide.y / scale
            val gw = guide.width / scale
            val gh = guide.height / scale
            return listOf(
                gx, gy,
                gx + gw, gy,
                gx + gw, gy + gh,
                gx, gy + gh,
            )
        }
        return listOf(
            0.0, 0.0,
            origW.toDouble(), 0.0,
            origW.toDouble(), origH.toDouble(),
            0.0, origH.toDouble(),
        )
    }

    /**
     * Image-normalized rect → resized-pixel [Rect], expanded by `margin` on
     * EACH side (margin * dimension) then clamped to [0,cols] × [0,rows]. A
     * degenerate/zero rect yields a zero-size Rect (caller skips stage 1).
     */
    private fun expandAndClamp(
        g: Map<String, Double>, cols: Int, rows: Int, margin: Double,
    ): Rect {
        val l = g["left"] ?: 0.0
        val tp = g["top"] ?: 0.0
        val w = g["width"] ?: 0.0
        val h = g["height"] ?: 0.0
        // Expand each side by margin * dimension.
        val ex = w * margin
        val ey = h * margin
        var x0 = (l - ex) * cols
        var y0 = (tp - ey) * rows
        var x1 = (l + w + ex) * cols
        var y1 = (tp + h + ey) * rows
        x0 = x0.coerceIn(0.0, cols.toDouble())
        y0 = y0.coerceIn(0.0, rows.toDouble())
        x1 = x1.coerceIn(0.0, cols.toDouble())
        y1 = y1.coerceIn(0.0, rows.toDouble())
        val rw = (x1 - x0).toInt()
        val rh = (y1 - y0).toInt()
        return Rect(x0.toInt(), y0.toInt(), max(0, rw), max(0, rh))
    }

    /**
     * Produces candidate quadrilaterals using multiple edge-detection
     * strategies (Canny at two thresholds + adaptive threshold), each followed
     * by contour approximation. approxPolyDP is tried at several epsilon values
     * so cards with rounded corners / inner borders (which yield 5+ vertices)
     * are still recovered via a 4-point minimum-area rectangle.
     */
    private fun collectCandidates(resized: Mat, t: Tuning): List<Array<Point>> {
        val gray = Mat()
        Imgproc.cvtColor(resized, gray, Imgproc.COLOR_BGR2GRAY)
        Imgproc.GaussianBlur(gray, gray, Size(5.0, 5.0), 0.0)

        val edgeMaps = ArrayList<Mat>()

        // Strategy A: Canny (standard thresholds).
        val cannyA = Mat()
        Imgproc.Canny(gray, cannyA, t.cannyLowA, t.cannyHighA)
        edgeMaps.add(cannyA)

        // Strategy B: Canny (lower thresholds for low-contrast backgrounds).
        val cannyB = Mat()
        Imgproc.Canny(gray, cannyB, t.cannyLowB, t.cannyHighB)
        edgeMaps.add(cannyB)

        // Strategy C: adaptive threshold (helps when the card edge has weak
        // gradients but a tonal difference from the background).
        val adaptive = Mat()
        Imgproc.adaptiveThreshold(
            gray, adaptive, 255.0,
            Imgproc.ADAPTIVE_THRESH_GAUSSIAN_C, Imgproc.THRESH_BINARY_INV, 11, 2.0,
        )
        edgeMaps.add(adaptive)

        // Strategy D: Otsu global threshold. When the card and background
        // differ in overall tone but the edge gradient is weak (busy/low-
        // contrast backgrounds where Canny misses the border), Otsu often
        // separates card-from-background cleanly. We take its edges via a
        // second Canny on the thresholded image.
        val otsu = Mat()
        Imgproc.threshold(gray, otsu, 0.0, 255.0, Imgproc.THRESH_BINARY + Imgproc.THRESH_OTSU)
        edgeMaps.add(otsu)

        val minArea = resized.rows() * resized.cols() / 8.0
        val candidates = ArrayList<Array<Point>>()

        for (edges in edgeMaps) {
            // Close small gaps so card borders form continuous contours. A
            // slightly larger kernel + a dilation bridges broken edges on low-
            // contrast / textured backgrounds (the main reason Android missed
            // cards that iOS's Vision detector found).
            val kernel = Imgproc.getStructuringElement(Imgproc.MORPH_RECT, Size(5.0, 5.0))
            Imgproc.morphologyEx(edges, edges, Imgproc.MORPH_CLOSE, kernel)
            Imgproc.dilate(edges, edges, kernel)

            val contours = ArrayList<MatOfPoint>()
            Imgproc.findContours(
                edges, contours, Mat(),
                Imgproc.RETR_LIST, Imgproc.CHAIN_APPROX_SIMPLE,
            )

            for (contour in contours) {
                val area = Imgproc.contourArea(contour)
                if (area < minArea) continue

                val c2f = MatOfPoint2f(*contour.toArray())
                val peri = Imgproc.arcLength(c2f, true)

                // Always add the minimum-area rectangle of any large contour as
                // a candidate. A real card is convex and rectangular, so its
                // min-area rect is a strong candidate even when the contour is
                // noisy, has rounded corners, or approxPolyDP doesn't land on
                // exactly 4 points. The scorer discards off-card noise anyway.
                run {
                    val rot = Imgproc.minAreaRect(c2f)
                    val box = arrayOfNulls<Point>(4)
                    rot.points(box)
                    candidates.add(sortPoints(box.map { it!! }.toTypedArray(), t.useCentroidCornerSort))
                }

                // Try several epsilon fractions to approximate a 4-gon.
                for (epsFrac in doubleArrayOf(0.02, 0.03, 0.05, 0.08)) {
                    val approx = MatOfPoint2f()
                    Imgproc.approxPolyDP(c2f, approx, epsFrac * peri, true)
                    val n = approx.total().toInt()
                    if (n == 4) {
                        candidates.add(sortPoints(approx.toArray(), t.useCentroidCornerSort))
                        break
                    } else if (n in 5..8) {
                        // Reduce to a rotated bounding rectangle (4 points).
                        val rot = Imgproc.minAreaRect(approx)
                        val box = arrayOfNulls<Point>(4)
                        rot.points(box)
                        candidates.add(sortPoints(box.map { it!! }.toTypedArray(), t.useCentroidCornerSort))
                        break
                    }
                }
            }
        }
        return candidates
    }

    // ------------------------------------------------------------------------
    // Shared geometric scoring model (mirror of AppDelegate.swift)
    // ------------------------------------------------------------------------

    /** Full score for a candidate quad. Corners are TL,TR,BR,BL. */
    private fun scoreQuad(quad: Array<Point>, imgArea: Double, guide: Rect?, t: Tuning): Double {
        if (!isConvex(quad)) return 0.0

        val sAngle = angleScore(quad, t)
        if (sAngle <= 0.0) return 0.0
        val sParallel = parallelScore(quad, t)
        val sAspect = aspectScore(quad, t)
        val sArea = areaScore(quad, imgArea, t)
        if (sArea <= 0.0) return 0.0

        return if (guide != null) {
            val sGuide = iou(boundingBox(quad), guide)
            t.wAngle * sAngle + t.wParallel * sParallel + t.wAspect * sAspect +
                t.wArea * sArea + t.wGuide * sGuide
        } else {
            // Renormalize without the guide weight.
            val total = t.wAngle + t.wParallel + t.wAspect + t.wArea
            (t.wAngle * sAngle + t.wParallel * sParallel +
                t.wAspect * sAspect + t.wArea * sArea) / total
        }
    }

    private fun isConvex(q: Array<Point>): Boolean {
        var sign = 0
        for (i in 0 until 4) {
            val a = q[i]
            val b = q[(i + 1) % 4]
            val c = q[(i + 2) % 4]
            val cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
            val s = if (cross > 0) 1 else -1
            if (cross != 0.0) {
                if (sign == 0) sign = s else if (sign != s) return false
            }
        }
        return true
    }

    private fun angleScore(q: Array<Point>, t: Tuning): Double {
        var sumDev = 0.0
        for (i in 0 until 4) {
            val prev = q[(i + 3) % 4]
            val cur = q[i]
            val next = q[(i + 1) % 4]
            val v1 = Point(prev.x - cur.x, prev.y - cur.y)
            val v2 = Point(next.x - cur.x, next.y - cur.y)
            val ang = angleBetweenDeg(v1, v2)
            val dev = abs(ang - 90.0)
            if (dev > t.angleToleranceDeg) return 0.0
            sumDev += dev
        }
        val meanDev = sumDev / 4.0
        return (1.0 - meanDev / t.angleToleranceDeg).coerceIn(0.0, 1.0)
    }

    private fun parallelScore(q: Array<Point>, t: Tuning): Double {
        val top = Point(q[1].x - q[0].x, q[1].y - q[0].y)
        val bottom = Point(q[2].x - q[3].x, q[2].y - q[3].y)
        val left = Point(q[3].x - q[0].x, q[3].y - q[0].y)
        val right = Point(q[2].x - q[1].x, q[2].y - q[1].y)

        val dTB = directionDiffDeg(top, bottom)
        val dLR = directionDiffDeg(left, right)
        val penalty = (dTB + dLR) / (2 * t.parallelToleranceDeg)

        val lenTB = ratio(len(top), len(bottom))
        val lenLR = ratio(len(left), len(right))
        return ((1.0 - penalty).coerceIn(0.0, 1.0)) * ((lenTB + lenLR) / 2.0)
    }

    private fun aspectScore(q: Array<Point>, t: Tuning): Double {
        val top = len(Point(q[1].x - q[0].x, q[1].y - q[0].y))
        val bottom = len(Point(q[2].x - q[3].x, q[2].y - q[3].y))
        val left = len(Point(q[3].x - q[0].x, q[3].y - q[0].y))
        val right = len(Point(q[2].x - q[1].x, q[2].y - q[1].y))
        val w = (top + bottom) / 2.0
        val h = (left + right) / 2.0
        if (w <= 0 || h <= 0) return 0.0
        val ar = max(w, h) / min(w, h)
        return (1.0 - abs(ar - t.cardAspectRatio) / t.cardAspectRatio)
            .coerceIn(0.0, 1.0)
    }

    private fun areaScore(q: Array<Point>, imgArea: Double, t: Tuning): Double {
        val r = polygonArea(q) / imgArea
        return if (r < t.minAreaRatio || r > t.maxAreaRatio) 0.0 else 1.0
    }

    // ---- geometry helpers --------------------------------------------------

    private fun len(v: Point): Double = sqrt(v.x * v.x + v.y * v.y)

    private fun ratio(a: Double, b: Double): Double {
        val hi = max(a, b)
        return if (hi <= 0) 0.0 else min(a, b) / hi
    }

    /** Angle (deg) between two vectors sharing an origin, range 0..180. */
    private fun angleBetweenDeg(a: Point, b: Point): Double {
        val dot = a.x * b.x + a.y * b.y
        val mag = len(a) * len(b)
        if (mag == 0.0) return 0.0
        val cos = (dot / mag).coerceIn(-1.0, 1.0)
        return Math.toDegrees(acos(cos))
    }

    /** Difference in direction (deg) between two edge vectors, range 0..90. */
    private fun directionDiffDeg(a: Point, b: Point): Double {
        val ang = angleBetweenDeg(a, b)
        return min(ang, 180.0 - ang)
    }

    private fun polygonArea(q: Array<Point>): Double {
        var area = 0.0
        for (i in 0 until 4) {
            val j = (i + 1) % 4
            area += q[i].x * q[j].y - q[j].x * q[i].y
        }
        return abs(area) / 2.0
    }

    private fun boundingBox(q: Array<Point>): Rect {
        var minX = Double.MAX_VALUE
        var minY = Double.MAX_VALUE
        var maxX = -Double.MAX_VALUE
        var maxY = -Double.MAX_VALUE
        for (p in q) {
            minX = min(minX, p.x); minY = min(minY, p.y)
            maxX = max(maxX, p.x); maxY = max(maxY, p.y)
        }
        return Rect(minX.toInt(), minY.toInt(), (maxX - minX).toInt(), (maxY - minY).toInt())
    }

    private fun iou(a: Rect, b: Rect): Double {
        val x1 = max(a.x, b.x)
        val y1 = max(a.y, b.y)
        val x2 = min(a.x + a.width, b.x + b.width)
        val y2 = min(a.y + a.height, b.y + b.height)
        val iw = max(0, x2 - x1)
        val ih = max(0, y2 - y1)
        val inter = (iw * ih).toDouble()
        val union = a.width.toDouble() * a.height + b.width.toDouble() * b.height - inter
        return if (union <= 0) 0.0 else (inter / union).coerceIn(0.0, 1.0)
    }

    // ------------------------------------------------------------------------
    // Manual crop (unchanged behaviour)
    // ------------------------------------------------------------------------

    fun manualCrop(inputPath: String, points: List<Double>, outputPath: String, isVertical: Boolean, tuningMap: Map<*, *>? = null): Boolean {
        try {
            val src = loadMatWithExif(inputPath) ?: return false
            if (points.size != 8) return false

            val t = Tuning(tuningMap)
            val srcPoints = arrayOf(
                Point(points[0], points[1]),
                Point(points[2], points[3]),
                Point(points[4], points[5]),
                Point(points[6], points[7]),
            )
            val matPoints = MatOfPoint2f(*srcPoints)
            val warpedClean = warpPerspective(src, matPoints, t.useCentroidCornerSort)

            // OCR-INPUT image: contrast-only (NO brightness) — see enhanceImage.
            var warped = warpedClean
            try {
                warped = enhanceImage(warpedClean)
            } catch (e: Exception) {
                e.printStackTrace()
            }
            // PREVIEW image derived from the SAME clean warp, oriented identically.
            var previewClean = warpedClean

            if (isVertical) {
                if (warped.cols() > warped.rows()) {
                    Core.rotate(warped, warped, Core.ROTATE_90_CLOCKWISE)
                    Core.rotate(previewClean, previewClean, Core.ROTATE_90_CLOCKWISE)
                }
            } else {
                if (warped.rows() > warped.cols()) {
                    Core.rotate(warped, warped, Core.ROTATE_90_CLOCKWISE)
                    Core.rotate(previewClean, previewClean, Core.ROTATE_90_CLOCKWISE)
                }
            }

            saveMatAsJpeg(warped, outputPath)
            // Preview sibling at the deterministic _preview.jpg path; Dart
            // derives the same path. Failure is non-fatal (Dart degrades to the
            // OCR path), so a preview write error does not fail manual crop.
            writePreview(previewClean, outputPath, t)
            return true
        } catch (e: Exception) {
            e.printStackTrace()
            return false
        }
    }

    // ------------------------------------------------------------------------
    // Shared image helpers
    // ------------------------------------------------------------------------

    private fun saveMatAsJpeg(mat: Mat, outputPath: String) {
        val bitmap = Bitmap.createBitmap(mat.cols(), mat.rows(), Bitmap.Config.ARGB_8888)
        try {
            Utils.matToBitmap(mat, bitmap)
            FileOutputStream(File(outputPath)).use { out ->
                bitmap.compress(Bitmap.CompressFormat.JPEG, 90, out)
                out.flush()
            }
        } finally {
            bitmap.recycle()
        }
    }

    private fun loadMatWithExif(path: String): Mat? {
        var bitmap: Bitmap? = null
        try {
            bitmap = BitmapFactory.decodeFile(path) ?: return null
            val src = Mat()
            Utils.bitmapToMat(bitmap, src)
            bitmap.recycle()
            bitmap = null

            val exif = android.media.ExifInterface(path)
            val orientation = exif.getAttributeInt(
                android.media.ExifInterface.TAG_ORIENTATION,
                android.media.ExifInterface.ORIENTATION_NORMAL,
            )

            when (orientation) {
                android.media.ExifInterface.ORIENTATION_ROTATE_90 ->
                    Core.rotate(src, src, Core.ROTATE_90_CLOCKWISE)
                android.media.ExifInterface.ORIENTATION_ROTATE_180 ->
                    Core.rotate(src, src, Core.ROTATE_180)
                android.media.ExifInterface.ORIENTATION_ROTATE_270 ->
                    Core.rotate(src, src, Core.ROTATE_90_COUNTERCLOCKWISE)
            }
            return src
        } catch (e: Exception) {
            e.printStackTrace()
            return null
        } finally {
            bitmap?.recycle()
        }
    }

    /**
     * CONTRAST-ONLY enhancement for the OCR-INPUT image. The brightness offset
     * (formerly +10) is dropped: a brightness bump washes out faint text and
     * was the cause of the over-exposed, hard-to-read scans. Contrast 1.2 is
     * legibility-neutral for OCR and unchanged from before, so the OCR bytes
     * carry LESS alteration than 1.6.5, never more. This is NEVER passed the
     * preview knobs — the preview is written separately by writePreview().
     */
    private fun enhanceImage(src: Mat): Mat {
        val dest = Mat()
        src.convertTo(dest, -1, 1.2, 0.0) // contrast 1.2, NO brightness offset
        return dest
    }

    /**
     * Derives the sibling preview path from an OCR-input outputPath by swapping
     * only the ".jpg" extension for "_preview.jpg". Native and Dart apply the
     * SAME deterministic rule so the preview filename agrees without passing it
     * over the channel. Anchored to the END so only the extension is swapped.
     */
    private fun previewPathFor(outputPath: String): String =
        outputPath.replaceFirst(Regex("\\.jpg$"), "_preview.jpg")

    /**
     * Writes the user-visible PREVIEW sibling for [ocrOutputPath]. The preview
     * is a CONTRAST-ONLY (NO brightness) enhancement of the already-oriented
     * [orientedClean] crop at the preview contrast, OR a plain copy when
     * previewEnhanceEnabled is off. SCOPE FENCE: this is the ONLY place the
     * preview knobs are read; the OCR-input write never sees them. The caller
     * passes a bitmap that is ALREADY in the final (isVertical-corrected)
     * orientation, so the preview matches the stored card orientation.
     * Returns the preview path on success, or null on any write failure so the
     * caller can degrade the preview to the OCR-input path (a scan must never
     * fail because the cosmetic preview couldn't be written).
     */
    private fun writePreview(orientedClean: Mat, ocrOutputPath: String, t: Tuning): String? {
        return try {
            val previewPath = previewPathFor(ocrOutputPath)
            val preview = if (t.previewEnhanceEnabled) {
                val dest = Mat()
                // Contrast-only, NO brightness offset — same rule as OCR input,
                // just a (possibly) different contrast driven by Remote Config.
                orientedClean.convertTo(dest, -1, t.previewContrast, 0.0)
                dest
            } else {
                orientedClean // plain copy of the clean crop (remote rollback)
            }
            saveMatAsJpeg(preview, previewPath)
            previewPath
        } catch (e: Exception) {
            e.printStackTrace()
            null
        }
    }

    private fun warpPerspective(src: Mat, contour: MatOfPoint2f, useCentroid: Boolean = true): Mat {
        val points = contour.toArray()
        val sortedPoints = sortPoints(points, useCentroid)

        val widthA = dist(sortedPoints[2], sortedPoints[3])
        val widthB = dist(sortedPoints[1], sortedPoints[0])
        val maxWidth = max(widthA.toInt(), widthB.toInt())

        val heightA = dist(sortedPoints[1], sortedPoints[2])
        val heightB = dist(sortedPoints[0], sortedPoints[3])
        val maxHeight = max(heightA.toInt(), heightB.toInt())

        val dst = MatOfPoint2f(
            Point(0.0, 0.0),
            Point(maxWidth.toDouble() - 1, 0.0),
            Point(maxWidth.toDouble() - 1, maxHeight.toDouble() - 1),
            Point(0.0, maxHeight.toDouble() - 1),
        )

        val srcPoints = MatOfPoint2f(*sortedPoints)
        val m = Imgproc.getPerspectiveTransform(srcPoints, dst)
        val warped = Mat()
        Imgproc.warpPerspective(src, warped, m, Size(maxWidth.toDouble(), maxHeight.toDouble()))
        return warped
    }

    private fun dist(a: Point, b: Point): Double =
        sqrt(Math.pow(a.x - b.x, 2.0) + Math.pow(a.y - b.y, 2.0))

    /**
     * Orders 4 corners as [TL, TR, BR, BL] in a TOP-LEFT origin space.
     *
     * @param useCentroid when true, uses a centroid + atan2 polar sort that is
     *   stable under in-plane rotation (a card placed at an angle to avoid
     *   glare). When false, uses the legacy x+y heuristic. Controlled by the
     *   `useCentroidCornerSort` remote flag so it can be rolled back from the
     *   console without a release. See docs/card_detection_scoring.md.
     */
    private fun sortPoints(points: Array<Point>, useCentroid: Boolean = true): Array<Point> {
        if (useCentroid) return sortPointsCentroid(points)

        // Legacy: "x+y min = top-left". Correct only when the card is roughly
        // axis-aligned; mislabels corners for tilted/rotated cards.
        val result = Array(4) { Point(0.0, 0.0) }
        val pts = points.copyOf()
        pts.sortBy { it.x + it.y }
        result[0] = pts[0]           // Top-left (min x+y)
        result[2] = pts[pts.size - 1] // Bottom-right (max x+y)

        val remaining = arrayOf(pts[1], pts[2])
        remaining.sortBy { it.y - it.x }
        result[1] = remaining[0]     // Top-right
        result[3] = remaining[1]     // Bottom-left
        return result
    }

    /**
     * Rotation-stable corner ordering. Sort the four points by their polar
     * angle about the centroid to get a consistent clockwise ring, then pick
     * the corner in the centroid's upper-left quadrant as TL and walk clockwise
     * (TOP-LEFT origin, so clockwise = increasing angle with y pointing down).
     *
     * If the card is near-square or so tilted that the TL choice is ambiguous,
     * the downstream isVertical + aspect-ratio 90° correction resolves final
     * orientation — matching the app's Horizontal/Vertical guide contract.
     */
    private fun sortPointsCentroid(points: Array<Point>): Array<Point> {
        require(points.size == 4)
        val cx = points.sumOf { it.x } / 4.0
        val cy = points.sumOf { it.y } / 4.0

        // Clockwise ring in top-left origin: sort by atan2(dy, dx) ascending.
        val ring = points.sortedBy { Math.atan2(it.y - cy, it.x - cx) }

        // Choose the start (TL) = the point in the upper-left quadrant relative
        // to the centroid. Fall back to the smallest x+y if none qualifies
        // (degenerate/near-square), which keeps a sensible deterministic order.
        var startIdx = ring.indexOfFirst { it.x < cx && it.y < cy }
        if (startIdx < 0) {
            var best = 0
            var bestSum = Double.MAX_VALUE
            for (i in ring.indices) {
                val s = ring[i].x + ring[i].y
                if (s < bestSum) { bestSum = s; best = i }
            }
            startIdx = best
        }

        return Array(4) { ring[(startIdx + it) % 4] }
    }
}
