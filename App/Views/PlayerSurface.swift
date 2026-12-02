@preconcurrency import AVFoundation
import AppKit
import SwiftUI

/// The video picture: an `AVPlayerLayer` with no built-in controls. Clicking it gives the
/// editor keyboard focus, and editor keys pressed while it has focus run transport commands.
struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    let onCommand: (TransportCommand) -> Bool

    func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        view.onCommand = onCommand
        return view
    }

    func updateNSView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        view.onCommand = onCommand
    }
}

final class PlayerLayerView: NSView {
    var onCommand: (TransportCommand) -> Bool = { _ in false }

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

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        guard let command = TransportCommand.command(for: event), onCommand(command) else {
            super.keyDown(with: event)
            return
        }
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityLabel() -> String? { "Video preview" }
}
