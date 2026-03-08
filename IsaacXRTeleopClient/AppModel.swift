// SPDX-FileCopyrightText: Copyright (c) 2023-2024 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: LicenseRef-NvidiaProprietary
//
// NVIDIA CORPORATION, its affiliates and licensors retain all intellectual
// property and proprietary rights in and to this material, related
// documentation and any modifications thereto. Any use, reproduction,
// disclosure or distribution of this material and related documentation
// without an express license agreement from NVIDIA CORPORATION or
// its affiliates is strictly prohibited.

import RealityKit
import Foundation
import CloudXRKit
import SwiftUI
import ARKit
import Network

@Observable
class AppModel {
    var openImmersiveSpace: OpenImmersiveSpaceAction!
    var dismissImmersiveSpace: DismissImmersiveSpaceAction!
    var openWindow: OpenWindowAction!
    var dismissWindow: DismissWindowAction!

    let initPositionOffset = simd_float3(0, 0, 0)

    let cxrSession = CloudXRSession(config: CloudXRKit.Config())

    let hmdProperties = HmdProperties()

    let sessionEntity = Entity()

    static private let savedSettings = SavedSettings()

    var configWindowIsOpen: Bool = false {
        didSet {
            // Reopen the window if the stream is running.
            if !configWindowIsOpen && cxrSession.state == .connected {
                // We might get into a situation where we falsely identify the config window as closed,
                // especially when transitioning to immersive space open and when the headset is taken
                // off. Hence, before opening the window again, we make sure everything is closed.
                Task { @MainActor in
                    dismissWindow(id: configViewTitle)
                    openWindow(id: configViewTitle)
                    configWindowIsOpen = true
                }
            }
        }
    }

    var immersiveSpaceIsOpen: Bool = false

    var teleopRunning: Bool = false

    var ipAddress = savedSettings.ipAddress {
        didSet {
            Self.savedSettings.ipAddress = ipAddress
        }
    }

    var relayHost = savedSettings.relayHost {
        didSet {
            Self.savedSettings.relayHost = relayHost
        }
    }

    var relayPort = savedSettings.relayPort {
        didSet {
            Self.savedSettings.relayPort = relayPort
        }
    }

    var relayEnabled = savedSettings.relayEnabled {
        didSet {
            Self.savedSettings.relayEnabled = relayEnabled
        }
    }

    var pinchThreshold = savedSettings.pinchThreshold {
        didSet {
            Self.savedSettings.pinchThreshold = pinchThreshold
        }
    }

    private let blueprintRelayTracker = BlueprintHandTrackingRelay()

    func appScenePhaseChanged(to scenePhase: ScenePhase) {
        // If the app scene phase has changed to inactive, dismiss the immersive space as well.
        // This will automatically disconnect the session.
        if scenePhase == .background && immersiveSpaceIsOpen {
            Task { @MainActor in
                await dismissImmersiveSpace()
            }
        }
    }

    func windowScenePhaseChanged(to scenePhase: ScenePhase) {
        if scenePhase == .active {
            configWindowIsOpen = true
        } else if scenePhase == .background {
            // This may have false positives, hence before we re-open the window, we
            // make sure everything is closed.
            configWindowIsOpen = false
        }
    }

    @MainActor
    func onFirstWindowAppear(
        openImmersiveSpace: OpenImmersiveSpaceAction,
        dismissImmersiveSpace: DismissImmersiveSpaceAction,
        openWindow: OpenWindowAction,
        dismissWindow: DismissWindowAction
    ) {
        self.openImmersiveSpace = openImmersiveSpace
        self.dismissImmersiveSpace = dismissImmersiveSpace
        self.openWindow = openWindow
        self.dismissWindow = dismissWindow

        configWindowIsOpen = true

        // Make sure this happens before the IPD check.
        CloudXRKit.registerSystems()

        hmdProperties.beginIpdCheck(
            openImmersiveSpace: openImmersiveSpace
        )
    }

    func startBlueprintRelayIfNeeded() {
        guard relayEnabled else { return }
        let host = relayHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ipAddress : relayHost
        guard !host.isEmpty else {
            print("Blueprint relay host is empty; skipping relay startup.")
            return
        }
        blueprintRelayTracker.start(
            host: host,
            port: UInt16(clamping: relayPort),
            pinchThreshold: Float(pinchThreshold)
        )
    }

    func stopBlueprintRelayIfNeeded() {
        blueprintRelayTracker.stop()
    }
}

final class BlueprintVisionProRelayClient {
    private let connection: NWConnection
    private let encoder = JSONEncoder()
    private let queue = DispatchQueue(label: "blueprint.visionpro.relay")
    private var started = false

    init(host: String, port: UInt16) {
        let nwHost = NWEndpoint.Host(host)
        let nwPort = NWEndpoint.Port(rawValue: port) ?? .init(integerLiteral: 49111)
        connection = NWConnection(host: nwHost, port: nwPort, using: .tcp)
    }

