import CKernel

/// CPU capacity, and the hints each CPU publishes for the power service.
extension Scheduler {
    /// CPUs whose capacity or power hints changed and aren't in the shared
    /// pages yet (published once the scheduler lock is dropped).
    nonisolated(unsafe) private static var publishPending: UInt64 = 0

    /// Sets a CPU's capacity (the user-space power service's privileged
    /// call, from `_CPC`). Returns whether its admitted reservations still
    /// fit under the bound; they are not revoked if not.
    @discardableResult
    static func setCapacity(cpu: Int, _ capacity: UInt64) -> Bool {
        locked { setCapacityLocked(cpu, capacity) }
    }

    private static func setCapacityLocked(_ cpu: Int, _ capacity: UInt64) -> Bool {
        cpus[cpu].capacity = max(1, min(capacity, SchedScale.capacityOne))
        var admitted: UInt64 = 0
        var cursor = contexts
        while let context = cursor {
            if context.pointee.cpu == cpu {
                context.pointee.wallUtilization = context.pointee.profile.params.utilization * SchedScale.capacityOne
                    / cpus[cpu].capacity
                admitted += context.pointee.wallUtilization
            }
            cursor = context.pointee.next
        }
        cpus[cpu].admitted = admitted
        recomputePowerHints(cpu)
        return admitted <= admissionBound
    }

    /// cpu_set_info CAPACITY (D216): `cpu` runs at `scale`/1024 of its own
    /// capacity now. Nothing is done where that is what it already is. The
    /// CPU is kicked, so that a deadline thread there has its slice set again.
    static func setScale(cpu: Int, _ scale: UInt64) {
        locked {
            let wanted = max(1, cpus[cpu].ownCapacity * scale / SchedScale.capacityOne)
            guard wanted != cpus[cpu].capacity else { return }
            _ = setCapacityLocked(cpu, wanted)
            if cpu != Int(Cpu.current), cpus[cpu].ready { kick(cpu) }
        }
    }

    /// Writes the shared pages for CPUs whose hints changed (outside the
    /// scheduler lock: SharedPages reads through it).
    static func publishPowerHints() {
        let pending = locked { () -> UInt64 in
            let pending = publishPending
            publishPending = 0
            return pending
        }
        for cpu in 0..<Smp.count where pending & (1 << UInt64(cpu)) != 0 { SharedPages.publish(cpu: cpu) }
    }

    static func capacity(cpu: Int) -> UInt64 { locked { cpus[cpu].capacity } }

    /// K15c: an idle `cpu` wakes to choose its idle state again (a new
    /// table, or a new bound, takes effect at once).
    static func reevaluateIdle(cpu: Int) {
        locked { kickIfIdle(cpu) }
    }

    private static func kickIfIdle(_ cpu: Int) {
        guard cpu != Int(Cpu.current), cpus[cpu].ready, let running = cpus[cpu].current,
              running.pointee.isIdle else { return }
        kick(cpu)
    }

    /// `cpu`'s wake-latency bound, unlocked (the idle governor's read: a
    /// stale value lasts one idle).
    static func wakeLatencyBound(cpu: Int) -> UInt64 { cpus[cpu].wakeLatencyBound }

    /// The wake-latency bound and frequency floor `cpu` publishes for the
    /// power service (KP enforces them; these are the hooks).
    static func powerHints(cpu: Int) -> (wakeLatency: UInt64, frequencyFloor: UInt64) {
        locked { (cpus[cpu].wakeLatencyBound, cpus[cpu].frequencyFloor) }
    }

    /// K15c: interrupts routed to a CPU with a deadline profile: (object
    /// address, CPU, the profile's parameters). Lock held.
    nonisolated(unsafe) private static var interruptLatency = UniqueArray<(UInt64, Int, DeadlineParams)>()

    /// An interrupt object's deadline demand on `cpu` (nil: none, or gone).
    static func setInterruptLatency(_ object: UInt64, cpu: Int, _ params: DeadlineParams?) {
        locked {
            var touched = InlineArray<2, Int>(repeating: -1)
            var i = 0
            while i < interruptLatency.count {
                if interruptLatency[i].0 == object {
                    touched[0] = interruptLatency[i].1
                    _ = interruptLatency.remove(at: i)
                } else {
                    i += 1
                }
            }
            if let params {
                interruptLatency.append((object, cpu, params))
                touched[1] = cpu
            }
            for j in 0..<2 where touched[j] >= 0 && touched[j] < Smp.count { recomputePowerHints(touched[j]) }
        }
    }

    /// Wake latency: the least slack (deadline minus the wall time its
    /// budget needs here) among the reservations admitted on `cpu`, and
    /// (K15c) the interrupts routed there with a deadline profile.
    static func recomputePowerHints(_ cpu: Int) {
        var latency = UInt64.max
        func demand(_ params: DeadlineParams) {
            let wall = params.capacity * SchedScale.capacityOne / cpus[cpu].capacity
            latency = min(latency, params.deadline > wall ? params.deadline - wall : 0)
        }
        var cursor = contexts
        while let context = cursor {
            if context.pointee.cpu == cpu { demand(context.pointee.profile.params) }
            cursor = context.pointee.next
        }
        for i in 0..<interruptLatency.count where interruptLatency[i].1 == cpu { demand(interruptLatency[i].2) }
        // An idle CPU chose its state for the old bound: woken, it chooses
        // again (K15c: a deep state must not outlast a new real-time
        // demand; Linux does the same when latency constraints change).
        if latency != cpus[cpu].wakeLatencyBound { kickIfIdle(cpu) }
        cpus[cpu].wakeLatencyBound = latency
        cpus[cpu].frequencyFloor = cpus[cpu].admitted
        publishPending |= 1 << UInt64(cpu)
    }
}
