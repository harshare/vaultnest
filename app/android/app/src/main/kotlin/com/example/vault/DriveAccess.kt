package com.example.vault

import android.content.Context
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.ClearTokenRequest
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailabilityLight
import com.google.android.gms.common.api.Scope
import com.google.android.gms.tasks.Tasks
import java.io.IOException
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/**
 * Permission to use the app's hidden folder in the user's Google Drive.
 *
 * The app asks for `drive.appdata` only: it can't see any other file, and
 * doesn't learn the user's name or address. Google Play services keeps the
 * grant and hands out tokens that last an hour; the app stores none.
 */
internal class DriveAccess(private val context: Context) : DriveRemote.Tokens {
    override fun get(): String? {
        val result = await { Identity.getAuthorizationClient(context).authorize(request()) }
        // With a resolution, the user has to agree first.
        return if (result.hasResolution()) null else result.accessToken
    }

    override fun invalidate(token: String) {
        await {
            Identity.getAuthorizationClient(context)
                .clearToken(ClearTokenRequest.builder().setToken(token).build())
        }
    }

    private fun <T> await(task: () -> com.google.android.gms.tasks.Task<T>): T = try {
        Tasks.await(task(), TIMEOUT_S, TimeUnit.SECONDS)
    } catch (e: ExecutionException) {
        throw IOException(e.cause?.javaClass?.simpleName)
    } catch (_: TimeoutException) {
        throw IOException()
    }

    companion object {
        private const val TIMEOUT_S = 30L

        /** With [chooseAccount], asks which Google account to use, even if one is in use. */
        fun request(chooseAccount: Boolean = false): AuthorizationRequest =
            AuthorizationRequest.builder()
                .setRequestedScopes(
                    listOf(Scope("https://www.googleapis.com/auth/drive.appdata")),
                )
                .apply {
                    if (chooseAccount) setPrompt(AuthorizationRequest.Prompt.SELECT_ACCOUNT)
                }
                .build()

        /** Whether this phone has Google Play services. */
        fun isAvailable(context: Context) = GoogleApiAvailabilityLight.getInstance()
            .isGooglePlayServicesAvailable(context) == ConnectionResult.SUCCESS
    }
}
