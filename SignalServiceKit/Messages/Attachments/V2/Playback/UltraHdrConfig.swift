//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Utility for deciding whether to render gain map ("UltraHDR") photos in HDR.
public enum UltraHdrConfig {
    /// Whether received gain map photos should be rendered in HDR in the
    /// full-screen media viewer. Timeline thumbnails are unaffected.
    public static func isEnabled(with remoteConfig: RemoteConfig) -> Bool {
        if DebugFlags.mediaPreviewUltraHdr.get() {
            return true
        }

        guard remoteConfig.mediaPreviewUltraHdr else {
            return false
        }

        // ImageIO only recognizes the ISO 21496-1 signaling that Android writes
        // as of iOS 18; older versions have to rely on the Adobe/Google gain map
        // alone, so the minimum is server-controlled.
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
            majorVersion: Int(remoteConfig.mediaPreviewUltraHdrMinIosVersion),
            minorVersion: 0,
            patchVersion: 0,
        ))
    }
}
