import Foundation

public enum ConnectionHop: String, Codable, Sendable, Equatable {
    case device, localProxy, transport, tunnel, server

    public func label(hostName: String = "Mac", routeKind: ConnectionRouteKind) -> String {
        switch self {
        case .device: String(localized: "本机网络")
        case .localProxy: String(localized: "系统代理 / VPN")
        case .transport: routeKind.displayName
        case .tunnel: String(localized: "\(hostName) 远程入口")
        case .server: String(localized: "\(hostName) MoMo 服务")
        }
    }
}

public enum ConnectionHopResult: String, Codable, Sendable, Equatable { case ok, failed, unchecked }

public struct ConnectionDiagnosisHop: Codable, Sendable, Equatable, Identifiable {
    public var id: String { hop.rawValue }
    public let hop: ConnectionHop, label: String, result: ConnectionHopResult
    public init(hop: ConnectionHop, label: String, result: ConnectionHopResult) { self.hop = hop; self.label = label; self.result = result }
}

public struct HostEventLoopStall: Codable, Sendable, Equatable {
    public let durationMs: Int, loadAverage: Double?, cpuCount: Int?, recordedAt: Double?
    enum CodingKeys: String, CodingKey { case durationMs = "duration_ms", loadAverage = "load_average", cpuCount = "cpu_count", recordedAt = "recorded_at" }

    public init(durationMs: Int, loadAverage: Double? = nil, cpuCount: Int? = nil, recordedAt: Double? = nil) {
        self.durationMs = durationMs; self.loadAverage = loadAverage; self.cpuCount = cpuCount; self.recordedAt = recordedAt
    }

    public var noticeTitle: String {
        String(localized: "Mac 刚才卡顿了约 \(max(1, Int((Double(durationMs) / 1000.0).rounded()))) 秒")
    }

    public var noticeDetail: String {
        if let load = loadAverage, let cores = cpuCount, cores > 0, load > Double(cores) {
            return String(localized: "Mac CPU 过载（负载 \(String(format: "%.1f", load)) / \(cores) 核），响应一度变慢。")
        }
        return String(localized: "Mac 端 MoMo 服务刚才负载较高，现已恢复响应。")
    }
}

public struct ConnectionDiagnosis: Sendable, Equatable {
    public let headline: String, failedHop: ConnectionHop, hops: [ConnectionDiagnosisHop], steps: [String], facts: [(String, String)]

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.headline == rhs.headline && lhs.failedHop == rhs.failedHop && lhs.hops == rhs.hops
            && lhs.steps == rhs.steps && lhs.facts.count == rhs.facts.count
            && zip(lhs.facts, rhs.facts).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    public var plainTextReport: String {
        var lines = [String(localized: "MoMo 连接诊断：\(headline)"), ""]
            + hops.map { "[\($0.result == .ok ? "✓" : $0.result == .failed ? "✗" : "·")] \($0.label)" }
        if !steps.isEmpty { lines += ["", String(localized: "建议排查：")] + steps.enumerated().map { "\($0.offset + 1). \($0.element)" } }
        if !facts.isEmpty { lines += [""] + facts.map { "\($0.0): \($0.1)" } }
        return lines.joined(separator: "\n")
    }
}

public enum ConnectionDiagnosisEngine {
    public static func diagnose(isOffline: Bool, isAuthRequired: Bool, routeKind: ConnectionRouteKind, error: Error?,
                                attempts: Int, tailnetState: String? = nil, pacError: Bool = false,
                                controlPlaneWarning: String? = nil, hostName: String = "Mac") -> ConnectionDiagnosis? {
        guard isOffline || isAuthRequired || error != nil else { return nil }
        let hopOrder: [ConnectionHop] = (routeKind == .tailnet || routeKind == .relay)
            ? [.device, .localProxy, .transport, .tunnel, .server] : [.device, .transport, .server]
        let (failedHop, headline, steps, guessed) = classify(
            isOffline: isOffline, isAuthRequired: isAuthRequired, routeKind: routeKind, error: error,
            tailnetState: tailnetState, pacError: pacError, controlPlaneWarning: controlPlaneWarning, hostName: hostName)

        let failedIndex = hopOrder.firstIndex(of: failedHop) ?? (hopOrder.count - 1)
        let hops = hopOrder.enumerated().map { idx, hop in
            ConnectionDiagnosisHop(hop: hop, label: hop.label(hostName: hostName, routeKind: routeKind),
                                   result: idx == failedIndex ? .failed : (idx < failedIndex && !guessed ? .ok : .unchecked))
        }

        var facts: [(String, String)] = [(String(localized: "路由"), routeKind.displayName)]
        if attempts > 0 { facts.append((String(localized: "重试次数"), "\(attempts)")) }
        if let tailnetState, routeKind == .tailnet { facts.append((String(localized: "Tailscale 状态"), tailnetState)) }
        if routeKind == .tailnet, let w = controlPlaneWarning, !w.isEmpty { facts.append((String(localized: "控制面状态"), String(localized: "离线恢复中"))) }
        if let code = httpStatus(error) { facts.append((String(localized: "HTTP 状态"), "\(code)")) }
        else if let error { let ns = error as NSError; facts.append((String(localized: "错误码"), "\(ns.domain) (\(ns.code))")) }
        return ConnectionDiagnosis(headline: headline, failedHop: failedHop, hops: hops, steps: steps, facts: facts)
    }