    func start() {
        guard !started else { return }
        started = true
        connection.start(queue: queue)
    }

    func stop() {
        connection.cancel()
        started = false
    }

    func sendPoseDelta(_ translation: SIMD3<Float>, _ rotationRPY: SIMD3<Float>, pinch: Bool) {
        let packet = BlueprintHandPosePacket(
            right_hand: .init(
                translation: [translation.x, translation.y, translation.z],
                rotation_rpy: [rotationRPY.x, rotationRPY.y, rotationRPY.z]
            ),
            gestures: .init(pinch: pinch),
            done: false
        )
        send(packet)
    }

    func finish() {
        send(BlueprintDonePacket(done: true))
    }

    private func send<T: Encodable>(_ packet: T) {
        guard started else { return }
        do {
            let payload = try encoder.encode(packet) + Data([0x0A])
            connection.send(content: payload, completion: .contentProcessed { _ in })
        } catch {
            print("Blueprint relay send failed: \(error)")
        }
    }
}

private struct BlueprintHandPosePacket: Codable {
    struct HandPose: Codable {
        let translation: [Float]
        let rotation_rpy: [Float]
    }

    struct Gestures: Codable {
        let pinch: Bool
    }

    let right_hand: HandPose
    let gestures: Gestures
    let done: Bool
}

private struct BlueprintDonePacket: Codable {
    let done: Bool
}

final class BlueprintHandTrackingRelay {
    private let arSession = ARKitSession()
    private let handTrackingProvider = HandTrackingProvider()
    private var trackingTask: Task<Void, Never>?
    private var latestRightHandTransform: simd_float4x4?
    private var latestPinch: Bool = false
    private var previousTranslation: SIMD3<Float>?
    private var previousRotationRPY: SIMD3<Float>?
    private var relayClient: BlueprintVisionProRelayClient?
    private var pinchThreshold: Float = 0.035

    func start(host: String, port: UInt16, pinchThreshold: Float) {
        guard relayClient == nil else { return }
        self.pinchThreshold = pinchThreshold
        let client = BlueprintVisionProRelayClient(host: host, port: port)
        client.start()
        relayClient = client

        trackingTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try await arSession.run([handTrackingProvider])
                for await update in handTrackingProvider.anchorUpdates {
                    guard update.anchor.chirality == .right else { continue }
                    latestRightHandTransform = update.anchor.originFromAnchorTransform
                    latestPinch = self.isPinching(update.anchor)
                    self.pushLatestSample()
                }
            } catch {
                print("Blueprint hand tracking relay failed: \(error)")
            }
        }
    }

    func stop() {
        trackingTask?.cancel()
        trackingTask = nil
        relayClient?.finish()
        relayClient?.stop()
        relayClient = nil
        previousTranslation = nil
        previousRotationRPY = nil
    }

    private func pushLatestSample() {
        guard let transform = latestRightHandTransform else { return }
        let translation = SIMD3<Float>(
            transform.columns.3.x,
            transform.columns.3.y,
            transform.columns.3.z
        )
        let rotation = extractEulerRPY(from: transform)

        let previousT = previousTranslation ?? translation
        let previousR = previousRotationRPY ?? rotation
        let deltaT = translation - previousT
        let deltaR = rotation - previousR
        previousTranslation = translation
        previousRotationRPY = rotation

        relayClient?.sendPoseDelta(deltaT, deltaR, pinch: latestPinch)
    }

    private func isPinching(_ handAnchor: HandAnchor) -> Bool {
        guard
            let handSkeleton = handAnchor.handSkeleton,
            let thumbTip = handSkeleton.joint(.thumbTip),
            let indexTip = handSkeleton.joint(.indexFingerTip),
            thumbTip.isTracked,
            indexTip.isTracked
        else {
            return false
        }

        let thumbPose = simd_mul(handAnchor.originFromAnchorTransform, thumbTip.anchorFromJointTransform)
        let indexPose = simd_mul(handAnchor.originFromAnchorTransform, indexTip.anchorFromJointTransform)
        let thumbPosition = SIMD3<Float>(thumbPose.columns.3.x, thumbPose.columns.3.y, thumbPose.columns.3.z)
        let indexPosition = SIMD3<Float>(indexPose.columns.3.x, indexPose.columns.3.y, indexPose.columns.3.z)
        return simd_distance(thumbPosition, indexPosition) < pinchThreshold
    }

    private func extractEulerRPY(from transform: simd_float4x4) -> SIMD3<Float> {
        let pitch = asin(-transform.columns.2.x)
        let roll = atan2(transform.columns.2.y, transform.columns.2.z)
        let yaw = atan2(transform.columns.1.x, transform.columns.0.x)
        return SIMD3<Float>(roll, pitch, yaw)
    }
}
