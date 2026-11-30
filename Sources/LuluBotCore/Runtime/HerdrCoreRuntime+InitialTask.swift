import Foundation

extension HerdrCoreRuntime {
    /// 首次投递加上最多两次补发，避免启动异常时持续重复输入。
    private static let initialDeliveryAttempts = 3
    /// 屏幕连续十次采样相同后才补发，给终端重绘和状态上报留出时间。
    private static let stableSamplesRequired = 10
    /// 启动画面持续变化时，每轮最多观察约十秒。
    private static let deliverySamples = 34
    /// 两次接收证据采样之间的间隔。
    private static let deliverySampleInterval = Duration.milliseconds(300)

    func dispatchInitialTask(name: String, message: String, cwd: String) async throws {
        let initialStatus = await queryTerminalStatus(name: name)
        let initialScreen = await readTerminalOutput(name: name, lines: 0)
        let needle = message.filter { !$0.isWhitespace }
        let canMatchEcho = !needle.isEmpty && initialScreen.map {
            !$0.filter { !$0.isWhitespace }.contains(needle)
        } == true

        for _ in 0..<Self.initialDeliveryAttempts {
            try Task.checkCancellation()
            let receipt = try await runHCWhenSettled(["send", name, message], cwd: cwd)
            let fields = try? JSONSerialization.jsonObject(with: Data(receipt.utf8)) as? [String: Any]
            let baseline = fields?["turn"] as? Int ?? initialStatus.turn
            var previousScreen: String?
            var stableSamples = 0
            for _ in 0..<Self.deliverySamples {
                try await Task.sleep(for: Self.deliverySampleInterval)
                let status = await queryTerminalStatus(name: name)
                // 进入工作或等待确认（如工具授权）都说明任务已被接收
                if (status.state == .working || status.state == .blocked) && status.state != initialStatus.state { return }
                if let baseline, let turn = status.turn, turn > baseline { return }
                guard status.state == .idle || status.state == .running, status.errorMessage == nil else {
                    throw RuntimeExecutionError.initialDeliveryUnconfirmed(name)
                }
                let screen = await readTerminalOutput(name: name, lines: 0)
                if canMatchEcho, let screen, screen.filter({ !$0.isWhitespace }).contains(needle) { return }
                stableSamples = screen?.isEmpty == false && screen == previousScreen ? stableSamples + 1 : 0
                previousScreen = screen
                if stableSamples >= Self.stableSamplesRequired { break }
            }
            guard stableSamples >= Self.stableSamplesRequired else { break }
        }
        throw RuntimeExecutionError.initialDeliveryUnconfirmed(name)
    }
}
