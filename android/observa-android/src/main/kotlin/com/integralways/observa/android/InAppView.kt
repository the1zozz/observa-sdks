package com.integralways.observa.android

import android.app.Activity
import android.app.Dialog
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.Window
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt

private val COLOUR = Regex("^#[0-9a-fA-F]{6}$")
private const val MAX_IMAGE_BYTES = 4 * 1024 * 1024

/** One of the message's colours, or the default when it isn't `#rrggbb`. */
internal fun colourOf(value: String?, fallback: String): Int =
    Color.parseColor(if (value != null && COLOUR.matches(value)) value else fallback)

/** Dark words on a light button, light words on a dark one. */
internal fun inkOn(colour: Int): Int {
    fun channel(c: Int): Double = (c / 255.0).let { if (it <= 0.03928) it / 12.92 else ((it + 0.055) / 1.055).pow(2.4) }
    val luminance = 0.2126 * channel(Color.red(colour)) + 0.7152 * channel(Color.green(colour)) +
        0.0722 * channel(Color.blue(colour))
    return if (luminance > 0.4) Color.parseColor("#111827") else Color.WHITE
}

/**
 * Draws one pop-up over `activity`: a card in the middle with the app dimmed behind it (`modal`), a card at the top or
 * the bottom, or the whole screen. ×, the back button and a tap outside a card close it. Arabic reads right to left.
 * Built from plain views, so the SDK needs no resources and no libraries. On the main thread.
 */
