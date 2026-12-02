@preconcurrency import AVFoundation
import AppKit
import SwiftUI

/// The video picture: an `AVPlayerLayer` with no built-in controls, so keys reach the editor.
struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    var onClick: () -> Void = {}

    func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        view.onClick = onClick
        return view
    }

    func updateNSView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.onClick = onClick
    }
}

final class PlayerLayerView: NSView {
    var onClick: () -> Void = {}

    let playerLayer: AVPlayerLayer = {
        let layer = AVPlayerLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        return layer
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func makeBackingLayer() -> CALayer { playerLayer }

    override func mouseDown(with event: NSEvent) {
        onClick()
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityLabel() -> String? { "Video preview" }
}
