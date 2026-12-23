import Darwin

/// Hands freed malloc pages back to the OS. After a burst (Study window closed, full companion
/// push) the heap shrinks but malloc keeps the emptied pages dirty, so the footprint stayed near
/// the peak (179 MB footprint for 77 MB of live objects) until the system was under pressure.
enum MemoryRelief {
    static func release() {
        malloc_zone_pressure_relief(nil, 0)
    }
}
