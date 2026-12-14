import AppKit

if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--test" {
    CLITest.run(Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
}

if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "--reply" {
    CLIReply.run(Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
}

if CommandLine.arguments.count > 3, CommandLine.arguments[1] == "--check-details" {
    print(Prompt.unsupportedDetails(in: CommandLine.arguments[2], context: CommandLine.arguments[3], gist: nil))
    exit(0)
}

if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "--test-rich" {
    guard let parsed = SlackRich.fromTexty(CommandLine.arguments[2]) else { print("could not parse texty"); exit(1) }
    print("marked:\n\(parsed.marked)\n")
    let edited = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : parsed.marked
    let r = parsed.rich.toTexty(edited)
    print("edited:\n\(edited)\n\nplain:\n\(r.plain)\n\ntexty:\n\(r.json)\n\nmissing mentions: \(r.missingMentions)")
    exit(0)
}

if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "--render-screenshots" {
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Screenshots.render(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    }
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    app.run()
}
