import Foundation

/// Hop-by-hop connection diagnosis inspired by T3 Code's `diagnosis.ts` and `hostFreeze.ts`.
public enum ConnectionHop: String, Codable, Sendable, Equatable {
    case device
    case localProxy
    case transport
    case tunnel
    case server

    public func label(hostName: String = "Mac", routeKind: ConnectionRouteKind) -> String {
        switch self {
        case .device: return String(localized: "本机网络")
        case .localProxy: return String(localized: "系统代理 / VPN")
        case .transport: return routeKind.displayName
        case .tunnel: return String(localized: "\(hostName) 远程入口")
        case .server: return String(localized: "\(hostName) MoMo 服务")
        }
    }
}

public enum ConnectionHopResult: String, Codable, Sendable, Equatable {
    case ok
    case failed
    case unchecked
}

public struct ConnectionDiagnosisHop: Codable, Sendable, Equatable, Identifiable {
    public var id: String { hop.rawValue }
    public let hop: ConnectionHop
    public let label: String
    public let result: ConnectionHopResult

    public init(hop: ConnectionHop, label: String, result: ConnectionHopResult) {
        self.hop = hop
        self.label = label
        self.result = result
    }
}

/// Recent Mac event-loop stall reported over `/v1/capabilities` so the phone can distinguish
/// a frozen/overloaded Mac from a dead mobile network.
public struct HostEventLoopStall: Codable, Sendable, Equatable {
    public let durationMs: Int
    public let loadAverage: Double?
    public let cpuCount: Int?
    public let recordedAt: Double?

    enum CodingKeys: String, CodingKey {
        case durationMs = "duration_ms"
        case loadAverage = "load_average"
        case cpuCount = "cpu_count"
        case recordedAt = "recorded_at"
    }

    public init(durationMs: Int, loadAverage: Double? = nil, cpuCount: Int? = nil, recordedAt: Double? = nil) {
        self.durationMs = durationMs
        self.loadAverage = loadAverage
        self.cpuCount = cpuCount
        self.recordedAt = recordedAt
    }

    public var noticeTitle: String {
        let sec = max(1, Int((Double(durationMs) / 1000.0).rounded()))
        return String(localized: "Mac 刚才卡顿了约 \(sec) 秒")
    }

    public var noticeDetail: String {
        if let load = loadAverage, let cores = cpuCount, cores > 0, load > Double(cores) {
            let loadText = String(format: "%.1f", load)
            return String(localized: "Mac CPU 过载（负载 \(loadText) / \(cores) 核），响应一度变慢。")
        }
        return String(localized: "Mac 端 MoMo 服务刚才负载较高，现已恢复响应。")
    }
}

public struct ConnectionDiagnosis: Sendable, Equatable {
    public let headline: String
    public let failedHop: ConnectionHop
    public let hops: [ConnectionDiagnosisHop]
    public let steps: [String]
    public let facts: [(String, String)]

