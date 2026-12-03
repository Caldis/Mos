import Cocoa

// Resolve the probe before AppKit starts or checks for another Mos instance.
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == InputPermissionProbe.argument {
    _exit(InputPermissionProbe.checkCurrentProcess().rawValue)
}

_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
