import AppKit
import Foundation
import Observation
import os
import SwiftUI
import Testing
import JuancodeCore
@testable import JuancodeApp

@MainActor @Suite(.serialized) struct DesignFrameImageCacheTests {
    private let base = URL(string: "http://127.0.0.1:4281")!

    private func makePngData(width: Int, height: Int, color: NSColor = .systemBlue) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    private func makeImage(width: Int, height: Int, color: NSColor = .systemBlue) throws -> NSImage {
        try #require(NSImage(data: try makePngData(width: width, height: height, color: color)))
    }

    @Test func cacheHitsMissesAndSeparatesVersionsAndScales() throws {
        let cache = DesignFrameImageCache(totalCostLimit: 4 * 1024 * 1024)
        let v1Scale1 = DesignRoutes.png(base, path: "/tmp/app.fig", frame: "1:1", scale: 1, version: 100)
        let v2Scale1 = DesignRoutes.png(base, path: "/tmp/app.fig", frame: "1:1", scale: 1, version: 101)
        let v1Scale2 = DesignRoutes.png(base, path: "/tmp/app.fig", frame: "1:1", scale: 2, version: 100)

        #expect(cache.image(for: v1Scale1) == nil)

        let imgV1S1 = try makeImage(width: 40, height: 30, color: .systemRed)
        let imgV1S2 = try makeImage(width: 80, height: 60, color: .systemGreen)
        let imgV2S1 = try makeImage(width: 40, height: 30, color: .systemBlue)

        cache.store(imgV1S1, for: v1Scale1)
        #expect(cache.image(for: v1Scale1) === imgV1S1)
        #expect(cache.image(for: v2Scale1) == nil)
        #expect(cache.image(for: v1Scale2) == nil)

        cache.store(imgV1S2, for: v1Scale2)
        #expect(cache.image(for: v1Scale1) === imgV1S1)
        #expect(cache.image(for: v1Scale2) === imgV1S2)

        cache.store(imgV2S1, for: v2Scale1)
        #expect(cache.image(for: v2Scale1) === imgV2S1)
        #expect(cache.image(for: v1Scale1) === imgV1S1)
    }

    @Test func byteCostUsesPixelDimensionsAndRespectsCostLimit() throws {
        let decoded = try makeImage(width: 50, height: 20)
        #expect(DesignFrameImageCache.byteCost(of: decoded) == 50 * 20 * 4)

        // Limit fits two 50x20 images (4,000 bytes each = 8,000 bytes), not three or one oversized image.
        let cache = DesignFrameImageCache(totalCostLimit: 8_000)

        let oversized = try makeImage(width: 100, height: 100) // 40,000 bytes > 8,000
        let oversizedURL = DesignRoutes.png(base, path: "/tmp/big.fig", frame: "big", scale: 2, version: 1)
        cache.store(oversized, for: oversizedURL)
        #expect(cache.image(for: oversizedURL) == nil)

        var urls: [URL] = []
        for i in 0..<6 {
            let url = DesignRoutes.png(base, path: "/tmp/doc.fig", frame: "f:\(i)", scale: 1, version: 1)
            urls.append(url)
            cache.store(try makeImage(width: 50, height: 20), for: url)
        }
        let retained = urls.filter { cache.image(for: $0) != nil }
        #expect(retained.count <= 2)
        #expect(!retained.isEmpty)
    }

    @Test func mountedViewReusesCacheOnReentryScaleSwitchAndKeepsPriorImageAcrossVersionEdit() async throws {
        _ = NSApplication.shared
        let pngV1 = try makePngData(width: 32, height: 24, color: .systemRed)
        let pngS2 = try makePngData(width: 64, height: 48, color: .systemGreen)
        let pngV2 = try makePngData(width: 32, height: 24, color: .systemBlue)

        let urlV1 = DesignRoutes.png(base, path: "/tmp/canvas.fig", frame: "1:1", scale: 1, version: 100)
        let urlS2 = DesignRoutes.png(base, path: "/tmp/canvas.fig", frame: "1:1", scale: 2, version: 100)
        let urlV2 = DesignRoutes.png(base, path: "/tmp/canvas.fig", frame: "1:1", scale: 1, version: 200)

        DesignFrameImageHTTPStub.reset(payloads: [urlV1: pngV1, urlS2: pngS2, urlV2: pngV2])
        DesignFrameImageHTTPStub.setDelay(0.12, for: urlV1)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DesignFrameImageHTTPStub.self]
        let session = URLSession(configuration: config)
        let cache = DesignFrameImageCache(totalCostLimit: 4 * 1024 * 1024)

