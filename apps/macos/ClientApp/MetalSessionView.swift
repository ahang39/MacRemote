import AppKit
import Metal
import MetalKit

private let metalQuadShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VertexOut mr_quad_vertex(uint vid [[vertex_id]],
                                constant float2 *scale [[buffer(0)]]) {
    constexpr float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    constexpr float2 texCoords[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };
    VertexOut out;
    out.position = float4(positions[vid] * (*scale), 0.0, 1.0);
    out.texCoord = texCoords[vid];
    return out;
}

fragment float4 mr_quad_fragment(VertexOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]],
                                 sampler samp [[sampler(0)]]) {
    float4 c = tex.sample(samp, in.texCoord);
    return float4(c.rgb, 1.0);
}
"""

final class MetalSessionView: MTKView, MTKViewDelegate {
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var samplerState: MTLSamplerState?
    private var remoteTexture: MTLTexture?
    private var renderedGeneration: UInt64 = 0
    private var trackingArea: NSTrackingArea?

    private var remoteWidth: Int = 0
    private var remoteHeight: Int = 0
    private var redrawPending: Bool = false
    private var needsSurfaceRedraw = true
    private var drawingRemoteUpdate = false
    private var gpuReadingTexture = false
    private(set) var presentationStats = FramePresentationStats()
    private var visibleSince: Double = 0
    private var latestCommitNs: UInt64 = 0
    private var pendingPresentation = false
    private var retry = PresentationRetry()
    private var shortcutMapper = MacToWindowsShortcutMapper()
    private var hoverMotion = PointerMotionFilter()
    private var verticalWheel = WheelAccumulator()
    private var horizontalWheel = WheelAccumulator()

    weak var sessionBridge: ClientSessionBridge?
    weak var gameInput: GameInputController?
    var onDesiredResize: ((UInt32, UInt32, UInt32) -> Void)?

    private var resizeDebounceWork: DispatchWorkItem?
    private var resizeDeferredWhileMiniaturized = false
    var useHiDPI: Bool = true {
        didSet {
            if oldValue != useHiDPI {
                scheduleResizeRequest(immediate: true)
            }
        }
    }

    init(frame: NSRect, sessionBridge: ClientSessionBridge) {
        self.sessionBridge = sessionBridge
        let mtlDevice = MTLCreateSystemDefaultDevice()
        super.init(frame: frame, device: mtlDevice)

        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1.0)
        isPaused = true
        enableSetNeedsDisplay = true
        framebufferOnly = true
        delegate = self

        setupMetal()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupMetal() {
        guard let device else { return }
        commandQueue = device.makeCommandQueue()
        do {
            let library = try device.makeLibrary(source: metalQuadShaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "mr_quad_vertex")
            desc.fragmentFunction = library.makeFunction(name: "mr_quad_fragment")
            desc.colorAttachments[0].pixelFormat = colorPixelFormat
            pipelineState = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("MacRemoteClient: Metal pipeline setup failed: %@", error.localizedDescription)
        }

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        samplerState = device.makeSamplerState(descriptor: sampDesc)
    }

    func resumePresentation() {
        visibleSince = CACurrentMediaTime()
        presentationStats = FramePresentationStats(visibleSince: visibleSince)
        retry.reset()
        if latestCommitNs != 0, sessionBridge?.hasCurrentFrame == false {
            pendingPresentation = true
        }
        needsSurfaceRedraw = true
    }

    func resetPresentation() {
        latestCommitNs = 0
        pendingPresentation = false
        retry.reset()
        redrawPending = false
        presentationStats = FramePresentationStats(visibleSince: visibleSince)
    }

    func requestRedraw() {
        guard window?.occlusionState.contains(.visible) == true else { return }
        guard !gpuReadingTexture else {
            redrawPending = true
            return
        }
        drawingRemoteUpdate = true
        defer { drawingRemoteUpdate = false }
        draw()
    }

    private func retryPresentation(attempt: UInt64, remoteUpdate: Bool) {
        guard let delay = retry.failed(attempt) else { return }
        if remoteUpdate { pendingPresentation = true }
        needsSurfaceRedraw = true
        let ticket = retry.ticket
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            guard let self, self.retry.ticket == ticket else { return }
            self.requestRedraw()
        }
    }

    func updateRemoteDimensions(width: UInt32, height: UInt32) {
        hoverMotion = PointerMotionFilter()
        remoteWidth = Int(width)
        remoteHeight = Int(height)
        gameInput?.updateRemoteDimensions(width: remoteWidth, height: remoteHeight)
        needsDisplay = true
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Full-screen animations may also deliver many intermediate sizes.
        // The window delegate flushes the final interactive size immediately.
        scheduleResizeRequest(immediate: false)
    }

    func flushDeferredResize() {
        if resizeDeferredWhileMiniaturized { scheduleResizeRequest(immediate: true) }
    }

    func scheduleResizeRequest(immediate: Bool) {
        resizeDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let window = self.window else { return }
            if window.isMiniaturized {
                // Read geometry and backing scale after restore, including
                // when a display was disconnected while the window was hidden.
                self.resizeDeferredWhileMiniaturized = true
                return
            }
            guard self.bounds.width > 0, self.bounds.height > 0 else { return }
            self.resizeDeferredWhileMiniaturized = false
            let scale = window.backingScaleFactor
            let effectiveScale: CGFloat = self.useHiDPI ? scale : 1.0
            let pxW = max(200, UInt32((self.bounds.width * effectiveScale).rounded()))
            let pxH = max(200, UInt32((self.bounds.height * effectiveScale).rounded()))
            let scalePct: UInt32 = self.useHiDPI ? UInt32((scale * 100.0).rounded()) : 100
            self.onDesiredResize?(pxW, pxH, scalePct)
        }
        resizeDebounceWork = work
        if immediate {
            DispatchQueue.main.async(execute: work)
        } else {
            let delay = window?.inLiveResize == true ? 0.28 : 0.10
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func draw(in view: MTKView) {
        guard window?.occlusionState.contains(.visible) == true else { return }
        guard let device, let commandQueue, let pipelineState, let samplerState else { return }
        if !drawingRemoteUpdate { needsSurfaceRedraw = true }

        // Never replace shared pixels while the GPU is sampling them. Leave
        // dirty regions in staging and draw the latest state on completion.
        guard !gpuReadingTexture else {
            redrawPending = true
            return
        }
        redrawPending = false
        let result = sessionBridge?.consumeFrame(lastRenderedGeneration: renderedGeneration) { [weak self]
            pixels, width, height, strideBytes, generation, commitNs, fullRedraw, rects, rectCount in
            guard let self else { return }
            let w = Int(width)
            let h = Int(height)
            guard w > 0, h > 0 else { return }
            if self.latestCommitNs != commitNs {
                self.latestCommitNs = commitNs
                self.retry.reset()
                self.pendingPresentation = true
            }

            if self.remoteTexture == nil ||
                self.remoteTexture?.width != w ||
                self.remoteTexture?.height != h {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: w,
                    height: h,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .shared
                guard let texture = device.makeTexture(descriptor: desc) else {
                    // Force a full staging read on retry, even after partial damage.
                    self.renderedGeneration = 0
                    self.remoteTexture = nil
                    return
                }
                self.remoteTexture = texture
            }
            // C forces a full upload for a new generation. Reuse a matching
            // texture after the prior GPU read has completed.
            if self.renderedGeneration != generation {
                self.presentationStats = FramePresentationStats(visibleSince: self.visibleSince)
                self.remoteWidth = w
                self.remoteHeight = h
                self.renderedGeneration = generation
            }

            guard let tex = self.remoteTexture else { return }
            let bytesPerRow = Int(strideBytes)
            if fullRedraw {
                let region = MTLRegionMake2D(0, 0, w, h)
                tex.replace(region: region, mipmapLevel: 0, withBytes: pixels, bytesPerRow: bytesPerRow)
            } else {
                for i in 0..<rectCount {
                    let r = rects[i]
                    guard r.width > 0, r.height > 0 else { continue }
                    let offset = Int(r.y) * bytesPerRow + Int(r.x) * 4
                    let region = MTLRegionMake2D(Int(r.x), Int(r.y), Int(r.width), Int(r.height))
                    tex.replace(
                        region: region,
                        mipmapLevel: 0,
                        withBytes: pixels.advanced(by: offset),
                        bytesPerRow: bytesPerRow
                    )
                }
            }
        }

        // The bridge schedules a retry. Keep any pending AppKit repaint for
        // that turn instead of submitting an old texture ahead of new pixels.
        guard result != MR_GFX_BUSY else { return }
        // An AppKit repaint can consume the same update before its queued
        // notification arrives. Do not acquire another drawable for it.
        guard pendingPresentation || needsSurfaceRedraw else { return }
        guard remoteTexture != nil || pendingPresentation else { return }
        let attempt = retry.begin()
        let remoteUpdate = pendingPresentation
        guard remoteTexture != nil, let drawable = currentDrawable,
              let passDesc = currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            retryPresentation(attempt: attempt, remoteUpdate: remoteUpdate)
            return
        }

        if let tex = remoteTexture {
            var scaleVec = aspectFitScale(
                textureWidth: CGFloat(tex.width),
                textureHeight: CGFloat(tex.height),
                viewWidth: drawableSize.width,
                viewHeight: drawableSize.height
            )
            encoder.setRenderPipelineState(pipelineState)
            encoder.setVertexBytes(&scaleVec, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
            encoder.setFragmentTexture(tex, index: 0)
            encoder.setFragmentSamplerState(samplerState, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        encoder.endEncoding()
        needsSurfaceRedraw = false
        // AppKit may repaint the same texture before the first submitted
        // drawable reaches the screen. Either display can establish readiness.
        let awaitingFirst = latestCommitNs != 0 && sessionBridge?.hasCurrentFrame == false
        if remoteUpdate || awaitingFirst {
            let commitNs = latestCommitNs
            let stats = presentationStats
            pendingPresentation = false
            drawable.addPresentedHandler { [weak self] shown in
                let timestamp = shown.presentedTime
                if timestamp == 0 {
                    DispatchQueue.main.async {
                        self?.retryPresentation(attempt: attempt, remoteUpdate: remoteUpdate)
                    }
                } else {
                    if remoteUpdate { stats.record(commitNs: commitNs, presented: timestamp) }
                    if awaitingFirst {
                        DispatchQueue.main.async {
                            guard let self, self.presentationStats === stats else { return }
                            self.sessionBridge?.didPresentFrame()
                        }
                    }
                }
            }
        }
        commandBuffer.present(drawable)
        gpuReadingTexture = true
        commandBuffer.addCompletedHandler { [weak self] buffer in
            let failed = buffer.status == .error
            DispatchQueue.main.async {
                guard let self else { return }
                self.gpuReadingTexture = false
                if failed {
                    self.retryPresentation(attempt: attempt, remoteUpdate: remoteUpdate)
                }
                if self.redrawPending { self.requestRedraw() }
            }
        }
        commandBuffer.commit()
    }

    private func aspectFitScale(
        textureWidth: CGFloat,
        textureHeight: CGFloat,
        viewWidth: CGFloat,
        viewHeight: CGFloat
    ) -> SIMD2<Float> {
        guard textureWidth > 0, textureHeight > 0, viewWidth > 0, viewHeight > 0 else {
            return SIMD2<Float>(1, 1)
        }
        let texAspect = textureWidth / textureHeight
        let viewAspect = viewWidth / viewHeight
        if texAspect > viewAspect {
            return SIMD2<Float>(1.0, Float(viewAspect / texAspect))
        } else {
            return SIMD2<Float>(Float(texAspect / viewAspect), 1.0)
        }
    }

    // MARK: - Coordinate Mapping & Tracking

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let options: NSTrackingArea.Options = [
            .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect
        ]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    private func remotePoint(from event: NSEvent) -> (UInt16, UInt16)? {
        guard remoteWidth > 0, remoteHeight > 0, bounds.width > 0, bounds.height > 0 else {
            return nil
        }
        let loc = convert(event.locationInWindow, from: nil)
        let texAspect = CGFloat(remoteWidth) / CGFloat(remoteHeight)
        let viewAspect = bounds.width / bounds.height

        let renderRect: NSRect
        if texAspect > viewAspect {
            let h = bounds.width / texAspect
            renderRect = NSRect(x: 0, y: (bounds.height - h) / 2.0, width: bounds.width, height: h)
        } else {
            let w = bounds.height * texAspect
            renderRect = NSRect(x: (bounds.width - w) / 2.0, y: 0, width: w, height: bounds.height)
        }

        let normX = min(max((loc.x - renderRect.minX) / renderRect.width, 0.0), 1.0)
        // AppKit origin is bottom-left; RDP origin is top-left.
        let normY = min(max(1.0 - (loc.y - renderRect.minY) / renderRect.height, 0.0), 1.0)

        let rx = UInt16(min(max(Int((normX * CGFloat(remoteWidth - 1)).rounded()), 0), remoteWidth - 1))
        let ry = UInt16(min(max(Int((normY * CGFloat(remoteHeight - 1)).rounded()), 0), remoteHeight - 1))
        return (rx, ry)
    }

    // MARK: - Mouse Input

    private func activePointerPoint(from event: NSEvent) -> (UInt16, UInt16)? {
        hoverMotion = PointerMotionFilter()
        if let gameInput, gameInput.isPointerLocked {
            return gameInput.lockedCursorPoint
        }
        return remotePoint(from: event)
    }

    private func handleLockedMotion(_ event: NSEvent) -> Bool {
        guard let gameInput, gameInput.isPointerLocked else { return false }
        if let bridge = sessionBridge {
            gameInput.forwardRelativeDelta(dx: Double(event.deltaX), dy: Double(event.deltaY)) {
                bridge.sendGameMotion($0)
            }
        }
        return true
    }

    override func mouseMoved(with event: NSEvent) {
        if handleLockedMotion(event) { return }
        if let bridge = sessionBridge, let (x, y) = remotePoint(from: event) {
            hoverMotion.forward(x: x, y: y, timestamp: event.timestamp) {
                bridge.sendMouseMove(x: x, y: y, hover: true)
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        hoverMotion = PointerMotionFilter()
        if handleLockedMotion(event) { return }
        if let (x, y) = remotePoint(from: event) {
            sessionBridge?.sendMouseMove(x: x, y: y)
        }
    }

    override func rightMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let (x, y) = activePointerPoint(from: event) {
            sessionBridge?.sendMouseButton(button: 0, isDown: true, x: x, y: y)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let (x, y) = activePointerPoint(from: event) {
            sessionBridge?.sendMouseButton(button: 0, isDown: false, x: x, y: y)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let (x, y) = activePointerPoint(from: event) {
            sessionBridge?.sendMouseButton(button: 1, isDown: true, x: x, y: y)
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        if let (x, y) = activePointerPoint(from: event) {
            sessionBridge?.sendMouseButton(button: 1, isDown: false, x: x, y: y)
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let btn = UInt8(min(max(event.buttonNumber, 2), 4))
        if let (x, y) = activePointerPoint(from: event) {
            sessionBridge?.sendMouseButton(button: btn, isDown: true, x: x, y: y)
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        let btn = UInt8(min(max(event.buttonNumber, 2), 4))
        if let (x, y) = activePointerPoint(from: event) {
            sessionBridge?.sendMouseButton(button: btn, isDown: false, x: x, y: y)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let (x, y) = activePointerPoint(from: event) else { return }
        if event.phase.contains(.began) {
            verticalWheel = WheelAccumulator()
            horizontalWheel = WheelAccumulator()
        }
        let precise = event.hasPreciseScrollingDeltas
        let dy = verticalWheel.consume(Double(event.scrollingDeltaY), precise: precise)
        let dx = horizontalWheel.consume(-Double(event.scrollingDeltaX), precise: precise)
        if dy != 0 || dx != 0 {
            sessionBridge?.sendWheel(deltaY: dy, deltaX: dx, x: x, y: y)
        }
    }

    // MARK: - Keyboard Input

    private var shouldRemapMacShortcuts: Bool {
        !(gameInput?.isPointerLocked ?? false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // Keep Cmd+Q for quitting MacRemote Client cleanly; let Ctrl+Opt shortcuts pass to HUD/Game monitor.
        if mods == [.command] && event.keyCode == 0x0C {
            return false
        }
        if mods == [.control, .option] && (event.keyCode == 0x05 || event.keyCode == 0x22 || event.keyCode == 0x04 || event.keyCode == 0x0D) {
            return false
        }
        if mods.contains(.command) {
            keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if GameShortcutPolicy.isPointerLockToggle(keyCode: event.keyCode, flags: event.modifierFlags) {
            gameInput?.toggleGameMode()
            return
        }
        let events = shortcutMapper.handleKeyDown(
            keyCode: event.keyCode,
            flags: event.modifierFlags,
            remapEnabled: shouldRemapMacShortcuts
        )
        for (code, down) in events {
            sessionBridge?.sendKey(macKeyCode: code, isDown: down)
        }
    }

    override func keyUp(with event: NSEvent) {
        if GameShortcutPolicy.isPointerLockToggle(keyCode: event.keyCode, flags: event.modifierFlags) {
            return
        }
        let events = shortcutMapper.handleKeyUp(
            keyCode: event.keyCode,
            remapEnabled: shouldRemapMacShortcuts
        )
        for (code, down) in events {
            sessionBridge?.sendKey(macKeyCode: code, isDown: down)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        let events = shortcutMapper.handleFlagsChanged(
            keyCode: event.keyCode,
            flags: event.modifierFlags,
            remapEnabled: shouldRemapMacShortcuts
        )
        for (code, down) in events {
            sessionBridge?.sendKey(macKeyCode: code, isDown: down)
        }
    }

    func resetInputState() {
        hoverMotion = PointerMotionFilter()
        shortcutMapper.reset()
        verticalWheel = WheelAccumulator()
        horizontalWheel = WheelAccumulator()
    }

    override func resignFirstResponder() -> Bool {
        gameInput?.deactivate()
        sessionBridge?.releaseInput()
        return super.resignFirstResponder()
    }
}
