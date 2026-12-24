import Foundation

func runPasswordPromptTests() async {
    func shell(_ script: String, _ password: String = "p@ss w/ö'\"$1") async -> ProcessResult {
        await PasswordPrompt.run("/bin/sh", arguments: ["-c", script], password: password)
    }
    // Asks the way getpass does: on the terminal, echo off, dropping earlier input.
    let ask = "stty -echo </dev/tty; sleep 0.1; printf 'Password for host: ' >/dev/tty; IFS= read -r p </dev/tty;"

    await test("typing a password") { _ in
        let asked = await shell("\(ask) echo \"got $p\"; ps -o args= -p $$; echo problem >&2; exit 7")
        check(asked.stdout.hasPrefix("got p@ss w/ö'\"$1\n"), "password: reaches the tool unchanged")
        check(asked.stdout.components(separatedBy: "p@ss").count == 2, "password: not in the arguments")
        check(asked.stderr == "problem\n" && asked.exitCode == 7, "password: errors and exit code kept")

        // Shells claim a terminal by themselves, but other tools don't.
        let direct = await PasswordPrompt.run("/bin/dd", arguments: ["if=/dev/null", "of=/dev/tty"], password: "x")
        check(direct.exitCode == 0, "password: tool has a terminal to ask on")

        let quiet = await shell("echo hello")
        check(quiet.stdout == "hello\n" && quiet.exitCode == 0, "password: tool that doesn't ask")

        let refused = await shell("\(ask) \(ask) echo \"second [$p]\"")
        check(refused.stdout == "second []\n", "password: asked twice, gives up")

        let big = await shell("\(ask) head -c 300000 /dev/zero | tr '\\0' x; head -c 300000 /dev/zero | tr '\\0' y >&2")
        check(big.stdout.count == 300000 && big.stderr.count == 300000, "password: long output")

        let missing = await PasswordPrompt.run("/nonexistent", arguments: [], password: "x")
        check(missing.exitCode != 0 && !missing.stderr.isEmpty, "password: missing tool")
    }
}
