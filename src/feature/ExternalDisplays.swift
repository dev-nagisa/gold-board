import CoreGraphics
import Foundation

/**
 CoreGraphics 私有接口的外接屏软断开封装。

 效果等同于拔掉 HDMI：显示器从当前显示拓扑里消失、GPU 停止输出、屏幕进入待机。
 系统会话内可随时重新启用；缺私有符号时 isAvailable 为 false，调用方退回旧的亮度逻辑。
 */
enum ExternalDisplays {
    private typealias ConfigureEnabled = @convention(c) (CGDisplayConfigRef, CGDirectDisplayID, Bool) -> CGError
    private typealias GetDisplayList = @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>) -> CGError

    /// 两个私有符号在部分系统版本里可能只从 SkyLight 导出，按顺序探测。
    private static let configure: ConfigureEnabled? = symbol("CGSConfigureDisplayEnabled")
        .map { unsafeBitCast($0, to: ConfigureEnabled.self) }
    private static let getList: GetDisplayList? = symbol("CGSGetDisplayList")
        .map { unsafeBitCast($0, to: GetDisplayList.self) }

    private static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        let paths = [
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        ]
        for path in paths {
            guard let handle = dlopen(path, RTLD_LAZY), let pointer = dlsym(handle, name) else { continue }
            return pointer
        }
        return nil
    }

    /// 运行时探测私有接口是否齐全；缺失时不进行任何断开操作，由调用方走旧逻辑。
    static var isAvailable: Bool { configure != nil && getList != nil }

    /// 持久化键：异常退出后用于把外接屏接回来。
    private static let savedKey = "GoldFloat.disconnectedExternalIDs"

    /// 软件禁用后仍会被 CGSGetDisplayList 列出（online 为 0）；查询失败时返回 nil。
    private static func listedDisplays() -> [CGDirectDisplayID]? {
        guard let getList else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard getList(32, &displays, &count) == .success else { return nil }
        return Array(displays.prefix(Int(count)))
    }

    /// 所有显示器（含被软断开的与系统占位用的幽灵项）；列表查询失败时退回 active 列表。
    static func allDisplays() -> [CGDirectDisplayID] {
        listedDisplays() ?? activeDisplays()
    }

    /// 当前在线的显示器；整机熄屏时可能返回空。
    static func activeDisplays() -> [CGDirectDisplayID] {
        var displays = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &displays, &count) == .success else { return [] }
        return Array(displays.prefix(Int(count)))
    }

    /// 内置屏当前是否点亮（熄屏期间为 false）。
    static var builtinActive: Bool {
        activeDisplays().contains { CGDisplayIsBuiltin($0) != 0 }
    }

    /// 0 / 0xFFFFFFFF / "unkn" 是外接屏拔掉或关机后系统留下的占位项，不算真实显示器。
    private static func isRealMonitor(_ id: CGDirectDisplayID) -> Bool {
        let vendor = CGDisplayVendorNumber(id)
        return vendor != 0 && vendor != 0xFFFF_FFFF && vendor != 0x756E_6B6E
    }

    /**
     当前连着的外接显示器（不含内置屏、离线占位项与虚拟占位项）。

     熄屏时 CGDisplayIsActive 为空但 CGDisplayIsOnline 仍为真，因此这里用 online 判断，
     保证熄屏之后再断开也能拿到目标；幽灵项的 online 为 0，会被过滤掉。
     */
    static func connectedExternals() -> [CGDirectDisplayID] {
        allDisplays().filter {
            CGDisplayIsBuiltin($0) == 0 && CGDisplayIsOnline($0) != 0 && isRealMonitor($0)
        }
    }

    /** 断开指定的外接显示器（缺省为所有当前在线外接屏）；成功断开的 ID 会持久化，便于解锁或异常重启后恢复。 */
    @discardableResult
    static func disconnectExternals(_ ids: [CGDirectDisplayID]? = nil) -> [CGDirectDisplayID] {
        let targets = (ids ?? connectedExternals()).filter { CGDisplayIsBuiltin($0) == 0 && isRealMonitor($0) }
        guard !targets.isEmpty else { return [] }
        let changed = apply(enabled: false, ids: targets)
        if !changed.isEmpty {
            saveIDs(savedIDs() + changed)
        }
        return changed
    }

    /** 重新启用之前断开的外接显示器；全部恢复后清空持久化记录。 */
    @discardableResult
    static func restoreExternals() -> Bool {
        let saved = savedIDs()
        guard !saved.isEmpty else { return false }
        // 列表查询失败时保留记录，下次解锁或拓扑变化再试，避免把还连着的屏当成已拔掉。
        guard let listed = listedDisplays() else {
            NSLog("GoldFloat: CGSGetDisplayList failed, keeping saved external display ids")
            return false
        }
        let present = Set(listed)
        let targets = saved.filter { present.contains($0) && CGDisplayIsBuiltin($0) == 0 && isRealMonitor($0) }
        guard !targets.isEmpty else {
            clearSavedIDs()
            return false
        }
        let changed = apply(enabled: true, ids: targets)
        // 中途拔掉、换了接口导致旧 ID 失效时，只保留真正还存在的目标，避免陈旧记录一直留着
        let remaining = targets.filter { !changed.contains($0) }
        if remaining.isEmpty {
            clearSavedIDs()
            return true
        }
        NSLog("GoldFloat: failed to restore displays \(remaining)")
        saveIDs(remaining)
        return false
    }

    /// 一个配置事务里切换多个显示器的启用状态。
    private static func apply(enabled: Bool, ids: [CGDirectDisplayID]) -> [CGDirectDisplayID] {
        guard let configure, !ids.isEmpty else { return [] }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return [] }
        var changed: [CGDirectDisplayID] = []
        for id in ids where CGDisplayIsBuiltin(id) == 0 {
            if configure(config, id, enabled) == .success {
                changed.append(id)
            }
        }
        guard !changed.isEmpty else {
            CGCancelDisplayConfiguration(config)
            return []
        }
        // forSession：注销或重启后系统自动恢复，不会把屏幕永久留在断开状态
        guard CGCompleteDisplayConfiguration(config, .forSession) == .success else {
            NSLog("GoldFloat: display configuration failed (enabled=\(enabled))")
            return []
        }
        return changed
    }

    static func savedIDs() -> [CGDirectDisplayID] {
        let raw = UserDefaults.standard.array(forKey: savedKey) ?? []
        return raw.compactMap { ($0 as? NSNumber)?.uint32Value }.filter { $0 != 0 }
    }

    private static func saveIDs(_ ids: [CGDirectDisplayID]) {
        UserDefaults.standard.set(Array(Set(ids)).map { Int($0) }, forKey: savedKey)
    }

    private static func clearSavedIDs() {
        UserDefaults.standard.removeObject(forKey: savedKey)
    }
}
