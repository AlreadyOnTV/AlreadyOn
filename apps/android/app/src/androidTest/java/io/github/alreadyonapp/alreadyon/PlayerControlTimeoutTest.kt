package io.github.alreadyonapp.alreadyon

import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.lifecycle.ViewModelProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.channels.Channel
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

// Both APKs compile the same player. Supply playback state without opening a decoder or a server.
@RunWith(AndroidJUnit4::class)
class PlayerControlTimeoutTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()

    @Test fun controlsHideAfterThreeSecondsAndRevealOnInput() {
        val remote = Channel<PlayerRemoteAction>(Channel.UNLIMITED)
        val state = PhoneState(
            playback = PhonePlayback("", "Synthetic program", 0, revision = 1),
            playbackReady = true,
        )
        compose.runOnUiThread {
            val model = ViewModelProvider(compose.activity)[PhoneModel::class.java]
            compose.activity.setContent {
                PhoneTheme {
                    PhonePlayer(state, model, Modifier.fillMaxSize().testTag("player"),
                        fullscreen = true, phonePlayers = emptyMap(), tv = BuildConfig.IS_TV,
                        remoteActions = remote, onFullscreen = {})
                }
            }
        }
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        val pause = compose.onNodeWithContentDescription("Pause")
        compose.mainClock.advanceTimeBy(2_700)
        pause.assertIsDisplayed()
        compose.mainClock.advanceTimeBy(400)
        pause.assertDoesNotExist()

        if (BuildConfig.IS_TV) remote.trySend(PlayerRemoteAction.Right).getOrThrow()
        else compose.onNodeWithTag("player").performClick()
        compose.mainClock.advanceTimeBy(150)
        pause.assertIsDisplayed()
        compose.mainClock.advanceTimeBy(3_000)
        pause.assertDoesNotExist()
    }
}
