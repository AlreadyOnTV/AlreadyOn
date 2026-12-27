package io.github.alreadyonapp.alreadyon

import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.compose.ui.test.swipeUp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModelProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Assume.assumeFalse
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

// Exercise the real touch surface and controls without opening a media or server connection.
@RunWith(AndroidJUnit4::class)
class PhonePlayerNavigationTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()

    @Test fun channelButtonsReplacePlayerSwipes() {
        assumeFalse(BuildConfig.IS_TV)
        val fullscreen = mutableStateOf(true)
        val steps = mutableListOf<Int>()
        val channel = GuideChannel(101, 101, "Synthetic channel", emptyList())
        compose.runOnUiThread {
            val model = ViewModelProvider(compose.activity)[PhoneModel::class.java]
            compose.activity.setContent {
                PhoneTheme {
                    Box(Modifier.width(300.dp)) {
                        PhonePlayer(PhoneState(channel = channel), model,
                            Modifier.fillMaxWidth().height(260.dp).testTag("player-surface"),
                            fullscreen = fullscreen.value, onFullscreen = {}, onStepChannel = { steps.add(it) })
                    }
                }
            }
        }

        for (expanded in listOf(true, false)) {
            compose.runOnIdle { fullscreen.value = expanded }
            val player = compose.onNodeWithTag("player-surface")
            player.performTouchInput { swipeUp(startY = height * 0.55f, endY = height * 0.12f) }
            player.performTouchInput { swipeDown(startY = height * 0.12f, endY = height * 0.55f) }
            compose.runOnIdle { assertEquals(emptyList<Int>(), steps) }

            val pause = compose.onNodeWithContentDescription("Pause")
            val previous = compose.onNodeWithContentDescription("Previous channel")
            val next = compose.onNodeWithContentDescription("Next channel")
            pause.assertIsDisplayed()
            previous.assertIsDisplayed()
            next.assertIsDisplayed()
            assertEquals(pause.getUnclippedBoundsInRoot().top, previous.getUnclippedBoundsInRoot().top)
            assertEquals(previous.getUnclippedBoundsInRoot().top, next.getUnclippedBoundsInRoot().top)
            compose.onNodeWithContentDescription(if (expanded) "Exit fullscreen" else "Fullscreen").assertIsDisplayed()
            previous.performClick()
            next.performClick()
            compose.runOnIdle {
                assertEquals(listOf(-1, 1), steps)
                steps.clear()
            }
        }
    }
}