        let state = MountedFrameState(url: urlV1)
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 200, height: 150),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MountedFrameHost(state: state, cache: cache, session: session))
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func waitFor(_ condition: () -> Bool) async {
            let deadline = Date().addingTimeInterval(3)
            while !condition(), Date() < deadline { await Nap.ms(15) }
        }
        func hasSpinner(in view: NSView) -> Bool {
            if view is NSProgressIndicator { return true }
            return view.subviews.contains { hasSpinner(in: $0) }
        }

        // 1. Cold cache miss shows ProgressView while fetching urlV1 once, then caches it.
        host.layoutSubtreeIfNeeded()
        #expect(hasSpinner(in: host))
        await waitFor { cache.image(for: urlV1) != nil }
        #expect(DesignFrameImageHTTPStub.requests(for: urlV1) == 1)
        await waitFor { !hasSpinner(in: host) }
        #expect(!hasSpinner(in: host))

        // 2. Unmount (simulate panning off-screen) and re-mount: renders synchronously from cache
        //    with no ProgressView flash and no duplicate HTTP request.
        state.mounted = false
        await Nap.ms(40)
        state.mounted = true
        host.layoutSubtreeIfNeeded()
        #expect(!hasSpinner(in: host))
        await Nap.ms(80)
        #expect(DesignFrameImageHTTPStub.requests(for: urlV1) == 1)
        #expect(!hasSpinner(in: host))

        // 3. Switch zoom scale to S2 (loads once), then switch back to V1/S1 (cache hit, no HTTP).
        state.url = urlS2
        await waitFor { cache.image(for: urlS2) != nil }
        #expect(DesignFrameImageHTTPStub.requests(for: urlS2) == 1)

        state.url = urlV1
        host.layoutSubtreeIfNeeded()
        #expect(!hasSpinner(in: host))
        await Nap.ms(220)
        #expect(DesignFrameImageHTTPStub.requests(for: urlV1) == 1)

        // 4. Version edit bumps URL to urlV2: keeps prior image visible (no spinner) while fetching
        //    and stores the new version separately in cache.
        DesignFrameImageHTTPStub.setDelay(0.12, for: urlV2)
        state.url = urlV2
        host.layoutSubtreeIfNeeded()
        #expect(!hasSpinner(in: host))
        await Nap.ms(60)
        #expect(!hasSpinner(in: host))
        await waitFor { cache.image(for: urlV2) != nil }
        #expect(DesignFrameImageHTTPStub.requests(for: urlV2) == 1)
        #expect(cache.image(for: urlV2) !== cache.image(for: urlV1))
        #expect(!hasSpinner(in: host))
    }
}

@MainActor @Observable private final class MountedFrameState {
    var mounted = true
    var url: URL
    init(url: URL) { self.url = url }
}

private struct MountedFrameHost: View {
    let state: MountedFrameState
    let cache: DesignFrameImageCache
    let session: URLSession

    var body: some View {
        ZStack {
            if state.mounted {
                DesignFrameImage(url: state.url, cache: cache, session: session)
            }
        }
        .frame(width: 200, height: 150)
    }
}

private final class DesignFrameImageHTTPStub: URLProtocol, @unchecked Sendable {
    struct StubState: Sendable {
        var payloads: [URL: Data] = [:]
        var delays: [URL: TimeInterval] = [:]
        var counts: [URL: Int] = [:]
    }

    static let state = OSAllocatedUnfairLock(initialState: StubState())

    static func reset(payloads: [URL: Data]) {
        state.withLock { $0 = StubState(payloads: payloads) }
    }

    static func setDelay(_ delay: TimeInterval, for url: URL) {
        state.withLock { $0.delays[url] = delay }
    }

    static func requests(for url: URL) -> Int {
        state.withLock { $0.counts[url] ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let (payload, delay) = Self.state.withLock { s -> (Data?, TimeInterval) in
            s.counts[url, default: 0] += 1
            return (s.payloads[url], s.delays[url] ?? 0)
        }
        let deliver: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let status = payload == nil ? 404 : 200
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "image/png"])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let payload { self.client?.urlProtocol(self, didLoad: payload) }
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {}
}
