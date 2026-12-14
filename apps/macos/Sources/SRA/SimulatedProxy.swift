#if DEBUG
import AppKit

@MainActor
enum SimulatedProxy {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let icon = NSImage(systemSymbolName: "display", accessibilityDescription: nil)?
            .tiffRepresentation
        let remote = RemoteApp(id: "test-pattern", name: "Remote Test Pattern", icon: icon,
                               device: RemoteDevice(id: "simulation", name: "Simulation"))
        let surface = RemoteSurface(window: .init(value: 1), app: .init(value: remote.id),
                                    title: "SIMULATED — Remote Test Pattern",
                                    bounds: .init(width: 640, height: 400))
        var minimized = false
        do {
            let proxy = try RemoteProxy(app: remote) { message in
                switch message.kind {
                case .close: app.stop(nil)
                case .minimize: minimized = true
                case .restore: minimized = false
                default: break
                }
                if let data = try? JSONEncoder().encode(message) {
                    print("SIMULATED \(String(decoding: data, as: UTF8.self))")
                    fflush(stdout)
                }
                if message.kind == .close { app.terminate(nil) }
            } ended: { app.terminate(nil) }
            proxy.channel.send(.init(kind: .open, id: surface.id, surface: surface))
            let frames = (0..<6).map(makeFrame)
            proxy.channel.display(frames[0], id: surface.id)
            var index = 0
            let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard !minimized else { return }
                    index = (index + 1) % frames.count
                    proxy.channel.display(frames[index], id: surface.id)
                }
            }
            withExtendedLifetime((proxy, timer)) { app.run() }
        } catch {
            FileHandle.standardError.write(Data("SIMULATED proxy failed: \(error)\n".utf8))
        }
    }

    private static func makeFrame(_ phase: Int) -> RemoteFrameInbox.Frame {
        let width = 640, height = 400
        let stripes: [(UInt8, UInt8, UInt8)] = [(17, 55, 104), (28, 108, 168), (55, 182, 173),
                                                (255, 212, 114), (234, 128, 102), (170, 59, 105)]
        let pixels = (0..<height).flatMap { y -> [UInt8] in
            (0..<width).flatMap { x -> [UInt8] in
                if (x - 64 - phase * 90).magnitude < 28 && (y - 200).magnitude < 28 {
                    return [255, 255, 255, 255]
                }
                let color = stripes[x * stripes.count / width]
                return [color.0, color.1, color.2, 255]
            }
        }
        return .init(bytes: Data(pixels), width: width, height: height)
    }
}
#endif
