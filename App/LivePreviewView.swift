import AVFoundation
import Combine
import SwiftUI
import UIKit

/// 承载 `AVSampleBufferDisplayLayer` 的视图。
///
/// 用 display layer 而不是 Metal：系统自己解 H.264/H.265、自己按 `videoGravity` 缩放，
/// 监视器要的就是"低延迟、别黑屏"，不需要调色管线介入。
final class PreviewSurface: ObservableObject {
    let layer = AVSampleBufferDisplayLayer()
    @Published private(set) var failureText: String?

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    func enqueue(_ sample: CMSampleBuffer) {
        if layer.status == .failed {
            failureText = layer.error?.localizedDescription ?? "解码器异常"
            layer.flush()
        }
        // 后台回来时解码器需要一次 flush 才能继续
        if layer.requiresFlushToResumeDecoding {
            layer.flush()
        }
        guard layer.isReadyForMoreMediaData else { return }  // 直播丢帧比排队好
        layer.enqueue(sample)
        if failureText != nil { failureText = nil }
    }

    func flush() {
        layer.flush()
    }
}

struct LivePreviewView: UIViewRepresentable {
    let surface: PreviewSurface

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.attach(surface.layer)
        return view
    }

    func updateUIView(_ view: PreviewUIView, context: Context) {
        view.attach(surface.layer)
    }
}

final class PreviewUIView: UIView {
    private weak var attached: CALayer?

    func attach(_ layer: CALayer) {
        guard attached !== layer else { return }
        attached?.removeFromSuperlayer()
        layer.frame = bounds
        self.layer.addSublayer(layer)
        attached = layer
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        attached?.frame = bounds
        CATransaction.commit()
    }
}
