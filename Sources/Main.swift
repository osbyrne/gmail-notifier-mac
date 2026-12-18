import AppKit
import Foundation
import Darwin

@main
struct Main {
    @MainActor
    private static var delegateHolder: AppDelegate?

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args == ["--daemon"] {
            // Keep the locked descriptor open for the process lifetime.
            // Never unlink the file, so simultaneous launches always lock the same inode.
            do {
                try AppPaths.ensureSupportDirectory()
            } catch {
                fputs("Cannot create support directory: \(error)\n", stderr)
                exit(EXIT_FAILURE)
            }
            let path = AppPaths.supportDirectory.appendingPathComponent("instance.lock").path
            guard open(path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600) >= 0 else {
                if errno == EWOULDBLOCK { return }
                perror("Cannot lock GmailNotifier")
                exit(EXIT_FAILURE)
            }

            MainActor.assumeIsolated {
                let app = NSApplication.shared
                app.setActivationPolicy(.accessory)
                let delegate = AppDelegate()
                delegateHolder = delegate
                app.delegate = delegate
                app.run()
            }
        } else {
            Task.detached {
                let exitCode = await CLI.run(arguments: args)
                exit(exitCode)
            }
            dispatchMain()
        }
    }
}
