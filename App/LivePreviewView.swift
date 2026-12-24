import CoreVideo
import SwiftUI
import UIKit

/// 画面承载层。
///
/// 解码在 `LiveMonitor` 里用 `VTDecompressionSession` 做完，这里只负责把 `CVPixelBuffer`
/// 挂到 `CALayer.contents`（Core Animation 原生支持 IOSurface 背衬的像素缓冲，零拷贝）。
/// 比 `AVSampleBufferDisplayLayer` 少一层"图层自己再解一次"的环节，出问题也能立刻看出来。
final class PreviewSurface: ObservableObject {
    let view = PreviewUIView()

    func display(_ pixelBuffer: CVPixelBuffer) {
        view.show(pixelBuffer)
    }

    func flush() {
        view.show(nil)
    }

    /// 有画面时给界面显示尺寸，没有就 nil。
    var currentSize: CGSize? {
        guard let buffer = view.currentBuffer else { return nil }
        return CGSize(
            width: CVPixelBufferGetWidth(buffer),
            height: CVPixelBufferGetHeight(buffer)
        )
    }
}

struct LivePreviewView: UIViewRepresentable {
    let surface: PreviewSurface

    func makeUIView(context: Context) -> PreviewUIView {
        surface.view
    }

    func updateUIView(_ view: PreviewUIView, context: Context) {}
}

final class PreviewUIView: UIView {
    private let videoLayer = CALayer()
    private let placeholder = UILabel()
    private(set) var currentBuffer: CVPixelBuffer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true

        videoLayer.contentsGravity = .resizeAspect
        videoLayer.backgroundColor = UIColor.black.cgColor
        videoLayer.masksToBounds = true
        layer.addSublayer(videoLayer)

        placeholder.text = "无画面"
        placeholder.textColor = .white.withAlphaComponent(0.5)
        placeholder.font = .systemFont(ofSize: 13)
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("从 xib 里加载这个视图没有意义")
    }

    func show(_ pixelBuffer: CVPixelBuffer?) {
        currentBuffer = pixelBuffer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = pixelBuffer
        CATransaction.commit()
        placeholder.isHidden = pixelBuffer != nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
    }
}
