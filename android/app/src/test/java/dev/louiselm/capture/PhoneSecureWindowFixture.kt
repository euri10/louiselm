package dev.louiselm.capture

import android.content.Context
import android.content.ContextWrapper
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import org.junit.Assert.assertTrue
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowWindowManagerImpl

/** Guard every phone-control application window at attachment, including dialogs with their own windows. */
@Implements(className = "android.view.WindowManagerImpl", isInAndroidSdk = false)
class PhoneSecureWindowFixture : ShadowWindowManagerImpl() {
    @Implementation
    override fun addView(view: View, params: ViewGroup.LayoutParams) {
        if (params is WindowManager.LayoutParams &&
            (params.type in WindowManager.LayoutParams.FIRST_APPLICATION_WINDOW..WindowManager.LayoutParams.LAST_APPLICATION_WINDOW ||
                params.type == WindowManager.LayoutParams.TYPE_APPLICATION_ATTACHED_DIALOG)) {
            var context: Context? = view.context
            while (context is ContextWrapper) {
                if (context is PhoneControlActivity) {
                    assertTrue("PhoneControlActivity window attached without FLAG_SECURE",
                        params.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
                    break
                }
                context = context.baseContext
            }
        }
        super.addView(view, params)
    }
}
