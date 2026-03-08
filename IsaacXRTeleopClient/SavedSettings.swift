// SPDX-FileCopyrightText: Copyright (c) 2023-2024 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: LicenseRef-NvidiaProprietary
//
// NVIDIA CORPORATION, its affiliates and licensors retain all intellectual
// property and proprietary rights in and to this material, related
// documentation and any modifications thereto. Any use, reproduction,
// disclosure or distribution of this material and related documentation
// without an express license agreement from NVIDIA CORPORATION or
// its affiliates is strictly prohibited.

import SwiftUI
import CloudXRKit

struct SavedSettings {
    static private let ipAddressKey = "ipAddress"
    static private let relayHostKey = "relayHost"
    static private let relayPortKey = "relayPort"
    static private let relayEnabledKey = "relayEnabled"
    static private let pinchThresholdKey = "pinchThreshold"

    // The IP address of the remote host that is running a CloudXR server.
    @AppStorage(ipAddressKey) var ipAddress: String = ""
    @AppStorage(relayHostKey) var relayHost: String = ""
    @AppStorage(relayPortKey) var relayPort: Int = 49111
    @AppStorage(relayEnabledKey) var relayEnabled: Bool = true
    @AppStorage(pinchThresholdKey) var pinchThreshold: Double = 0.035
}
