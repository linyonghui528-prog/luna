import SwiftUI
import UIKit

/// 系统分享面板。
///
/// 不用 `ShareLink`：它在 `Form` 里对不同 iOS 版本的渲染不一致，点下去没反应的情况也遇到过。
/// 直接弹 `UIActivityViewController` 最稳，能把日志文件发到微信、邮件、AirDrop、文件。
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
