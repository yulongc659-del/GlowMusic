import Darwin
import Foundation
import Metal
import os

enum StagePerformance {
    // Read once. No clocks, signposts, or memory queries on the disabled path.
    static let enabled = ProcessInfo.processInfo.environment["GLOW_STAGE_PERF"] == "1"
    private static let signposter = OSSignposter(subsystem: "com.glowmusic.stage", category: "Performance")

    static func begin(_ name: StaticString) -> OSSignpostIntervalState? {
        guard enabled, signposter.isEnabled else { return nil }
        return signposter.beginInterval(name, id: signposter.makeSignpostID())
    }

    static func end(_ name: StaticString, _ state: OSSignpostIntervalState?) {
        if let state { signposter.endInterval(name, state) }
    }

    static func recordGPUFrame(_ commandBuffer: MTLCommandBuffer) {
        guard commandBuffer.status == .completed,
              commandBuffer.gpuStartTime > 0, commandBuffer.gpuEndTime >= commandBuffer.gpuStartTime else { return }
        let durationMs = (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000
        signposter.emitEvent("GPU Frame", "gpu_ms=\(durationMs)")
    }

    static func recordFrameInterval(_ durationMs: Double) {
        signposter.emitEvent("Frame Interval", "frame_ms=\(durationMs)")
    }

    static func recordMemory(device: MTLDevice) {
        guard signposter.isEnabled else { return }
        let metalBytes = device.currentAllocatedSize
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        if let footprint = physicalFootprint() {
            signposter.emitEvent("Memory", "footprint_bytes=\(footprint) metal_bytes=\(metalBytes) thermal_state=\(thermal)")
        } else {
            signposter.emitEvent("Memory", "metal_bytes=\(metalBytes) thermal_state=\(thermal)")
        }
    }

    private static func physicalFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { words in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), words, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }
}