    private static func classify(isOffline: Bool, isAuthRequired: Bool, routeKind: ConnectionRouteKind, error: Error?,
                                 tailnetState: String?, pacError: Bool, controlPlaneWarning: String?,
                                 hostName: String) -> (ConnectionHop, String, [String], Bool) {
        if isOffline { return (.device, String(localized: "手机当前无网络连接"), [String(localized: "检查 Wi-Fi 或蜂窝网络是否可用，恢复后将自动重连。")], false) }
        if isAuthRequired { return (.server, String(localized: "配对凭据已失效"), [String(localized: "在 Mac 端打开 MoMo Agent 配对二维码，重新扫码配对（聊天与录音记录会保留）。")], false) }
        if pacError {
            return (.localProxy, String(localized: "系统 PAC 代理阻碍了内置通道"),
                    [String(localized: "将系统代理切换为全局/规则/直连模式，或暂时关闭 PAC 代理。"),
                     String(localized: "若无法调整代理，可在连接设置切换为「加密中继」。")], false)
        }
        if let s = httpStatus(error) {
            switch s {
            case 401, 403: return (.server, String(localized: "Mac 拒绝了当前设备授权（HTTP \(s)）"), [String(localized: "请重新扫码配对或确认设备未被撤销。")], false)
            case 502, 503, 504: return (.server, String(localized: "通道已通，但 \(hostName) 服务暂未就绪（HTTP \(s)）"), [String(localized: "确认 \(hostName) 未休眠且 MoMo Agent 正在运行，系统会自动重试。")], false)
            case 429: return (.server, String(localized: "\(hostName) 正在限流（HTTP 429）"), [String(localized: "稍等几秒，客户端会按服务端 Retry-After 自动恢复。")], false)
            default: return (.server, String(localized: "\(hostName) 返回异常响应（HTTP \(s)）"), [String(localized: "点击重连重试；若持续出现请查看 Mac 端运行状态。")], false)
            }
        }
        if routeKind == .tailnet, let st = tailnetState, st != "Running" {
            return (.transport, st == "NeedsLogin" ? String(localized: "内置 Tailscale 需要重新登录") : String(localized: "Tailscale 专网尚未就绪（\(st)）"),
                    [st == "NeedsLogin" ? String(localized: "在连接设置中重新登录 Tailscale 账号。") : String(localized: "等待 Tailscale 节点连接完成，或检查当前网络/代理是否阻断了控制面。")], false)
        }
        if routeKind == .tailnet, let w = controlPlaneWarning, !w.isEmpty {
            return (.transport, w, [String(localized: "检查当前代理/VPN 是否阻断了 Tailscale 控制面或 DERP 节点，可在连接设置切换代理模式。"),
                                    String(localized: "系统正在自动恢复；若长时间无法连通，可切换或启用「加密中继」备用通道。")], false)
        }
        if let u = error as? URLError {
            let tunnelOrServer: ConnectionHop = (routeKind == .tailnet || routeKind == .relay) ? .tunnel : .server
            switch u.code {
            case .notConnectedToInternet: return (.device, String(localized: "设备似乎无法访问外部网络"), [String(localized: "检查 Wi-Fi/蜂窝连接，或关闭异常 VPN 开关后重试。")], false)
            case .dnsLookupFailed, .cannotFindHost: return (routeKind == .relay ? .localProxy : .transport, String(localized: "无法解析 \(routeKind.displayName) 地址"), [String(localized: "检查 DNS 或代理设置是否拦截了目标域名。")], false)
            case .timedOut: return (tunnelOrServer, String(localized: "连接 \(hostName) 超时（通道或 \(hostName) 无响应）"), [String(localized: "确认 \(hostName) 处于唤醒状态且 MoMo Agent 未退出。"), String(localized: "若处于跨网弱网环境，系统正在探测并自动切换更稳的链路。")], true)
            case .cannotConnectToHost, .networkConnectionLost: return (tunnelOrServer, String(localized: "与 \(hostName) 的连接被中断"), [String(localized: "可能是网络切换或 \(hostName) 休眠导致，系统正在自动恢复。")], true)
            case .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed, .serverCertificateUntrusted:
                return (.localProxy, String(localized: "安全传输校验失败"), [String(localized: "检查是否有代理/抓包工具劫持了连接，或重新配置连接入口。")], false)
            default: return (.transport, String(localized: "\(routeKind.displayName) 传输暂时不可用"), [String(localized: "点击重连或稍候等待自动恢复。")], true)
            }
        }
        if let r = error as? RelayError {
            switch r {
            case .authentication, .invalidConfiguration: return (.transport, r.localizedDescription, [String(localized: "请重新扫描 Mac 端加密中继配对码。")], false)
            case .protocolFailure, .unavailable: return (.tunnel, String(localized: "加密中继暂未连通 \(hostName)"), [String(localized: "确认 \(hostName) 在线且中继服务可访问，客户端会自动重连。")], false)
            case .requestTooLarge: return (.transport, r.localizedDescription, [String(localized: "切换至 Tailscale 或直连路由以传输大文件。")], false)
            }
        }
        return (.tunnel, error?.localizedDescription ?? String(localized: "暂时无法连接 \(hostName)"), [String(localized: "确认 \(hostName) 处于唤醒状态且 MoMo Agent 正常运行。")], true)
    }

    private static func httpStatus(_ error: Error?) -> Int? {
        guard let error, case AgentClientError.http(let status, _, _, _) = error else { return nil }
        return status
    }
}
