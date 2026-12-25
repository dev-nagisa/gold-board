import AppKit
import CoreGraphics

/** 内置屏亮度读写：DisplayServices 私有框架，外接屏不支持（需 DDC）。 */
enum BuiltinBrightness {
    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
                                       RTLD_NOW)
    private static let getSymbol: GetBrightness? = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }
        .map { unsafeBitCast($0, to: GetBrightness.self) }
    private static let setSymbol: SetBrightness? = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }
        .map { unsafeBitCast($0, to: SetBrightness.self) }

    /// 内置屏的 displayID；没有内置屏（如纯外接）时返回 nil。
    static var builtinDisplay: CGDirectDisplayID? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(8, &displays, &count) == .success else { return nil }
        for index in 0..<Int(count) where CGDisplayIsBuiltin(displays[index]) != 0 {
            return displays[index]
        }
        return nil
    }

    static func read() -> Float? {
        guard let display = builtinDisplay, let getSymbol else { return nil }
        var level: Float = -1
        guard getSymbol(display, &level) == 0 else { return nil }
        return level
    }

    @discardableResult
    static func write(_ level: Float) -> Bool {
        guard let display = builtinDisplay, let setSymbol else { return false }
        return setSymbol(display, max(0, min(1, level))) == 0
    }
}

/**
 锁屏后延时熄屏：监听系统锁屏/解锁通知，10 秒后熄灭内置屏，5 分钟后再断开外接屏。

  - 有内置屏亮着：10 秒后把内置屏亮度压到 0；私有 API 可用时，锁屏满 5 分钟再软断开外接屏（等效拔 HDMI）。
  - 不调用 displaysleepnow：显示器保持逻辑点亮（配合 caffeinate -d），避免系统按空闲计时进入休眠。
  - 合盖或无内置屏：无法安全压亮度，不处理，避免断开唯一显示源导致黑屏。
 - 私有 API 不可用/断开失败：保持旧逻辑，只把内置屏亮度降到 0，外接屏保持点亮。
 - 解锁时内置屏已经由用户唤醒，再依次恢复外接屏。
 */
final class ScreenLockWatcher: NSObject {
    static let shared = ScreenLockWatcher()

    /// 本轮锁屏的处理方式；`.none` 表示尚未处理或处理失败待重试。
    private enum LockOffMode {
        case none, dimmed, dimmedDisconnected
    }

    /// 锁屏后等待多久再熄屏，留出解锁反悔的余地。
    private let delay: TimeInterval = 10
    /// 锁屏后等待多久再断开外接屏（从锁屏起算）。
    private let externalDelay: TimeInterval = 300
    /// 旧逻辑：上次熄屏前记下的内置屏亮度，用于解锁恢复。
    private var savedLevel: Float?
    private var pendingDim: DispatchWorkItem?
    private var pendingDisconnect: DispatchWorkItem?
    /// 本轮锁屏的处理结果，避免 5 秒轮询重复触发。
    private var lockOffMode: LockOffMode = .none
    /// 当前锁屏周期内软断开失败的显示器，避免反复尝试同一声明不支持断开的设备。
    private var failedDisconnectIDs: Set<CGDirectDisplayID> = []
    /// 显示器拓扑变化防抖任务。
    private var displayChangeWork: DispatchWorkItem?
    /// 外接屏恢复失败次数；连续失败后停止自动轮询，等下次解锁或拓扑变化再试。
    private var restoreFailures = 0
    private let maxRestoreFailures = 3

    private let store = SettingsStore.shared
    private let savedKey = "GoldFloat.brightnessBeforeDim"

    /// 异步恢复外接屏的轮询状态。
    private var restoreScheduled = false
    private var restoreDeadline = Date()
    private var clock: Timer?
    private var signalSources: [DispatchSourceSignal] = []

    private var handledLock: Bool { lockOffMode != .none }

    private override init() {
        super.init()
    }

