import Testing
@testable import Adeck

struct ShellTests {
    @Test(arguments: [
        ("hello", "hello"),
        ("", ""),
        ("file name", "file\\ name"),
        ("a\\b", "a\\\\b"),
        ("(foo)", "\\(foo\\)"),
        ("[bar]", "\\[bar\\]"),
        ("{baz}", "\\{baz\\}"),
        ("<qux>", "\\<qux\\>"),
        ("say\"hi\"", "say\\\"hi\\\""),
        ("it's", "it\\'s"),
        ("`cmd`", "\\`cmd\\`"),
        ("wow!", "wow\\!"),
        ("#comment", "\\#comment"),
        ("$HOME", "\\$HOME"),
        ("a&b", "a\\&b"),
        ("a;b", "a\\;b"),
        ("a|b", "a\\|b"),
        ("*.txt", "\\*.txt"),
        ("file?.log", "file\\?.log"),
        ("col1\tcol2", "col1\\\tcol2"),
        ("$(echo 'hi')", "\\$\\(echo\\ \\'hi\\'\\)"),
        ("/tmp/my file (1).txt", "/tmp/my\\ file\\ \\(1\\).txt"),
    ])
    func escape(input: String, expected: String) {
        #expect(Ghostty.Shell.escape(input) == expected)
    }

    @Test(arguments: [
        ("", "''"),
        ("filename", "filename"),
        ("abcABC123@%_-+=:,./", "abcABC123@%_-+=:,./"),
        ("file name", "'file name'"),
        ("file$name", "'file$name'"),
        ("file!name", "'file!name'"),
        ("file\\name", "'file\\name'"),
        ("it's", "'it'\"'\"'s'"),
        ("file$'name'", "'file$'\"'\"'name'\"'\"''"),
    ])
    func quote(input: String, expected: String) {
        #expect(Ghostty.Shell.quote(input) == expected)
    }

    @Test(arguments: [
        // Ordinary paths, including non-English text, are allowed.
        ("", false),
        ("/tmp/script.sh", false),
        ("/tmp/my file (1).command", false),
        ("/tmp/café/日本語.sh", false),

        // This emoji is joined with invisible zero-width joiners (U+200D).
        // Those are formatting characters, not control characters, so
        // they're allowed.
        ("/tmp/👨‍👩‍👧.sh", false),

        // Ctrl-U erases the line, then Return runs `ls`.
        ("/tmp/Foo\u{15}ls\r", true),

        // Common control characters.
        ("/tmp/a\nb", true),
        ("/tmp/a\rb", true),
        ("/tmp/a\tb", true),
        ("/tmp/a\u{00}b", true),
        ("/tmp/a\u{1B}b", true),

        // Delete, and a control character from the U+0080 to U+009F range.
        ("/tmp/a\u{7F}b", true),
        ("/tmp/a\u{9B}b", true),
    ])
    func containsControlCharacters(input: String, expected: Bool) {
        #expect(Ghostty.Shell.containsControlCharacters(input) == expected)
    }

