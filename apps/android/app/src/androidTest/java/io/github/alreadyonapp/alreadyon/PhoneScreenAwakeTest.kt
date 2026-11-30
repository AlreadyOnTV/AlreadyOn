package io.github.alreadyonapp.alreadyon

import android.app.PictureInPictureParams
import android.content.pm.PackageManager
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.view.WindowManager
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeFalse
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PhoneScreenAwakeTest {
    @Test fun phoneWindowRequestsScreenAwakeWithoutAnActivePlayer() {
        assumeFalse(BuildConfig.IS_TV)
        ActivityScenario.launch(MainActivity::class.java).use { scenario ->
            scenario.onActivity { activity ->
                assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON != 0)
            }
        }
    }

    @Test fun pictureInPictureRetainsTheScreenAwakeRequest() {
        assumeFalse(BuildConfig.IS_TV)
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = instrumentation.targetContext
        assumeTrue(context.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE))
        ActivityScenario.launch(MainActivity::class.java).use { scenario ->
            scenario.onActivity { activity ->
                assertTrue(activity.enterPictureInPictureMode(PictureInPictureParams.Builder().build()))
            }
            val deadline = SystemClock.uptimeMillis() + 5_000
            var pinned = false
            var holdingScreen = false
            // Wait for the PiP transition and verify WindowManager accepted the hold from the pinned window.
            while (SystemClock.uptimeMillis() < deadline && !(pinned && holdingScreen)) {
                scenario.onActivity { pinned = it.isInPictureInPictureMode }
                val dump = instrumentation.uiAutomation.executeShellCommand("dumpsys window")
                holdingScreen = ParcelFileDescriptor.AutoCloseInputStream(dump).bufferedReader().useLines { lines ->
                    lines.any { it.contains("mHoldScreenWindow=") && it.contains(context.packageName) }
                }
                if (!(pinned && holdingScreen)) SystemClock.sleep(100)
            }
            assertTrue("The visible PiP window should hold the display awake", pinned && holdingScreen)
        }
    }
}
