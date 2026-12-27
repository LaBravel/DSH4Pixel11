package io.github.ccch1mneyyy.dsh_app.companion

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Rect
import android.util.Log
import org.json.JSONObject
import java.io.File

/**
 * 把选中宠物的精灵图切成可播放的帧（桌面 widget 用）。
 *
 * 数据来自宠物包本身：`pack.json` 的 `animations.idle`（`sheet` / `frameW` / `frameH` / `frames[].i` /
 * `frames[].ms`）。包可能在两处：App 私有目录里下载的 `files/pets/<id>`，或打包进 APK 的 `assets/pets/<id>`。
 *
 * 只做一件事：给定目标像素尺寸，返回一串**已经缩放好**的 bitmap 和每帧时长。
 * 缩放放在这里做一次，动画循环里就只是换图，不再解码。
 */
internal object PetWidgetFrames {

    private const val TAG = "PetWidgetFrames"

    /** 一帧：图 + 该停多久。 */
    class Frame(val bitmap: Bitmap, val ms: Long)

    /** 一个可播放的动画。`id` 仅供日志与缓存键用。 */
    class Clip(val id: String, val frames: List<Frame>) {
        val loopMs: Long = frames.sumOf { it.ms }
    }

    private val cache = HashMap<String, Clip>()

    /** 当前选中的宠物包 id；读不到就用内置的那只。 */
    /**
     * 当前选中的宠物包；**没选过就返回 null**。
     *
     * null 的含义是"没有要播的精灵动画"，此时小组件显示静态图（`widget_pet_default` 那张像素画）。
     * 以前这里回落到内置的鲸鱼包，会盖住用户指定的图。
     */
    fun selectedPack(context: Context): String? {
        val prefs = context.getSharedPreferences("companion_widget", Context.MODE_PRIVATE)
        return prefs.getString("petPackId", null)?.takeIf { it.isNotBlank() }
    }

    /**
     * 取一段可以播的动画。熄灯时用 `sleeping`，其余用 `idle`；哪段拿不到就退回 `idle`，再不行返回 null
     * （调用方退回静态图，不编造动画）。
     */
    fun clip(context: Context, packId: String, anim: String, widthPx: Int, heightPx: Int): Clip? {
        val key = "$packId|$anim|${widthPx}x$heightPx"
        cache[key]?.let { return it }
        val candidates = if (anim == "sleeping") listOf("sleeping", "idle") else listOf("idle")
        for (name in candidates) {
            val built = build(context, packId, name, widthPx, heightPx) ?: continue
            cache[key] = built
            return built
        }
        return null
    }

    private fun build(context: Context, packId: String, anim: String, widthPx: Int, heightPx: Int): Clip? = try {
        val json = readText(context, packId, "pack.json") ?: return null
        val spec = JSONObject(json).optJSONObject("animations")?.optJSONObject(anim) ?: return null
        val sheetName = spec.optString("sheet", "$anim.png")
        val sheet = readBitmap(context, packId, sheetName) ?: return null
        val frameW = spec.optInt("frameW", sheet.width)
        val frameH = spec.optInt("frameH", sheet.height)
        val cols = spec.optInt("cols", 1).coerceAtLeast(1)
        val box = spec.optJSONObject("box")
        val srcRect = Rect(
            box?.optInt("x", 0) ?: 0,
            box?.optInt("y", 0) ?: 0,
            0,
            0,
        ).also { r ->
            r.right = r.left + (box?.optInt("w", frameW) ?: frameW)
            r.bottom = r.top + (box?.optInt("h", frameH) ?: frameH)
        }
        val list = spec.optJSONArray("frames") ?: return null
        val frames = ArrayList<Frame>(list.length())
        for (i in 0 until list.length()) {
            val f = list.optJSONObject(i) ?: continue
            val index = f.optInt("i", i).coerceIn(0, sheet.width / frameW * sheet.height / frameH - 1)
            val col = index % cols
            val row = index / cols
            val src = Rect(
                col * frameW + srcRect.left,
                row * frameH + srcRect.top,
                col * frameW + srcRect.right,
                row * frameH + srcRect.bottom,
            )
            if (src.right > sheet.width || src.bottom > sheet.height) continue
            val bitmap = Bitmap.createBitmap(widthPx.coerceAtLeast(1), heightPx.coerceAtLeast(1), Bitmap.Config.ARGB_8888)
            val canvas = android.graphics.Canvas(bitmap)
            canvas.drawBitmap(sheet, src, Rect(0, 0, bitmap.width, bitmap.height), android.graphics.Paint().apply {
                isFilterBitmap = false // 像素画不要插值，放大要保边
            })
            frames.add(Frame(bitmap, f.optLong("ms", 100L).coerceIn(20L, 2000L)))
        }
        if (frames.isEmpty()) null else Clip("$packId/$anim", frames)
    } catch (e: Exception) {
        Log.w(TAG, "build($packId/$anim) failed", e)
        null
    }

    private fun readText(context: Context, packId: String, name: String): String? = try {
        val dir = File(context.filesDir, "pets/$packId")
        val file = File(dir, name)
        if (file.isFile) file.readText() else context.assets.open("pets/$packId/$name").bufferedReader().use { it.readText() }
    } catch (e: Exception) {
        null
    }

    private fun readBitmap(context: Context, packId: String, name: String): Bitmap? = try {
        val file = File(File(context.filesDir, "pets/$packId"), name)
        if (file.isFile) BitmapFactory.decodeFile(file.absolutePath)
        else context.assets.open("pets/$packId/$name").use { BitmapFactory.decodeStream(it) }
    } catch (e: Exception) {
        Log.w(TAG, "readBitmap($packId/$name) failed", e)
        null
    }
}
