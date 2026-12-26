import AppKit
import SwiftUI
import CoreText

private final class Display: ObservableObject {
    @Published var value = Snapshot()
}

private struct Surface: View {
    @ObservedObject var display: Display
    let desktop: Bool
    let refresh: () -> Void
    var body: some View {
        if desktop { KelvinWidget(snapshot: display.value) }
        else { KelvinPanel(snapshot: display.value, refresh: refresh) }
    }
}

@MainActor
private final class MenuHost: NSObject, NSApplicationDelegate {
    private let display = Display()
    private var shell: KelvinShell?
    private var child: Process?
    private var source: DispatchSourceFileSystemObject?
    private var stopping = false
    private var lastData: Data?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let refresh: () -> Void = { [weak self] in
            try? Data().write(to: Storage.refresh, options: .atomic)
            self?.display.value.status = "Updating"
        }
        let shell = KelvinShell(
            panel: AnyView(Surface(display: display, desktop: false, refresh: refresh)),
            widget: AnyView(Surface(display: display, desktop: true, refresh: refresh)), refresh: refresh)
        self.shell = shell
        shell.show()
        let descriptor = open(Storage.directory.path, O_EVTONLY)
        if descriptor >= 0 {
            let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .rename], queue: .main)
            watch.setCancelHandler { close(descriptor) }
            watch.setEventHandler { [weak self] in self?.reload() }
            source = watch
            watch.resume()
        }
        reload()
        startDaemon()
    }

    private func reload() {
        guard let data = try? Data(contentsOf: Storage.snapshot), lastData != data,
              let value = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        lastData = data
        display.value = value
        if let today = value.periods.first { shell?.updateTitle(KelvinFormat.status(today.tokens)) }
        publishWidget(data)
    }

    private func startDaemon() {
        guard !stopping, let executable = Bundle.main.executableURL else { return }
        let task = Process()
        task.executableURL = executable
        task.arguments = ["--daemon", "--parent", String(getpid())]
        if CommandLine.arguments.contains("--viewer") { task.arguments?.append("--viewer") }
        task.standardInput = FileHandle.nullDevice
        task.terminationHandler = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                self?.startDaemon()
            }
        }
        do { try task.run(); child = task } catch { display.value.status = "Daemon unavailable" }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopping = true
        source?.cancel()
        if child?.isRunning == true { child?.terminate() }
    }
}

@main
struct Kelvin {
    @MainActor static func main() throws {
        umask(0o077)
        let args = CommandLine.arguments
        if args.contains("--inspect") || args.contains("--daemon") || args.contains("--once") {
            if !args.contains("--inspect") { try Storage.prepare() }
            let status = kelvin_daemon(args.contains("--daemon") && !args.contains("--inspect") ? 0 : 1)
            if blood_last_trap_code() != 0 { exit(70) }
            exit(status)
        }
        try Storage.prepare()
        let app = NSApplication.shared
        let host = MenuHost()
        app.delegate = host
        withExtendedLifetime(host) { app.run() }
    }
}
