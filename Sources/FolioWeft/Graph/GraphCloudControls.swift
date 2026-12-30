import SwiftUI

/// Input and rendering take a snapshot, never a defaults lookup per event or file.
struct GraphCloudControls: Equatable, Sendable {
    var invertOrbit = false
    var invertLook = false
    var fadeNearby = false
}

struct GraphCloudPreferences: DynamicProperty {
    @AppStorage("graph.cloud.invertOrbit") var invertOrbit = false
    @AppStorage("graph.cloud.invertLook") var invertLook = false
    @AppStorage("graph.cloud.fadeNearby") var fadeNearby = false

    var controls: GraphCloudControls {
        GraphCloudControls(invertOrbit: invertOrbit, invertLook: invertLook, fadeNearby: fadeNearby)
    }
}

/// Only the input surface needs these values. Moving a slider shouldn't
/// invalidate the graph projection, or read defaults on every mouse event.
struct GraphCloudSpeedPreferences: DynamicProperty {
    @AppStorage("graph.cloud.orbitSensitivity") var orbit = 1.0
    @AppStorage("graph.cloud.lookSensitivity") var look = 1.0
    @AppStorage("graph.cloud.movementSpeed") var movement = 1.0

    static let limits = 0.25...2.0

    static func bounded(_ value: Double) -> Double {
        guard value.isFinite else { return 1 }
        return min(limits.upperBound, max(limits.lowerBound, value))
    }
}

struct GraphCloudSettings: View {
    private var preferences = GraphCloudPreferences()
    private var speeds = GraphCloudSpeedPreferences()

    var body: some View {
        speed("Orbit sensitivity", value: speeds.$orbit, identifier: "graph-cloud-orbit-sensitivity")
            .help("How far the cloud rotates when you drag with the left mouse button.")
        speed("Look sensitivity", value: speeds.$look, identifier: "graph-cloud-look-sensitivity")
            .help("How far you turn when you right-drag or Control-drag.")
        speed("WASD speed", value: speeds.$movement, identifier: "graph-cloud-movement-speed")
            .help("Travel speed for WASD and Q/E. Hold Shift to move three times faster.")
        Button("Reset speeds to 100%") {
            speeds.orbit = 1
            speeds.look = 1
            speeds.movement = 1
        }
        .disabled(speeds.orbit == 1 && speeds.look == 1 && speeds.movement == 1)
        .accessibilityIdentifier("graph-cloud-reset-speeds")
        Toggle(isOn: preferences.$invertOrbit) {
            Text("Invert vertical orbit").frame(maxWidth: .infinity, alignment: .leading)
        }
        .help("Normally, dragging up moves the front of the cloud up. Turn this on to move it down.")
        .accessibilityIdentifier("graph-cloud-invert-orbit")
        Toggle(isOn: preferences.$invertLook) {
            Text("Invert vertical look").frame(maxWidth: .infinity, alignment: .leading)
        }
        .help("Normally, right-dragging or Control-dragging up looks up. Turn this on to look down.")
        .accessibilityIdentifier("graph-cloud-invert-look")
        Toggle(isOn: preferences.$fadeNearby) {
            Text("Fade nearby nodes").frame(maxWidth: .infinity, alignment: .leading)
        }
        .help("Make nodes transparent as you fly close to them so you can see past them.")
        .accessibilityIdentifier("graph-cloud-fade-nearby")
        Text("Applies to 3D Cloud in all vaults on this Mac.")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func speed(_ title: String, value: Binding<Double>, identifier: String) -> some View {
        let ratio = Binding(
            get: { GraphCloudSpeedPreferences.bounded(value.wrappedValue) },
            set: { value.wrappedValue = GraphCloudSpeedPreferences.bounded($0) }
        )
        return GraphPercentageSlider(title: title, value: ratio, range: GraphCloudSpeedPreferences.limits,
                                     step: 0.05, identifier: identifier)
    }
}
