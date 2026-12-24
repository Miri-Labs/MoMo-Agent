import SwiftUI
import MoMoAgentClient
import MoMoContracts

struct ContentReportTarget: Identifiable, Equatable {
    let id: String
    let kind: ContentSafetyReport.TargetKind
}

/// Native in-app sheet for flagging objectionable AI output, hiding it immediately,
/// and displaying an unmistakable confirmation with optional support email handoff.
struct ContentReportSheet: View {
    let target: ContentReportTarget

    @Environment(\.dismiss) private var dismiss
    @State private var selectedReason: ContentSafetyReport.ReportReason = .sexuallyExplicit
    @State private var details: String = ""
    @State private var submittedReport: ContentSafetyReport?

    var body: some View {
        NavigationStack {
            Group {
                if let report = submittedReport {
                    confirmationView(report)
                } else {
                    formView
                }
            }
            .navigationTitle("报告不当内容")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(submittedReport == nil ? "取消" : "完成") {
                        dismiss()
                    }
                    .accessibilityIdentifier(submittedReport == nil ? "safety.report.cancel" : "safety.report.done")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 380)
        #endif
    }

    private var formView: some View {
        Form {
            Section("选择原因") {
                ForEach(ContentSafetyReport.ReportReason.allCases) { reason in
                    Button {
                        selectedReason = reason
                    } label: {
                        HStack {
                            Text(reason.title)
                                .foregroundStyle(MoMoPalette.ink)
                            Spacer()
                            if selectedReason == reason {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("safety.report.reason.\(reason.rawValue)")
                }
            }

            Section {
                TextField("补充说明（可选）", text: $details, axis: .vertical)
                    .lineLimit(3...6)
                    .accessibilityIdentifier("safety.report.details")
            } header: {
                Text("补充说明")
            } footer: {
                Text("提交后将立即在本设备隐藏该内容并记录本次安全报告，不会上传你的私有聊天记录或个人记忆。")
            }

            Section {
                Button(role: .destructive) {
                    let report = ContentSafetyReportStore.shared.submitReport(
                        targetKind: target.kind,
                        targetID: target.id,
                        reason: selectedReason,
                        details: details
                    )
                    submittedReport = report
                } label: {
                    Text("提交报告")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .accessibilityIdentifier("safety.report.submit")
            }
        }
    }

    private func confirmationView(_ report: ContentSafetyReport) -> some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 46))
                .foregroundStyle(.green)
                .padding(.top, 12)

            Text("已提交安全报告")
                .font(.title3.weight(.semibold))
                .accessibilityIdentifier("safety.report.confirmed")

            Text(
                target.kind == .general
                    ? "感谢反馈，我们已记录你的安全报告。你也可以通过下方邮箱直接联系开发者。"
                    : "该内容已从当前视图中立即隐藏，安全报告已记录。你也可以通过下方邮箱将报告编号发送给开发者。"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)

            Text("报告编号：\(report.id)")
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.6), in: Capsule())

            if let mailURL = ContentSafetyReportStore.shared.mailtoURL(for: report) {
                Link(destination: mailURL) {
                    Label("通过邮件发送给开发者", systemImage: "envelope")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .padding(.top, 4)
            }

            Button("完成") { dismiss() }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("safety.report.confirmDone")

            Spacer(minLength: 0)
        }
        .padding(24)
    }
}

/// Terms of Use, zero-tolerance content policy, single-user private architecture summary,
/// and direct safety reporting entry (Guideline 1.2).
struct ContentSafetyPolicyView: View {
    var dismissButtonTitle: LocalizedStringKey? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var showingGeneralReport = false

    private var privacyURL: URL {
        URL(string: AppLanguage.current == .chinese ? "https://momoagent.im/privacy/" : "https://momoagent.im/en/privacy/")!
    }

    private var supportEmailURL: URL {
        URL(string: "mailto:\(ContentSafetyReportStore.supportEmail)")!
    }

    var body: some View {
        Form {
            Section("使用条款与内容安全") {
                policyRow(
                    symbol: "hand.raised.fill",
                    title: "零容忍不当内容",
                    detail: "严禁使用 MoMo Agent 生成、上传或处理色情露骨内容、对真人照片的裸露或亲密编辑、涉及未成年人侵害、暴力自伤或侵权骚扰内容。"
                )
                policyRow(
                    symbol: "lock.shield.fill",
                    title: "单人私密，无用户间共享",
                    detail: "MoMo Agent 是纯单人自托管的个人智能体，不包含社区、信息流或任何用户间互动；所有对话、录音、手账插画与记忆均仅留在你自己的设备中，其他用户无法查看或发现。"
                )
                policyRow(
                    symbol: "checkmark.shield.fill",
                    title: "前置安全过滤",
                    detail: "发送文本提示或附带图片前，本机与 Mac 后端均会执行前置内容安全检测；生活手账插画仅基于文字场景摘要绘制，绝不接收或编辑用户照片与人脸。"
                )
            }

            Section("举报与联系开发者") {
                Button {
                    showingGeneralReport = true
                } label: {
                    Label("报告内容安全问题", systemImage: "flag")
                }
                .accessibilityIdentifier("safety.policy.report")

                Link(destination: supportEmailURL) {
                    LabeledContent {
                        Text(ContentSafetyReportStore.supportEmail)
                            .foregroundStyle(.secondary)
                    } label: {
                        Label("安全联系邮箱", systemImage: "envelope")
                    }
                }

                Link(destination: privacyURL) {
                    Label("查看隐私政策", systemImage: "doc.text")
                }
            }
        }
        .navigationTitle("使用条款与内容安全")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let dismissButtonTitle {
                ToolbarItem(placement: .confirmationAction) {
                    Button(dismissButtonTitle) { dismiss() }
                }
            }
        }
        .sheet(isPresented: $showingGeneralReport) {
            ContentReportSheet(target: .init(id: "app:safety", kind: .general))
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 420)
        #endif
    }

    private func policyRow(symbol: String, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.body)
                .foregroundStyle(MoMoPalette.ink.opacity(0.75))
                .frame(width: 24)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