    public static func == (lhs: ConnectionDiagnosis, rhs: ConnectionDiagnosis) -> Bool {
        lhs.headline == rhs.headline
            && lhs.failedHop == rhs.failedHop
            && lhs.hops == rhs.hops
            && lhs.steps == rhs.steps
            && lhs.facts.count == rhs.facts.count
            && zip(lhs.facts, rhs.facts).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    public var plainTextReport: String {
        var lines: [String] = [String(localized: "MoMo 连接诊断：\(headline)"), ""]
        for item in hops {
            let mark: String = switch item.result {
            case .ok: "✓"
            case .failed: "✗"
            case .unchecked: "·"
            }
            lines.append("[\(mark)] \(item.label)")
        }
        if !steps.isEmpty {
            lines.append("")
            lines.append(String(localized: "建议排查："))
            for (idx, step) in steps.enumerated() {
                lines.append("\(idx + 1). \(step)")
            }
        }
        if !facts.isEmpty {
            lines.append("")
            for (k, v) in facts {
                lines.append("\(k): \(v)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

public enum ConnectionDiagnosisEngine {
    public static func diagnose(
        isOffline: Bool,
        isAuthRequired: Bool,
        routeKind: ConnectionRouteKind,
        error: Error?,
        attempts: Int,
        tailnetState: String? = nil,
        pacError: Bool = false,
        controlPlaneWarning: String? = nil,
        hostName: String = "Mac"
    ) -> ConnectionDiagnosis? {
        guard isOffline || isAuthRequired || error != nil else { return nil }

        let hopOrder: [ConnectionHop] = switch routeKind {
        case .tailnet, .relay: [.device, .localProxy, .transport, .tunnel, .server]
        case .loopback, .lan, .directHTTPS: [.device, .transport, .server]
        }

        let failedHop: ConnectionHop
        let headline: String
        let steps: [String]
        let guessed: Bool

        if isOffline {
            failedHop = .device
            headline = String(localized: "手机当前无网络连接")
            steps = [String(localized: "检查 Wi-Fi 或蜂窝网络是否可用，恢复后将自动重连。")]
            guessed = false
        } else if isAuthRequired {
            failedHop = .server
            headline = String(localized: "配对凭据已失效")
            steps = [String(localized: "在 Mac 端打开 MoMo Agent 配对二维码，重新扫码配对（聊天与录音记录会保留）。")]
            guessed = false
        } else if pacError {
            failedHop = .localProxy
            headline = String(localized: "系统 PAC 代理阻碍了内置通道")
            steps = [
                String(localized: "将系统代理切换为全局/规则/直连模式，或暂时关闭 PAC 代理。"),
                String(localized: "若无法调整代理，可在连接设置切换为「加密中继」。")
            ]
            guessed = false
        } else if let httpStatus = httpStatusCode(from: error) {
            if httpStatus == 401 || httpStatus == 403 {
                failedHop = .server
                headline = String(localized: "Mac 拒绝了当前设备授权（HTTP \(httpStatus)）")
                steps = [String(localized: "请重新扫码配对或确认设备未被撤销。")]
            } else if httpStatus == 502 || httpStatus == 503 || httpStatus == 504 {
                failedHop = .server
                headline = String(localized: "通道已通，但 \(hostName) 服务暂未就绪（HTTP \(httpStatus)）")
                steps = [String(localized: "确认 \(hostName) 未休眠且 MoMo Agent 正在运行，系统会自动重试。")]
            } else if httpStatus == 429 {
                failedHop = .server
                headline = String(localized: "\(hostName) 正在限流（HTTP 429）")
                steps = [String(localized: "稍等几秒，客户端会按服务端 Retry-After 自动恢复。")]
            } else {
                failedHop = .server
                headline = String(localized: "\(hostName) 返回异常响应（HTTP \(httpStatus)）")
                steps = [String(localized: "点击重连重试；若持续出现请查看 Mac 端运行状态。")]
            }
            guessed = false
        } else if routeKind == .tailnet, let state = tailnetState, state != "Running" {
            failedHop = .transport
            headline = state == "NeedsLogin"
                ? String(localized: "内置 Tailscale 需要重新登录")
                : String(localized: "Tailscale 专网尚未就绪（\(state)）")
            steps = state == "NeedsLogin"
                ? [String(localized: "在连接设置中重新登录 Tailscale 账号。")]
                : [String(localized: "等待 Tailscale 节点连接完成，或检查当前网络/代理是否阻断了控制面。")]
            guessed = false
        } else if routeKind == .tailnet, let warning = controlPlaneWarning, !warning.isEmpty {
            failedHop = .transport
            headline = warning
            steps = [
                String(localized: "检查当前代理/VPN 是否阻断了 Tailscale 控制面或 DERP 节点，可在连接设置切换代理模式。"),
                String(localized: "系统正在自动恢复；若长时间无法连通，可切换或启用「加密中继」备用通道。")
            ]
            guessed = false
        } else if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                failedHop = .device
                headline = String(localized: "设备似乎无法访问外部网络")
                steps = [String(localized: "检查 Wi-Fi/蜂窝连接，或关闭异常 VPN 开关后重试。")]
                guessed = false
            case .dnsLookupFailed, .cannotFindHost:
                failedHop = routeKind == .relay ? .localProxy : .transport
                headline = String(localized: "无法解析 \(routeKind.displayName) 地址")
                steps = [String(localized: "检查 DNS 或代理设置是否拦截了目标域名。")]
                guessed = false
            case .timedOut:
                failedHop = routeKind == .tailnet || routeKind == .relay ? .tunnel : .server
                headline = String(localized: "连接 \(hostName) 超时（通道或 \(hostName) 无响应）")
                steps = [
                    String(localized: "确认 \(hostName) 处于唤醒状态且 MoMo Agent 未退出。"),
                    String(localized: "若处于跨网弱网环境，系统正在探测并自动切换更稳的链路。")
                ]
                guessed = true
            case .cannotConnectToHost, .networkConnectionLost:
                failedHop = routeKind == .tailnet || routeKind == .relay ? .tunnel : .server
                headline = String(localized: "与 \(hostName) 的连接被中断")
                steps = [String(localized: "可能是网络切换或 \(hostName) 休眠导致，系统正在自动恢复。")]
                guessed = true
            case .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed, .serverCertificateUntrusted:
                failedHop = .localProxy
                headline = String(localized: "安全传输校验失败")
                steps = [String(localized: "检查是否有代理/抓包工具劫持了连接，或重新配置连接入口。")]
                guessed = false
            default:
                failedHop = .transport
                headline = String(localized: "\(routeKind.displayName) 传输暂时不可用")
                steps = [String(localized: "点击重连或稍候等待自动恢复。")]
                guessed = true
            }
        } else if let relayError = error as? RelayError {
            switch relayError {
            case .authentication, .invalidConfiguration:
                failedHop = .transport
                headline = relayError.localizedDescription
                steps = [String(localized: "请重新扫描 Mac 端加密中继配对码。")]
            case .protocolFailure, .unavailable:
                failedHop = .tunnel
                headline = String(localized: "加密中继暂未连通 \(hostName)")
                steps = [String(localized: "确认 \(hostName) 在线且中继服务可访问，客户端会自动重连。")]
            case .requestTooLarge:
                failedHop = .transport
                headline = relayError.localizedDescription
                steps = [String(localized: "切换至 Tailscale 或直连路由以传输大文件。")]
            }
            guessed = false
        } else {
            failedHop = .tunnel
            headline = error?.localizedDescription ?? String(localized: "暂时无法连接 \(hostName)")
            steps = [String(localized: "确认 \(hostName) 处于唤醒状态且 MoMo Agent 正常运行。")]
            guessed = true
        }

        let failedIndex = hopOrder.firstIndex(of: failedHop) ?? (hopOrder.count - 1)
        let hops = hopOrder.enumerated().map { idx, hop -> ConnectionDiagnosisHop in
            let result: ConnectionHopResult
            if idx == failedIndex {
                result = .failed
            } else if idx < failedIndex && !guessed {
                result = .ok
            } else {
                result = .unchecked
            }
            return ConnectionDiagnosisHop(
                hop: hop,
                label: hop.label(hostName: hostName, routeKind: routeKind),
                result: result
            )
        }

        var facts: [(String, String)] = [(String(localized: "路由"), routeKind.displayName)]
        if attempts > 0 { facts.append((String(localized: "重试次数"), "\(attempts)")) }
        if let tailnetState, routeKind == .tailnet { facts.append((String(localized: "Tailscale 状态"), tailnetState)) }
        if routeKind == .tailnet, let warning = controlPlaneWarning, !warning.isEmpty {
            facts.append((String(localized: "控制面状态"), String(localized: "离线恢复中")))
        }
        if let code = httpStatusCode(from: error) { facts.append((String(localized: "HTTP 状态"), "\(code)")) }
        else if let error {
            let ns = error as NSError
            facts.append((String(localized: "错误码"), "\(ns.domain) (\(ns.code))"))
        }

        return ConnectionDiagnosis(
            headline: headline,
            failedHop: failedHop,
            hops: hops,
            steps: steps,
            facts: facts
        )
    }

    private static func httpStatusCode(from error: Error?) -> Int? {
        guard let error else { return nil }
        if case AgentClientError.http(let status, _, _, _) = error {
            return status
        }
        return nil
    }
}
