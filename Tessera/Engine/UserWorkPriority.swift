import Foundation
import Darwin

/// Keeps the main thread at user priority while the user's own work runs,
/// even when Tessera has no window on screen.
///
/// macOS gives an app with no on-screen window the `TASK_NONUI_APPLICATION`
/// role. That role caps every thread, the user-interactive main thread
/// included, at legacy QoS (priority 31), level with every compiler on the
/// host. Under heavy load the capped main thread decays below busy threads and
/// waits seconds for a core. A `ProcessInfo` activity declines App Nap but does
/// not change the role, so while work runs the task also declares the default
/// application role ("may render UI"). A visible app keeps the role the system
/// gave it. The system replaces the declared role on its next app-state change;
/// the kernel does not let a task set `TASK_NONUI_APPLICATION` on itself.
@MainActor
final class UserWorkPriority {
    private var activity: NSObjectProtocol?
    private let readRole: () -> task_role_t
    private let declareRole: (task_role_t) -> Void

    var isHeld: Bool { activity != nil }

    init(readRole: @escaping () -> task_role_t = { UserWorkPriority.role },
         declareRole: @escaping (task_role_t) -> Void = UserWorkPriority.declare) {
        self.readRole = readRole
        self.declareRole = declareRole
    }

    func update(busy: Bool) {
        if busy, activity == nil {
            // Idle system sleep stays allowed; only App Nap is declined.
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Reading or changing disk contents")
            if readRole() == TASK_NONUI_APPLICATION { declareRole(TASK_DEFAULT_APPLICATION) }
        } else if !busy, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    nonisolated static var role: task_role_t {
        var policy = task_category_policy_data_t(role: TASK_UNSPECIFIED)
        var count = mach_msg_type_number_t(MemoryLayout<task_category_policy_data_t>.size / MemoryLayout<integer_t>.size)
        var getDefault: boolean_t = 0
        let result = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_policy_get(mach_task_self_, task_policy_flavor_t(TASK_CATEGORY_POLICY), $0, &count, &getDefault)
            }
        }
        return result == KERN_SUCCESS ? policy.role : TASK_UNSPECIFIED
    }

    nonisolated static func declare(_ role: task_role_t) {
        var policy = task_category_policy_data_t(role: role)
        let count = mach_msg_type_number_t(MemoryLayout<task_category_policy_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_policy_set(mach_task_self_, task_policy_flavor_t(TASK_CATEGORY_POLICY), $0, count)
            }
        }
    }
}
