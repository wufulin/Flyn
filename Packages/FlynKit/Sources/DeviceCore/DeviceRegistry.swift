import Foundation

/// 设备发现候选记录（来自 ADB、Bonjour、AirPlay 或本地回放）。
public struct DiscoveredDeviceCandidate: Sendable, Equatable {
    public let platform: DevicePlatform
    public let verifiedIdentity: DeviceIdentityToken?
    public let displayName: String
    public let transport: TransportKind

    public init(
        platform: DevicePlatform,
        verifiedIdentity: DeviceIdentityToken? = nil,
        displayName: String,
        transport: TransportKind
    ) {
        self.platform = platform
        self.verifiedIdentity = verifiedIdentity
        self.displayName = displayName
        self.transport = transport
    }
}

/// 设备注册表与显示器分组管理。
///
/// 不变量：
/// 1. 仅在 `verifiedIdentity` 严格一致且平台相同时才复用已有内部 UUID；
/// 2. 禁止按设备名称、传输地址或列表位置合并候选设备，避免同名手机错配串控；
/// 3. 拔下副屏时，将该显示器上的设备按原顺序迁回主屏，并返回受影响设备列表以便上层取消进行中的手势。
public actor DeviceRegistry {
    private var records: [UUID: DeviceRecord] = [:]
    private var orderedIDs: [UUID] = []
    private var displays: [String: DisplayGroup]

    public init(mainDisplayName: String = "内建显示器") {
        let main = DisplayGroup(id: DisplayGroup.mainDisplayID, name: mainDisplayName, isMain: true, deviceOrder: [])
        self.displays = [main.id: main]
    }

    public func allRecords() -> [DeviceRecord] {
        orderedIDs.compactMap { records[$0] }
    }

    public func record(for deviceID: UUID) -> DeviceRecord? {
        records[deviceID]
    }

    public func displayGroups() -> [DisplayGroup] {
        displays.values.sorted { lhs, rhs in
            if lhs.isMain != rhs.isMain { return lhs.isMain }
            return lhs.id < rhs.id
        }
    }

    /// 登记或更新发现的候选设备。
    /// 若无经过核实的 `verifiedIdentity`，一律创建新候选记录，绝不按同名合并。
    @discardableResult
    public func registerOrUpdate(
        candidate: DiscoveredDeviceCandidate,
        preferredDisplayID: String = DisplayGroup.mainDisplayID
    ) -> (record: DeviceRecord, isNew: Bool) {
        if let verifiedIdentity = candidate.verifiedIdentity,
           let existingID = orderedIDs.first(where: { id in
               guard let existing = records[id] else { return false }
               return existing.platform == candidate.platform && existing.verifiedIdentity == verifiedIdentity
           }),
           var existing = records[existingID] {
            existing.displayName = candidate.displayName
            existing.transport = candidate.transport
            records[existingID] = existing
            return (existing, false)
        }

        let targetDisplayID = displays[preferredDisplayID] != nil ? preferredDisplayID : DisplayGroup.mainDisplayID
        let record = DeviceRecord(
            platform: candidate.platform,
            verifiedIdentity: candidate.verifiedIdentity,
            displayName: candidate.displayName,
            transport: candidate.transport,
            displayGroupID: targetDisplayID
        )
        records[record.id] = record
        orderedIDs.append(record.id)
        displays[targetDisplayID]?.deviceOrder.append(record.id)
        return (record, true)
    }

    /// 注册外部或本地已构造的设备记录（例如本地回放样机）。
    @discardableResult
    public func insert(_ record: DeviceRecord) -> DeviceRecord {
        var mutable = record
        if displays[mutable.displayGroupID] == nil {
            mutable.displayGroupID = DisplayGroup.mainDisplayID
        }
        records[mutable.id] = mutable
        if !orderedIDs.contains(mutable.id) {
            orderedIDs.append(mutable.id)
        }
        if displays[mutable.displayGroupID]?.deviceOrder.contains(mutable.id) == false {
            displays[mutable.displayGroupID]?.deviceOrder.append(mutable.id)
        }
        return mutable
    }

    public func remove(deviceID: UUID) {
        guard let removed = records.removeValue(forKey: deviceID) else { return }
        orderedIDs.removeAll { $0 == deviceID }
        displays[removed.displayGroupID]?.deviceOrder.removeAll { $0 == deviceID }
    }

    /// 注册一块显示器分组。
    public func upsertDisplay(id: String, name: String, isMain: Bool = false) {
        if var existing = displays[id] {
            existing.name = name
            existing.isMain = isMain
            displays[id] = existing
        } else {
            displays[id] = DisplayGroup(id: id, name: name, isMain: isMain, deviceOrder: [])
        }
    }

    /// 将设备移动到另一块显示器，保持各自顺序。
    @discardableResult
    public func assign(deviceID: UUID, toDisplay displayID: String) -> Bool {
        guard var record = records[deviceID], displays[displayID] != nil else { return false }
        let oldDisplay = record.displayGroupID
        guard oldDisplay != displayID else { return true }
        displays[oldDisplay]?.deviceOrder.removeAll { $0 == deviceID }
        record.displayGroupID = displayID
        records[deviceID] = record
        displays[displayID]?.deviceOrder.append(deviceID)
        return true
    }

    /// 处理副屏断开：将原副屏上的设备按原顺序迁回主屏，并返回需要取消进行中手势的设备 ID。
    public func handleDisplayDisconnected(displayID: String) -> [UUID] {
        guard displayID != DisplayGroup.mainDisplayID,
              let removedGroup = displays.removeValue(forKey: displayID) else {
            return []
        }

        let migratedIDs = removedGroup.deviceOrder.filter { records[$0] != nil }
        for id in migratedIDs {
            if var rec = records[id] {
                rec.displayGroupID = DisplayGroup.mainDisplayID
                records[id] = rec
                if displays[DisplayGroup.mainDisplayID]?.deviceOrder.contains(id) == false {
                    displays[DisplayGroup.mainDisplayID]?.deviceOrder.append(id)
                }
            }
        }
        return migratedIDs
    }

    public func devices(inDisplay displayID: String) -> [DeviceRecord] {
        guard let group = displays[displayID] else { return [] }
        return group.deviceOrder.compactMap { records[$0] }
    }
}