    /// 开始监听；启动时清理上次异常退出遗留的亮度/外接屏状态。
    func start() {
        restoreIfLeftDimmed()
        let center = DistributedNotificationCenter.default
        let pairs: [(String, Selector)] = [
            ("com.apple.screenIsLocked", #selector(handleLocked)),
            ("com.apple.screenIsUnlocked", #selector(handleUnlocked)),
        ]
        for (name, selector) in pairs {
            center.addObserver(self, selector: selector, name: NSNotification.Name(name), object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(handleDisplaysChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)

        // 未锁屏时如果上次异常退出把外接断开了，立刻接回来；锁屏状态则等解锁后再恢复。
        if !Self.isLocked {
            scheduleExternalRestore()
        }

        // SIGTERM/SIGINT 不会走 applicationWillTerminate，退出前先把外接屏接回来。
        for sig in [SIGTERM, SIGINT] {
            _ = signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.stop()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }

        // 兜底：锁屏通知偶发丢失时，用状态轮询校正。
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.syncState() }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    /// 恢复亮度并停止监听（应用退出时调用）。
    func stop() {
        resetLockCycle()
        // 退出前把亮度与外接屏都还回去，避免留下黑屏或熄灭的外接屏。
        restoreBeforeExit()
        clock?.invalidate()
        clock = nil
        signalSources.forEach { $0.cancel() }
        signalSources.removeAll()
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default.removeObserver(self)
    }

    /// 功能被关闭时也要把亮度/外接屏还回去。
    func applyEnabledState() {
        guard !store.value.dimOnLock else { return }
        resetLockCycle()
        restoreFailures = 0
        restoreIfNeeded()
        scheduleExternalRestore()
    }

    @objc private func handleLocked() {
        guard store.value.dimOnLock else { return }
        scheduleDim()
    }

    @objc private func handleUnlocked() {
        resetLockCycle()
        restoreFailures = 0
        restoreIfNeeded()
        // 解锁时内置屏已经由用户唤醒，稳定后再依次恢复外接屏
        scheduleExternalRestore()
    }

    /** 结束本轮锁屏处理，并取消尚未执行的延时任务。 */
    private func resetLockCycle() {
        pendingDim?.cancel()
        pendingDim = nil
        pendingDisconnect?.cancel()
        pendingDisconnect = nil
        displayChangeWork?.cancel()
        displayChangeWork = nil
        failedDisconnectIDs.removeAll()
        lockOffMode = .none
    }

    /** 熄屏之后有新的显示器接入/拔出：继续套用锁屏策略，避免外接一直亮着或在下次唤醒时抢跑。 */
    @objc private func handleDisplaysChanged() {
        if !Self.isLocked {
            // 解锁状态下换口/重插外接屏后，重置失败计数并重试恢复。
            guard ExternalDisplays.isAvailable, !ExternalDisplays.savedIDs().isEmpty else { return }
            restoreFailures = 0
            scheduleExternalRestore()
            return
        }
        guard store.value.dimOnLock, lockOffMode == .dimmedDisconnected,
              ExternalDisplays.isAvailable else { return }
        guard displayChangeWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.displayChangeWork = nil
            self.disconnectNewExternalsWhileLocked()
        }
        displayChangeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// 锁屏期间新接入/重新接入的外接屏同样软断开并记入待恢复列表。
    private func disconnectNewExternalsWhileLocked() {
        guard Self.isLocked, store.value.dimOnLock,
              lockOffMode == .dimmedDisconnected, ExternalDisplays.isAvailable else { return }
        let targets = ExternalDisplays.connectedExternals().filter { !failedDisconnectIDs.contains($0) }
        guard !targets.isEmpty else { return }
        let changed = ExternalDisplays.disconnectExternals(targets)
        failedDisconnectIDs.formUnion(targets.filter { !changed.contains($0) })
        guard !changed.isEmpty else { return }
        // 配置变更可能改变亮度，锁屏期间保持内置屏为 0 亮度
        if ExternalDisplays.builtinActive {
            BuiltinBrightness.write(0)
        }
    }

    /// 锁屏 10 秒后再熄屏；期间解锁则取消。
    private func scheduleDim() {
        guard pendingDim == nil, savedLevel == nil, !handledLock else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.store.value.dimOnLock, Self.isLocked else { return }
            self.pendingDim = nil
            self.performLockOff()
        }
        pendingDim = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /**
     锁屏到点后的逻辑：
     - 内置屏亮着：先把内置屏亮度压到 0；私有 API 可用时再安排锁屏满 5 分钟断开外接屏。
     - 合盖/无内置屏：不处理，避免把唯一显示源断掉。
     - 不调用 displaysleepnow，保持显示器逻辑点亮（配合 caffeinate -d）避免系统空闲休眠。
     */
    private func performLockOff() {
        failedDisconnectIDs.removeAll()
        lockOffMode = .none
        guard ExternalDisplays.builtinActive else { return }
        guard dimFallback() else { return }
        lockOffMode = .dimmed
        if ExternalDisplays.isAvailable {
            scheduleDisconnect()
        }
    }

    /** 内置屏熄灭后，等到锁屏满 externalDelay 再断开外接屏；期间解锁则取消。 */
    private func scheduleDisconnect() {
        pendingDisconnect?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingDisconnect = nil
            self.disconnectExternalsAfterDelay()
        }
        pendingDisconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, externalDelay - delay), execute: work)
    }

    /** 延时到点：内置屏仍亮着（未合盖）才断开外接屏，断开后补写内置屏 0 亮度。 */
    private func disconnectExternalsAfterDelay() {
        guard Self.isLocked, store.value.dimOnLock, lockOffMode == .dimmed,
              ExternalDisplays.isAvailable, ExternalDisplays.builtinActive else { return }
        let targets = ExternalDisplays.connectedExternals()
        let changed = ExternalDisplays.disconnectExternals(targets)
        guard targets.isEmpty || !changed.isEmpty else {
            // 私有接口在但外接屏全部断开失败：外接保持点亮
            NSLog("GoldFloat: external display disconnect failed, keeping external on")
            return
        }
        failedDisconnectIDs.formUnion(targets.filter { !changed.contains($0) })
        lockOffMode = .dimmedDisconnected
        // 拓扑变化可能改写亮度，锁屏期间保持内置屏为 0
        BuiltinBrightness.write(0)
    }

    /// 无私有 API / 断开失败时的旧逻辑：把内置屏亮度压到 0；读不到亮度返回 false 以便下轮重试。
    private func dimFallback() -> Bool {
        guard let current = BuiltinBrightness.read() else { return false }
        savedLevel = current
        UserDefaults.standard.set(Double(current), forKey: savedKey)
        guard BuiltinBrightness.write(0) else {
            // 写入失败不保留假快照，让 5 秒轮询继续重试
            savedLevel = nil
            UserDefaults.standard.removeObject(forKey: savedKey)
            return false
        }
        return true
    }

    /**
     等内置屏真正亮起并稳定后，再恢复外接屏。
     解锁瞬间两块屏状态可能还在切换，先确认内置屏 active，再延迟一小段启用外接。
     */
    private func scheduleExternalRestore() {
        guard restoreFailures < maxRestoreFailures, ExternalDisplays.isAvailable,
              !ExternalDisplays.savedIDs().isEmpty else { return }
        restoreDeadline = Date().addingTimeInterval(4)
        guard !restoreScheduled else { return }
        restoreScheduled = true
        waitForBuiltinThenRestore()
    }

    private func waitForBuiltinThenRestore() {
        guard !Self.isLocked else {
            restoreScheduled = false
            return
        }
        guard ExternalDisplays.builtinActive else {
            guard Date() < restoreDeadline else {
                // 超时（内置屏一直没亮）：保留持久化记录，下一次解锁再试
                restoreScheduled = false
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.waitForBuiltinThenRestore()
            }
            return
        }
        // 内置屏已经亮起，再等它稳定一下，然后恢复外接
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            guard !Self.isLocked else {
                self.restoreScheduled = false
                return
            }
            guard ExternalDisplays.builtinActive else {
                self.waitForBuiltinThenRestore()
                return
            }
            self.restoreScheduled = false
            if ExternalDisplays.restoreExternals() {
                self.restoreFailures = 0
            } else {
                self.restoreFailures += 1
            }
        }
    }