internal class InAppView(
    private val activity: Activity,
    private val message: InAppMessage,
    private val clicked: () -> Unit,
    private val closed: () -> Unit,
) {
    private val density = activity.resources.displayMetrics.density
    private val main = Handler(Looper.getMainLooper())
    private var dialog: Dialog? = null

    private fun dp(value: Number): Int = (value.toFloat() * density).roundToInt()

    fun show() {
        val display = message.display
        val layout = display.layout.takeIf { it in setOf("modal", "top", "bottom", "full") } ?: "modal"
        val full = layout == "full"
        val fill = colourOf(display.background, "#ffffff")
        val ink = colourOf(display.text, "#111827")
        val accent = colourOf(display.accent, "#0f766e")
        val radius = display.radius.coerceIn(0, 32)
        val rtl = message.language == "ar"

        val content = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(20), dp(20), dp(20))
        }
        message.image?.takeIf { it.startsWith("https://") || it.startsWith("http://") }?.let { address ->
            val image = ImageView(activity).apply {
                scaleType = ImageView.ScaleType.CENTER_CROP
                adjustViewBounds = true
                visibility = View.GONE
                clipToOutline = true
                background = GradientDrawable().apply { cornerRadius = dp(maxOf(radius - 4, 0)).toFloat() }
            }
            content.addView(image, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                .apply { bottomMargin = dp(12) })
            loadImage(address) { bitmap ->
                image.setImageBitmap(bitmap)
                image.visibility = View.VISIBLE
            }
        }
        message.title?.let { title ->
            content.addView(words(title, ink, if (full) 24f else 18f, bold = true).apply {
                accessibilityHeading(this)
                setPadding(if (rtl) dp(28) else 0, 0, if (rtl) 0 else dp(28), dp(6))
            })
        }
        content.addView(words(message.body, ink, if (full) 17f else 15f, bold = false).apply {
            setLineSpacing(0f, 1.25f)
            if (message.title == null) setPadding(if (rtl) dp(28) else 0, 0, if (rtl) 0 else dp(28), 0)
        })
        message.button?.let { label ->
            val button = words(label, inkOn(accent), 16f, bold = true).apply {
                gravity = Gravity.CENTER
                setPadding(dp(16), dp(12), dp(16), dp(12))
                background = GradientDrawable().apply {
                    setColor(accent)
                    cornerRadius = dp(min(radius, 12)).toFloat()
                }
                isClickable = true
                isFocusable = true
                contentDescription = label
                setOnClickListener { clicked() }
                tag = "observa-message-button"
            }
            content.addView(button, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                .apply { topMargin = dp(16) })
        }

        val close = TextView(activity).apply {
            text = "×"
            setTextColor(ink)
            alpha = 0.7f
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 22f)
            gravity = Gravity.CENTER
            contentDescription = if (rtl) "إغلاق" else "Close"
            isClickable = true
            isFocusable = true
            setOnClickListener { dialog?.cancel() }
            tag = "observa-message-close"
        }

        val card = FrameLayout(activity).apply {
            background = GradientDrawable().apply {
                setColor(fill)
                cornerRadius = if (full) 0f else dp(radius).toFloat()
            }
            if (!full) elevation = dp(8).toFloat()
            val body: View = if (full) {
                ScrollView(activity).apply {
                    isFillViewport = true
                    addView(content, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER_VERTICAL))
                    content.gravity = Gravity.CENTER_VERTICAL
                    content.setPadding(dp(24), dp(48), dp(24), dp(24))
                }
            } else {
                content
            }
            addView(body, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                if (full) ViewGroup.LayoutParams.MATCH_PARENT else ViewGroup.LayoutParams.WRAP_CONTENT))
            // Left and right, not start and end: an app without android:supportsRtl lays everything out left to right.
            addView(close, FrameLayout.LayoutParams(dp(40), dp(40), Gravity.TOP or if (rtl) Gravity.LEFT else Gravity.RIGHT).apply {
                topMargin = dp(if (full) 24 else 6)
                if (rtl) leftMargin = dp(6) else rightMargin = dp(6)
            })
        }

        val dialog = Dialog(activity).apply {
            requestWindowFeature(Window.FEATURE_NO_TITLE)
            // Room around the card for its shadow, which the window would otherwise cut off.
            setContentView(if (full) card else FrameLayout(activity).apply {
                setPadding(dp(12), dp(12), dp(12), dp(12))
                clipToPadding = false
                addView(card)
            })
            setCancelable(true)
            setCanceledOnTouchOutside(!full)
            setOnCancelListener { closed() }
            setOnDismissListener { closed() }
        }
        dialog.window?.let { window ->
            window.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
            val screen = activity.resources.displayMetrics.widthPixels
            if (full) {
                window.setLayout(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
                window.setBackgroundDrawable(ColorDrawable(fill))
            } else {
                window.setLayout(min(screen - dp(8), dp(464)), ViewGroup.LayoutParams.WRAP_CONTENT)
                window.setGravity(when (layout) {
                    "top" -> Gravity.TOP or Gravity.CENTER_HORIZONTAL
                    "bottom" -> Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
                    else -> Gravity.CENTER
                })
                window.attributes = window.attributes.apply {
                    if (layout != "modal") y = dp(12)
                    dimAmount = if (layout == "modal") 0.45f else 0f
                }
                if (layout != "modal") window.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
            }
        }
        this.dialog = dialog
        dialog.show()
    }

    fun dismiss() {
        val dialog = dialog ?: return
        this.dialog = null
        try {
            dialog.setOnDismissListener(null)
            dialog.setOnCancelListener(null)
            if (dialog.isShowing && !activity.isFinishing) dialog.dismiss()
        } catch (e: RuntimeException) {
            // the activity is already gone, and its window with it
        }
    }

    private fun words(value: String, colour: Int, sizeSp: Float, bold: Boolean) = TextView(activity).apply {
        // Plain text, never HTML or markup.
        text = value
        setTextColor(colour)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, sizeSp)
        if (bold) typeface = Typeface.DEFAULT_BOLD
        textDirection = if (message.language == "ar") View.TEXT_DIRECTION_RTL else View.TEXT_DIRECTION_LTR
        // Gravity, not text alignment: it follows the words' direction even where the app is laid out left to right.
        gravity = if (message.language == "ar") Gravity.RIGHT else Gravity.LEFT
    }

    private fun accessibilityHeading(view: View) {
        if (Build.VERSION.SDK_INT >= 28) view.isAccessibilityHeading = true
    }

    /** The picture, read on its own thread and shown when it arrives; a picture that fails is left out. */
    private fun loadImage(address: String, done: (Bitmap) -> Unit) {
        Thread({
            var connection: HttpURLConnection? = null
            try {
                connection = (URL(address).openConnection() as HttpURLConnection).apply {
                    connectTimeout = 10_000
                    readTimeout = 10_000
                }
                val bytes = connection.inputStream.use { input ->
                    val out = ByteArrayOutputStream()
                    val buffer = ByteArray(16 * 1024)
                    while (true) {
                        val n = input.read(buffer)
                        if (n < 0) break
                        if (out.size() + n > MAX_IMAGE_BYTES) return@Thread
                        out.write(buffer, 0, n)
                    }
                    out.toByteArray()
                }
                val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: return@Thread
                main.post { if (dialog != null) done(bitmap) }
            } catch (e: Exception) {
                // no picture, then
            } finally {
                connection?.disconnect()
            }
        }, "observa-image").apply { isDaemon = true }.start()
    }
}
