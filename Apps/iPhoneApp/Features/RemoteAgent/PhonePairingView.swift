import SwiftUI
import UIKit
import VisionKit

/// Reusable QR pairing scanner sheet backed by VisionKit's `DataScannerViewController`.
/// Provides a clean camera-permission recovery path when camera access is unavailable or denied.
struct PairingScannerSheet: View {
    let onScanned: (String) -> Void
    let onCancel: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            Group {
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    ZStack(alignment: .bottom) {
                        PairingCamera(scanned: onScanned)
                            .ignoresSafeArea(edges: .bottom)
                        Text("在 Mac 打开 MoMo Agent › 设置 › 手机，对准二维码")
                            .font(.system(size: 13))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.black.opacity(0.56), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .padding(.horizontal, 20)
                            .padding(.bottom, 28)
                            .allowsHitTesting(false)
                    }
                } else {
                    ContentUnavailableView {
                        Label("相机暂时不可用", systemImage: "camera")
                    } description: {
                        Text("请在系统设置中允许 MoMo Agent 访问相机，再扫描 Mac 上的配对二维码。")
                    } actions: {
                        Button("前往系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            }
                        }
                        .buttonStyle(ClientPrimaryButton(fillsWidth: false))
                    }
                    .phonePageSurface()
                }
            }
            .navigationTitle("扫描配对码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
            }
        }
    }
}

private struct PairingCamera: UIViewControllerRepresentable {
    let scanned: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(scanned: scanned) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        controller.delegate = context.coordinator
        do { try controller.startScanning() } catch { context.coordinator.report(error, in: controller) }
        return controller
    }
    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let scanned: (String) -> Void
        private var finished = false
        init(scanned: @escaping (String) -> Void) { self.scanned = scanned }
        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !finished, let item = addedItems.first, case .barcode(let barcode) = item,
                  let text = barcode.payloadStringValue else { return }
            finished = true
            dataScanner.stopScanning()
            scanned(text)
        }
        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            report(error, in: dataScanner)
        }
        func report(_ error: Error, in controller: UIViewController) {
            let alert = UIAlertController(
                title: String(localized: "无法使用相机"),
                message: String(localized: "请在系统设置允许相机访问。"),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: String(localized: "知道了"), style: .default))
            controller.present(alert, animated: true)
        }
    }
}
