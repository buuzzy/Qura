import AppKit
import Darwin
import Dispatch

@main enum QuraMain {
    @MainActor static func main() {
        // A disappearing child is a recoverable error, not a reason to kill AppKit.
        signal(SIGPIPE, SIG_IGN)
        // The diagnostic CLI uses this very same signed executable. It never
        // initializes the AppKit controller, a screen source or the audio engine.
        if CommandLine.arguments.dropFirst().first == "--qura-lab" {
            let args = Array(CommandLine.arguments.dropFirst(2))
            Task { @MainActor in
                let result = await Bench.run(args)
                exit(result)
            }
            dispatchMain()
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = Controller()
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}