    /// 应用退出时同步恢复亮度和外接屏：先唤醒内置屏，确认 active 后再写回。
    private func restoreBeforeExit() {
        let brightnessPending = savedLevel != nil || UserDefaults.standard.object(forKey: savedKey) != nil
        let externalsPending = ExternalDisplays.isAvailable && !ExternalDisplays.savedIDs().isEmpty
        guard brightnessPending || externalsPending else { return }
        if !ExternalDisplays.builtinActive {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            task.arguments = ["-u", "-t", "1"]
            try? task.run()
        }
        let deadline = Date().addingTimeInterval(2.5)
        while !ExternalDisplays.builtinActive && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        restoreIfNeeded()
        if externalsPending, ExternalDisplays.builtinActive {
            _ = ExternalDisplays.restoreExternals()
        }
    }

    /// 把亮度还原到熄屏前的值（内存或上次遗留的持久化值）；写入成功才清记录，屏幕未亮时可重试。
    private func restoreIfNeeded() {
        let persisted = (UserDefaults.standard.object(forKey: savedKey) as? Double).map(Float.init)
        guard let level = savedLevel ?? persisted else { return }
        guard BuiltinBrightness.write(level) else { return }
        savedLevel = nil
        UserDefaults.standard.removeObject(forKey: savedKey)
    }

    /// 上次异常退出时亮度还压着，但当前并未锁屏，直接恢复。
    private func restoreIfLeftDimmed() {
        guard UserDefaults.standard.object(forKey: savedKey) != nil, !Self.isLocked else { return }
        restoreIfNeeded()
    }

    /// 轮询校正：锁屏却没安排熄屏、或已解锁却还压着亮度/外接屏。
    private func syncState() {
        guard store.value.dimOnLock else {
            // 功能关闭后如果还残留断开状态，也尝试恢复
            restoreIfNeeded()
            scheduleExternalRestore()
            return
        }
        if Self.isLocked {
            if savedLevel == nil && pendingDim == nil && !handledLock {
                if ExternalDisplays.builtinActive { scheduleDim() }
            } else if lockOffMode == .dimmedDisconnected,
                    ExternalDisplays.connectedExternals().contains(where: { !failedDisconnectIDs.contains($0) }) {
                handleDisplaysChanged()
            }
        } else {
            resetLockCycle()
            restoreIfNeeded()
            scheduleExternalRestore()
        }
    }

    /// 当前会话是否处于锁屏。
    static var isLocked: Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}
