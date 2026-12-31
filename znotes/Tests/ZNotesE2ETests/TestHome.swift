import Foundation

/// Makes a home folder for the app of a test and returns its path, for `HOME`. Every test that opens a console needs one:
/// a shell starts with the profiles and the history of its home. With those of the user it can wait ten seconds for the lock
/// of the history, the commands of the test get into that history, and a program of the profile looks like the one a test waits for.
func makeTestHome(in root: URL) throws -> String {
    let home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    // The prompt of macOS has the names of the user and of the Mac, and the report on a failed test shows the console.
    for (name, text) in [".zshenv": "", ".zprofile": "", ".zshrc": "PS1='$ '\n", ".bash_profile": "PS1='$ '\n"] {
        try Data(text.utf8).write(to: home.appendingPathComponent(name))
    }
    return home.path
}