    @Test
    func sshCloneCommandPreservesAndQuotesArguments() {
        let identities = [Ghostty.Surface.ProcessIdentity(
            pid: 42,
            executablePath: "/usr/bin/ssh",
            arguments: ["ssh", "-p", "2222", "-i", "/tmp/key file", "user@example.com"]
        )]

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: identities,
                wrapperExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck"
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -p 2222 -i '/tmp/key file' user@example.com"
        )
        #expect(
            Ghostty.Surface.sshCloneCommand(from: identities, wrapperExecutablePath: nil)
                == "/usr/bin/ssh -p 2222 -i '/tmp/key file' user@example.com"
        )
    }

    @Test
    func sshCloneCommandUsesNewestSSHProcess() {
        let identities = [
            Ghostty.Surface.ProcessIdentity(
                pid: 41,
                executablePath: "/usr/bin/ssh",
                arguments: ["ssh", "old.example.com"]
            ),
            Ghostty.Surface.ProcessIdentity(
                pid: 43,
                executablePath: "/usr/bin/ssh",
                arguments: ["ssh", "new.example.com"]
            ),
        ]

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: identities,
                wrapperExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck"
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- new.example.com"
        )
    }

    @Test
    func sshCloneCommandRejectsUnsafeOrUnrelatedProcesses() {
        let unsafe = Ghostty.Surface.ProcessIdentity(
            pid: 42,
            executablePath: "/usr/bin/ssh",
            arguments: ["ssh", "example.com\nrm -rf ~"]
        )
        let unrelated = Ghostty.Surface.ProcessIdentity(
            pid: 43,
            executablePath: "/usr/bin/ssh-agent",
            arguments: ["ssh-agent"]
        )

        #expect(Ghostty.Surface.sshCloneCommand(from: [unsafe, unrelated]) == nil)
    }

    @Test
    func sshCloneCommandPreservesTermAndSwitchesToRemoteDirectory() {
        let identities = [Ghostty.Surface.ProcessIdentity(
            pid: 42,
            executablePath: "/usr/bin/ssh",
            arguments: [
                "/usr/bin/ssh",
                "-o", "SendEnv=COLORTERM",
                "-o", "SendEnv=TERM_PROGRAM",
                "-o", "SendEnv=TERM_PROGRAM_VERSION",
                "-o", "ServerAliveInterval=60",
                "alice@198.51.100.42"
            ],
            terminalEnvironment: [
                "TERM": "xterm-256color",
                "COLORTERM": "truecolor",
                "LANG": "en_US.UTF-8"
            ]
        )]
        let inherited = [
            "TERM": "xterm-ghostty",
            "COLORTERM": "truecolor",
            "LANG": "en_US.UTF-8"
        ]
        let wrapperBin = "/Applications/Adeck.app/Contents/MacOS/adeck"

        // Direct /usr/bin/ssh is wrapped through `adeck +ssh` (stripping
        // redundant Ghostty SendEnv options while keeping user -o options).
        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: identities,
                remoteDirectory: "~/aiworkspace/",
                inheritedEnvironment: inherited,
                wrapperExecutablePath: wrapperBin
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -t -o ServerAliveInterval=60 alice@198.51.100.42 'cd -- \"$HOME\"/aiworkspace 2>/dev/null; exec \"$SHELL\" -l'"
        )

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: identities,
                remoteDirectory: "/home/alice/my dir",
                inheritedEnvironment: inherited,
                wrapperExecutablePath: wrapperBin
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -t -o ServerAliveInterval=60 alice@198.51.100.42 'cd -- '\"'\"'/home/alice/my dir'\"'\"' 2>/dev/null; exec \"$SHELL\" -l'"
        )

        // Home directory (~) does not need an explicit remote cd wrapper.
        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: identities,
                remoteDirectory: "~",
                inheritedEnvironment: inherited,
                wrapperExecutablePath: wrapperBin
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -o ServerAliveInterval=60 alice@198.51.100.42"
        )

        // Respects ssh-env / ssh-terminfo feature combinations just like shell integration.
        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: identities,
                remoteDirectory: "~",
                inheritedEnvironment: inherited,
                shellIntegrationFeatures: [.sshEnv, .sshTerminfo],
                wrapperExecutablePath: wrapperBin
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh -- -o ServerAliveInterval=60 alice@198.51.100.42"
        )
        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: identities,
                remoteDirectory: "~",
                inheritedEnvironment: inherited,
                shellIntegrationFeatures: [.sshTerminfo],
                wrapperExecutablePath: wrapperBin
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --forward-env=false -- -o ServerAliveInterval=60 alice@198.51.100.42"
        )
    }

    @Test
    func sshCloneCommandReplacesPreviousAutoCdAndPreservesCustomRemoteCommands() {
        let wrapperBin = "/Applications/Adeck.app/Contents/MacOS/adeck"
        let alreadyCloned = [Ghostty.Surface.ProcessIdentity(
            pid: 50,
            executablePath: "/usr/bin/ssh",
            arguments: [
                "/usr/bin/ssh",
                "-t",
                "alice@198.51.100.42",
                "cd -- \"$HOME\"/aiworkspace 2>/dev/null; exec \"$SHELL\" -l"
            ],
            terminalEnvironment: ["TERM": "xterm-256color"]
        )]

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: alreadyCloned,
                remoteDirectory: "~/aiworkspace/sub",
                inheritedEnvironment: [:],
                wrapperExecutablePath: wrapperBin
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -t alice@198.51.100.42 'cd -- \"$HOME\"/aiworkspace/sub 2>/dev/null; exec \"$SHELL\" -l'"
        )

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: alreadyCloned,
                remoteDirectory: "~",
                inheritedEnvironment: [:],
                wrapperExecutablePath: wrapperBin
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- alice@198.51.100.42"
        )

        let customCommand = [Ghostty.Surface.ProcessIdentity(
            pid: 51,
            executablePath: "/usr/bin/ssh",
            arguments: ["/usr/bin/ssh", "-t", "alice@198.51.100.42", "tmux", "attach"],
            terminalEnvironment: ["TERM": "xterm-256color"]
        )]
        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: customCommand,
                remoteDirectory: "~/aiworkspace",
                inheritedEnvironment: [:],
                wrapperExecutablePath: wrapperBin
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -t alice@198.51.100.42 tmux attach"
        )
    }

    @Test
    func sshCloneCommandSkipsProxyJumpHelpersAndPreservesNonTTYFlags() {
        let wrapperBin = "/Applications/Adeck.app/Contents/MacOS/adeck"
        let proxyJump = [
            Ghostty.Surface.ProcessIdentity(
                pid: 20,
                executablePath: "/usr/bin/ssh",
                arguments: ["/usr/bin/ssh", "-J", "jump", "user@target"],
                terminalEnvironment: ["TERM": "xterm-256color"]
            ),
            Ghostty.Surface.ProcessIdentity(
                pid: 30,
                executablePath: "/usr/bin/ssh",
                arguments: ["/usr/bin/ssh", "-W", "target:22", "jump"],
                terminalEnvironment: ["TERM": "xterm-256color"]
            )
        ]
        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: proxyJump,
                remoteDirectory: "~/work",
                inheritedEnvironment: [:],
                wrapperExecutablePath: wrapperBin
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -t -J jump user@target 'cd -- \"$HOME\"/work 2>/dev/null; exec \"$SHELL\" -l'"
        )

        let nonTTY = [Ghostty.Surface.ProcessIdentity(
            pid: 40,
            executablePath: "/usr/bin/ssh",
            arguments: ["/usr/bin/ssh", "-T", "user@target"]
        )]
        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: nonTTY,
                remoteDirectory: "~/work",
                inheritedEnvironment: [:],
                wrapperExecutablePath: wrapperBin
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -T user@target"
        )
    }

    @Test
    func sshCloneCommandPrefersShellIntegrationWrapperOverChildSSH() {
        let groupWithWrapperAndSIPChild = [
            Ghostty.Surface.ProcessIdentity(
                pid: 100,
                executablePath: "/Applications/Adeck.app/Contents/MacOS/adeck",
                arguments: [
                    "/Applications/Adeck.app/Contents/MacOS/adeck",
                    "+ssh", "--terminfo=false", "--", "alice@198.51.100.55"
                ],
                terminalEnvironment: [
                    "TERM": "xterm-ghostty",
                    "COLORTERM": "truecolor",
                    "GHOSTTY_SHELL_FEATURES": "cursor:blink,path,ssh-env,sudo,title"
                ]
            ),
            Ghostty.Surface.ProcessIdentity(
                pid: 101,
                executablePath: "/usr/bin/ssh",
                arguments: [
                    "ssh",
                    "-o", "SendEnv=COLORTERM",
                    "-o", "SendEnv=TERM_PROGRAM",
                    "-o", "SendEnv=TERM_PROGRAM_VERSION",
                    "alice@198.51.100.55"
                ],
                terminalEnvironment: [:]
            )
        ]

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: groupWithWrapperAndSIPChild,
                remoteDirectory: "~",
                inheritedEnvironment: [:]
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- alice@198.51.100.55"
        )

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: groupWithWrapperAndSIPChild,
                remoteDirectory: "~/aiworkspace",
                inheritedEnvironment: [:]
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -t alice@198.51.100.55 'cd -- \"$HOME\"/aiworkspace 2>/dev/null; exec \"$SHELL\" -l'"
        )

        let reclonedWrapper = [
            Ghostty.Surface.ProcessIdentity(
                pid: 200,
                executablePath: "/Applications/Adeck.app/Contents/MacOS/adeck",
                arguments: [
                    "/Applications/Adeck.app/Contents/MacOS/adeck",
                    "+ssh", "--terminfo=false", "--",
                    "-t", "alice@198.51.100.55",
                    "cd -- \"$HOME\"/aiworkspace 2>/dev/null; exec \"$SHELL\" -l"
                ],
                terminalEnvironment: [
                    "GHOSTTY_SHELL_FEATURES": "cursor:blink,path,ssh-env,sudo,title"
                ]
            )
        ]

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: reclonedWrapper,
                remoteDirectory: "~/aiworkspace/sub",
                inheritedEnvironment: [:]
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -t alice@198.51.100.55 'cd -- \"$HOME\"/aiworkspace/sub 2>/dev/null; exec \"$SHELL\" -l'"
        )
        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: reclonedWrapper,
                remoteDirectory: "~",
                inheritedEnvironment: [:]
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- alice@198.51.100.55"
        )
    }

    @Test
    func sshCloneCommandPreservesExplicitPlusSSHWrapperFlags() {
        let customWrapper = [
            Ghostty.Surface.ProcessIdentity(
                pid: 100,
                executablePath: "/Applications/Adeck.app/Contents/MacOS/adeck",
                arguments: [
                    "/Applications/Adeck.app/Contents/MacOS/adeck",
                    "+ssh", "--verbose", "--terminfo=false", "--ssh=/opt/homebrew/bin/ssh",
                    "--", "-p", "2222", "alice@devbox"
                ],
                terminalEnvironment: [
                    "GHOSTTY_SHELL_FEATURES": "cursor:blink,path,ssh-env,sudo,title"
                ]
            ),
            Ghostty.Surface.ProcessIdentity(
                pid: 101,
                executablePath: "/opt/homebrew/bin/ssh",
                arguments: ["ssh", "-o", "SendEnv=COLORTERM", "-p", "2222", "alice@devbox"],
                terminalEnvironment: [:]
            )
        ]

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: customWrapper,
                remoteDirectory: "~/work",
                inheritedEnvironment: [:]
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --verbose --terminfo=false --ssh=/opt/homebrew/bin/ssh -- -t -p 2222 alice@devbox 'cd -- \"$HOME\"/work 2>/dev/null; exec \"$SHELL\" -l'"
        )
    }

    @Test
    func sshCloneCommandWrapsCustomSSHBinaryAndFallsBackWhenSSHFeaturesDisabled() {
        let homebrewSSH = [
            Ghostty.Surface.ProcessIdentity(
                pid: 300,
                executablePath: "/opt/homebrew/bin/ssh",
                arguments: ["/opt/homebrew/bin/ssh", "alice@devbox"],
                terminalEnvironment: [
                    "TERM": "xterm-256color",
                    "COLORTERM": "truecolor",
                    "TERM_PROGRAM": "ghostty",
                    "LANG": "en_US.UTF-8"
                ]
            )
        ]

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: homebrewSSH,
                remoteDirectory: "~",
                inheritedEnvironment: [:],
                wrapperExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck"
            ) == "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false --ssh=/opt/homebrew/bin/ssh -- alice@devbox"
        )

        #expect(
            Ghostty.Surface.sshCloneCommand(
                from: homebrewSSH,
                remoteDirectory: "~",
                inheritedEnvironment: [:],
                shellIntegrationFeatures: [],
                wrapperExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck"
            ) == "/usr/bin/env TERM=xterm-256color /opt/homebrew/bin/ssh alice@devbox"
        )
    }
}
